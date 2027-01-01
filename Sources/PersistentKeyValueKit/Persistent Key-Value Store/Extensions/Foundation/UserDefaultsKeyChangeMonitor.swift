//
//  UserDefaultsKeyChangeMonitor.swift
//  PersistentKeyValueKit
//
//  Created by Kyle Hughes on 11/17/26.
//

import Darwin
import Foundation
import os

// MARK: - UserDefaultsKeyChangeObservation Definition

/// Delivers changes to a defaults key that key-value observation cannot observe.
///
/// The observation joins the ``UserDefaultsKeyChangeMonitor`` of its `UserDefaults` instance when it is activated, and
/// leaves it when it is invalidated.
///
/// - Important: This type is manually `Sendable` because its monitor delivers changes on the thread that reconciles
///   them. Its stored properties are immutable after initialization except `isInvalidated`, which is protected by the
///   monitor's lock, and the comparison state, which only the monitor accesses as described below. `observer` is a
///   weak reference.
internal final class UserDefaultsKeyChangeObservation: NSObject, StoreKeyObservation, @unchecked Sendable {
    let context: UnsafeMutableRawPointer?
    let keyID: String
    let literalKeyID: [UInt16]
    private(set) weak var observer: NSObject?

    /// Whether the observation has been invalidated. Protected by the monitor's lock.
    fileprivate var isInvalidated: Bool

    /// Whether a reconciliation pass has compared this registration. Only the reconciling caller accesses it.
    fileprivate var hasBeenCompared = false

    /// The key's property-list value when it was last read for this observation, which the next read is compared with.
    ///
    /// The monitor sets it before the observation joins its key, and then only the reconciling caller reads and
    /// replaces it, without the lock held.
    fileprivate var lastObject: AnyObject?

    /// The reconciliation in progress when the observation joined its key, and the number of changes reported before
    /// its first read, or `nil` once a pass has compared it or when it joined outside a reconciliation.
    ///
    /// The monitor sets it with `lastObject`, and then only the reconciling caller reads and clears it.
    fileprivate var unsettledJoin: (reconciliation: Int, changeCountBeforeRead: Int)?

    private let monitor: UserDefaultsKeyChangeMonitor

    // MARK: Internal Initialization

    init(
        observer: NSObject,
        keyID: String,
        context: UnsafeMutableRawPointer?,
        monitor: UserDefaultsKeyChangeMonitor
    ) {
        self.context = context
        self.keyID = keyID
        self.monitor = monitor
        self.observer = observer

        isInvalidated = false
        lastObject = nil
        literalKeyID = LiteralKeyID.codeUnits(of: keyID)
        unsettledJoin = nil

        super.init()
    }

    // MARK: StoreKeyObservation Implementation

    func activate() {
        monitor.add(self)
    }

    func invalidate() {
        monitor.remove(self)
    }
}

// MARK: - UserDefaultsKeyChangeMonitor Definition

/// Reconciles the observed defaults keys of one `UserDefaults` instance after every in-process defaults change.
///
/// Foundation posts `UserDefaults.didChangeNotification` for changes made in the current process, from any instance.
/// Instances for the same suite share values, so the monitor listens to every instance and, after each change, rereads
/// every observed key once. Each registration keeps its own comparison value, the key's value when it was last read
/// for that registration, and is notified when a read differs from it.
///
/// Changes are sampled rather than queued. A registration reads its first comparison value before it returns, and it
/// is notified only by reads made after it joined its key, so a change already reflected in its first read is never
/// delivered to it as a change. Changes between two reads produce at most one notification, and changes that restore
/// a registration's comparison value produce none. A registration added on the thread that is reading its key for
/// another registration, such as from an overridden getter, shares that read instead of calling the getter again, so
/// its first comparison value is the value that read returns.
///
/// One caller reconciles at a time, and each of its passes reads only the registrations present when the pass begins.
/// A change reported while another caller reconciles, or while a registration reads its first comparison value,
/// including one made by an overridden getter, an equality check, or an observer, is reconciled by a later pass before
/// the reconciling caller finishes. A comparison value is replaced only by a later read, so a stale read can never
/// suppress a later change.
///
/// A subscriber reads its own first value after its registration returns. While a reconciliation is in progress, as
/// when the subscriber registers from another key's observer, every change reported meanwhile waits for that
/// reconciliation's next pass, so a later change that restores the first comparison value could hide an earlier one
/// that the subscriber's first value reflects. A registration that joins during a reconciliation is therefore notified
/// by that reconciliation's next pass if any change was reported after its first read began, even when that pass reads
/// its comparison value.
///
/// Registrations whose comparison values are the same object share one comparison with each read, because the
/// comparison's result depends only on the two objects.
///
/// The lock is never held while running code that can access the store or its observations. Reads, comparisons, and
/// observer callbacks run after it is unlocked, and no reference whose release can deinitialize an observer or a key
/// identifier bridged from an `NSString` is released while it is held. Key identifiers are matched by the code units
/// each registration read when it was created, because reading an `NSString`'s code units calls its methods.
///
/// - Important: This type is manually `Sendable` because notifications are delivered on the posting thread. The lock
///   protects mutable state except each registration's `lastObject`, `unsettledJoin`, and `hasBeenCompared`. Once
///   a registration joins its observed key, only the reconciling caller accesses those properties. `userDefaults`
///   is a weak reference.
internal final class UserDefaultsKeyChangeMonitor: NSObject, @unchecked Sendable {
    private let lock: OSAllocatedUnfairLock<Void>

    /// The number of changes reported, which tells a registration whether a change was reported during its first read.
    private var changeCount: Int
    private var hasPendingChange: Bool
    private var isReconciling: Bool
    private var observedKeys: [ObservedKey]
    private var pendingReads: [PendingRead]

    /// The number of reconciliations begun, which identifies the reconciliation a registration joined during.
    private var reconciliationCount: Int

    // The instance retains its monitor, so a strong reference would form a cycle.
    private weak var userDefaults: UserDefaults?

    // MARK: Private Initialization

    private init(userDefaults: UserDefaults) {
        self.userDefaults = userDefaults

        changeCount = 0
        hasPendingChange = false
        isReconciling = false
        lock = OSAllocatedUnfairLock()
        observedKeys = []
        pendingReads = []
        reconciliationCount = 0

        super.init()

        // The monitor listens before any key is read, so every change after a registration's first read is reconciled.
        NotificationCenter.default.addObserver(
            self,
            selector: #selector(userDefaultsDidChange(_:)),
            name: UserDefaults.didChangeNotification,
            object: nil
        )
    }

    // MARK: Deinitialization

    deinit {
        NotificationCenter.default.removeObserver(self)
    }

    // MARK: Internal Static Interface

    /// Returns the monitor for the given instance, creating it the first time it is requested.
    ///
    /// The monitor is retained by the instance, so it lives exactly as long as the instance.
    internal static func monitor(for userDefaults: UserDefaults) -> UserDefaultsKeyChangeMonitor {
        association.value(for: userDefaults) {
            UserDefaultsKeyChangeMonitor(userDefaults: userDefaults)
        }
    }

    // MARK: Internal Instance Interface

    /// Starts delivering changes to `observation`, unless it has already been invalidated.
    ///
    /// The observation's first comparison value is read before this returns, unless this thread is already reading
    /// the key for another registration, in which case the observation shares that read. If a reconciliation is in
    /// progress when the observation joins, its next pass notifies the observation if any change was reported after
    /// the first read began.
    internal func add(_ observation: UserDefaultsKeyChangeObservation) {
        let thread = pthread_self()

        let read: PendingRead? = lock.withLockUnchecked {
            guard !observation.isInvalidated else {
                return nil
            }

            // An overridden getter that registers its own key would otherwise read, and register, without end.
            if let pendingRead = pendingReads.first(where: { $0.isReading(observation.literalKeyID, on: thread) }) {
                pendingRead.observations.append(observation)

                return nil
            }

            let read = PendingRead(observation: observation, thread: thread, changeCountBeforeRead: changeCount)
            pendingReads.append(read)

            return read
        }

        guard let read else {
            return
        }

        // Read without the lock held: an overridden getter can write the store, report a change, or register.
        let object = userDefaults?.object(forKey: read.keyID) as AnyObject?

        let isChangedDuringRead = lock.withLockUnchecked {
            pendingReads.removeAll {
                $0 === read
            }

            // An observation can be invalidated during the read.
            let observations = read.observations.filter {
                !$0.isInvalidated
            }

            guard !observations.isEmpty else {
                return false
            }

            let unsettledJoin = isReconciling ? (reconciliationCount, read.changeCountBeforeRead) : nil

            // The observations have no comparison value yet, so assigning one releases nothing.
            for observation in observations {
                observation.lastObject = object
                observation.unsettledJoin = unsettledJoin
            }

            let index = observedKeys.firstIndex {
                $0.literalKeyID == read.literalKeyID
            }

            if let index {
                observedKeys[index].observations.append(contentsOf: observations)
            } else {
                observedKeys.append(
                    ObservedKey(keyID: read.keyID, literalKeyID: read.literalKeyID, observations: observations)
                )
            }

            guard changeCount == read.changeCountBeforeRead else {
                // A change reported during the read was reconciled without these observations, so reconcile again.
                hasPendingChange = true

                return true
            }

            return false
        }

        if isChangedDuringRead {
            reconcile()
        }
    }

    /// Stops delivering changes to `observation`.
    internal func remove(_ observation: UserDefaultsKeyChangeObservation) {
        let removedKey: ObservedKey? = lock.withLockUnchecked {
            observation.isInvalidated = true

            guard
                let keyIndex = observedKeys.firstIndex(where: { $0.literalKeyID == observation.literalKeyID }),
                let observationIndex = observedKeys[keyIndex].observations.firstIndex(where: { $0 === observation })
            else {
                return nil
            }

            // The caller holds `observation`, so removing it does not release it or its comparison value.
            observedKeys[keyIndex].observations.remove(at: observationIndex)

            guard observedKeys[keyIndex].observations.isEmpty else {
                return nil
            }

            return observedKeys.remove(at: keyIndex)
        }

        // The key's identifier can be the last reference to an earlier registration's `NSString`, whose release can
        // run a `deinit` that registers or deregisters, so release it after unlocking.
        withExtendedLifetime(removedKey) {}
    }

    // MARK: Private Static Interface

    private static let association = ObjectAssociation<UserDefaultsKeyChangeMonitor>()
    private nonisolated(unsafe) static let settingChange: [NSKeyValueChangeKey: Any] = [
        .kindKey: NSKeyValueChange.setting.rawValue,
    ]

    /// Returns whether a read differs from a comparison value.
    ///
    /// `UserDefaults` returns an in-process write as written, so a write that changes only an integer's width is a
    /// change that the key's getter can observe.
    private static func isChanged(from lastObject: AnyObject?, to object: AnyObject?) -> Bool {
        !isSameObject(lastObject, object)
            && !PropertyListStorage.equal(lastObject, object, distinguishingIntegerWidths: true)
    }

    /// Returns whether two reads returned the same object, which makes a recursive comparison unnecessary.
    ///
    /// `UserDefaults` returns immutable values and keeps returning its cached object until the value changes, so
    /// an unrelated change usually rereads the identical object. Numbers are always compared by value, because
    /// tagged-pointer numbers are not documented to keep their types distinct by identity.
    private static func isSameObject(_ lhs: AnyObject?, _ rhs: AnyObject?) -> Bool {
        guard let lhs, let rhs, !(lhs is NSNumber) else {
            return false
        }

        return lhs === rhs
    }

    // MARK: Private Instance Interface

    /// Reads and compares observed keys until no change is pending.
    ///
    /// Only one caller reconciles at a time. Another caller records its work and returns, and the reconciling caller
    /// performs it before finishing.
    private func reconcile() {
        let firstPass: (reconciliation: Int, observedKeys: [ObservedKey], changeCount: Int)? = lock.withLockUnchecked {
            guard !isReconciling else {
                return nil
            }

            isReconciling = true
            reconciliationCount &+= 1
            hasPendingChange = false

            return (reconciliationCount, observedKeys, changeCount)
        }

        guard let firstPass else {
            return
        }

        reconcile(firstPass: firstPass)
    }

    private func reconcile(firstPass: (reconciliation: Int, observedKeys: [ObservedKey], changeCount: Int)) {
        var pass: (observedKeys: [ObservedKey], changeCount: Int)? = (firstPass.observedKeys, firstPass.changeCount)

        while let currentPass = pass {
            for observedKey in currentPass.observedKeys {
                reconcile(observedKey, reconciliation: firstPass.reconciliation, changeCount: currentPass.changeCount)
            }

            pass = takePendingKeys()
        }
    }

    /// Reads `observedKey` once and notifies each of its registrations whose comparison value differs from the read,
    /// or that joined during `reconciliation` and has a change reported after its first read began.
    ///
    /// `changeCount` is the number of changes reported when the pass began.
    private func reconcile(_ observedKey: ObservedKey, reconciliation: Int, changeCount: Int) {
        guard let userDefaults else {
            return
        }

        // Read, compare, and notify without the lock held: an overridden getter, `isEqual(_:)`, or an observer can
        // write the store, report a change synchronously, register, or deregister.
        let object = userDefaults.object(forKey: observedKey.keyID) as AnyObject?

        // New registrations are appended. If the last registration has been compared, every registration in this
        // pass saw the same previous read. When the identical object is still current, no comparison value needs
        // replacing and no registration can have a pending first change.
        var previousComparison: (lastObject: AnyObject?, isChanged: Bool)?

        if let last = observedKey.observations.last, last.hasBeenCompared {
            let lastObject = last.lastObject
            let isChanged = Self.isChanged(from: lastObject, to: object)

            guard isChanged || lastObject !== object else {
                return
            }

            previousComparison = (lastObject, isChanged)
        }

        for observation in observedKey.observations {
            observation.hasBeenCompared = true
            let lastObject = observation.lastObject

            // The latest read is kept even when it is equal, so the next read of an unchanged value is the same object.
            if lastObject !== object {
                observation.lastObject = object
            }

            let isChanged: Bool

            if let unsettledJoin = observation.unsettledJoin {
                observation.unsettledJoin = nil

                isChanged = (
                    unsettledJoin.reconciliation == reconciliation
                        && unsettledJoin.changeCountBeforeRead != changeCount
                ) || Self.isChanged(from: lastObject, to: object)
            } else if let previousComparison, previousComparison.lastObject === lastObject {
                // Comparing the same object with the same read repeats the previous result, for numbers too.
                isChanged = previousComparison.isChanged
            } else {
                isChanged = Self.isChanged(from: lastObject, to: object)
                previousComparison = (lastObject, isChanged)
            }

            // An observer notified earlier in this loop can deregister a later one.
            guard
                isChanged,
                let observer = observation.observer,
                !lock.withLockUnchecked({ observation.isInvalidated })
            else {
                continue
            }

            observer.observeValue(
                forKeyPath: observedKey.keyID,
                of: userDefaults,
                change: Self.settingChange,
                context: observation.context
            )
        }
    }

    /// Returns the observed keys, with the registrations each has when the pass begins, to read after a change, and
    /// the number of changes reported by then, or releases reconciliation and returns `nil` when no change is pending.
    ///
    /// A key is read even when its observers have been deallocated, so its comparison values stay current until its
    /// registrations are removed.
    private func takePendingKeys() -> (observedKeys: [ObservedKey], changeCount: Int)? {
        lock.withLockUnchecked {
            guard hasPendingChange else {
                // Release reconciliation while holding the lock so a concurrent change cannot be recorded between the
                // final check and the release.
                isReconciling = false

                return nil
            }

            hasPendingChange = false

            return (observedKeys, changeCount)
        }
    }

    @objc
    private func userDefaultsDidChange(_ notification: Notification) {
        let firstPass: (reconciliation: Int, observedKeys: [ObservedKey], changeCount: Int)? = lock.withLockUnchecked {
            changeCount &+= 1

            guard !observedKeys.isEmpty else {
                return nil
            }

            guard !isReconciling else {
                hasPendingChange = true

                return nil
            }

            isReconciling = true
            reconciliationCount &+= 1
            hasPendingChange = false

            return (reconciliationCount, observedKeys, changeCount)
        }

        guard let firstPass else {
            return
        }

        reconcile(firstPass: firstPass)
    }
}

// MARK: - ObservedKey Definition

extension UserDefaultsKeyChangeMonitor {
    /// The registrations for one key, which share each read of the key.
    ///
    /// `keyID` is the identifier of the registration that first joined the key, and can outlive that registration.
    private struct ObservedKey {
        let keyID: String
        let literalKeyID: [UInt16]
        var observations: [UserDefaultsKeyChangeObservation]
    }
}

// MARK: - PendingRead Definition

extension UserDefaultsKeyChangeMonitor {
    /// A thread's read of a key's first comparison value, and the registrations that share it.
    ///
    /// `observations` is protected by the monitor's lock.
    private final class PendingRead {
        let changeCountBeforeRead: Int
        let keyID: String
        let literalKeyID: [UInt16]
        var observations: [UserDefaultsKeyChangeObservation]

        private let thread: pthread_t

        init(observation: UserDefaultsKeyChangeObservation, thread: pthread_t, changeCountBeforeRead: Int) {
            self.changeCountBeforeRead = changeCountBeforeRead
            self.thread = thread

            keyID = observation.keyID
            literalKeyID = observation.literalKeyID
            observations = [observation]
        }

        /// Returns whether this is a read, on `thread`, of the key whose identifier has the code units `literalKeyID`.
        ///
        /// The reading thread is running until the read is removed, so its identifier cannot be reused meanwhile.
        func isReading(_ literalKeyID: [UInt16], on thread: pthread_t) -> Bool {
            pthread_equal(self.thread, thread) != 0 && self.literalKeyID == literalKeyID
        }
    }
}
