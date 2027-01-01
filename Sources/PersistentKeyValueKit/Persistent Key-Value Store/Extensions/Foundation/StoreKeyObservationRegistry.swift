//
//  StoreKeyObservationRegistry.swift
//  PersistentKeyValueKit
//
//  Created by Kyle Hughes on 11/17/26.
//

import Foundation
import os

/// A registration that delivers one Foundation store's changes for one key to one observer.
internal protocol StoreKeyObservation: AnyObject {
    /// The context supplied when the observer was registered.
    var context: UnsafeMutableRawPointer? { get }

    /// The UTF-16 code units of the observed key's identifier, read once with ``LiteralKeyID/codeUnits(of:)`` when the
    /// observation is created.
    ///
    /// The registry compares these with its lock held, so the observation must not read them from the identifier on
    /// demand.
    var literalKeyID: [UInt16] { get }

    /// The registered observer, or `nil` after it has been deallocated.
    var observer: NSObject? { get }

    /// Starts delivering changes to the observer.
    ///
    /// The registry calls this once, after the observation is registered, so a callback delivered during activation
    /// can deregister it. Activation must have no lasting effect when ``invalidate()`` is called before or during it.
    func activate()

    /// Stops delivering changes to the observer.
    ///
    /// The registry calls this once, after the observation is removed. It can run before, during, or after
    /// ``activate()``, on any thread.
    func invalidate()
}

/// The observations registered with one Foundation store instance that are not delivered by key-value observation.
///
/// Registrations are tracked per observer, key, and context so deregistering one key leaves the observer's other
/// registrations intact. Key identifiers are compared literally, as Foundation compares keys, so canonically equivalent
/// spellings are different keys. Registrations whose observer has been deallocated are released on the next
/// registration or deregistration.
///
/// Activation, invalidation, and the release of any observer or observation reference run after the lock is unlocked,
/// because each can deregister from this registry again. Key identifiers are compared by code units read before the
/// lock is taken, because reading an identifier bridged from an `NSString` calls the object's methods, which can do the
/// same.
internal final class StoreKeyObservationRegistry: @unchecked Sendable {
    private let lock: OSAllocatedUnfairLock<Void>
    private var observationsByKey: [[UInt16]: [any StoreKeyObservation]]

    // MARK: Private Initialization

    private init() {
        lock = OSAllocatedUnfairLock()
        observationsByKey = [:]
    }

    // MARK: Internal Static Interface

    internal static func hasObservations(for store: NSObject) -> Bool {
        guard let registry = association.valueIfCreated(for: store) else {
            return false
        }

        return registry.lock.withLockUnchecked { !registry.observationsByKey.isEmpty }
    }

    /// Returns the registry for the given store, creating it the first time it is requested.
    ///
    /// The registry is retained by the store, so it lives exactly as long as the store instance.
    internal static func registry(for store: NSObject) -> StoreKeyObservationRegistry {
        association.value(for: store) {
            StoreKeyObservationRegistry()
        }
    }

    // MARK: Internal Instance Interface

    /// Registers `observation`, then activates it.
    ///
    /// The observation is registered before it is activated, so a callback delivered during activation can deregister
    /// it.
    internal func insert(_ observation: any StoreKeyObservation) {
        let (removed, liveObservers) = lock.withLockUnchecked {
            insertObservation(observation, into: &observationsByKey[observation.literalKeyID, default: []])
        }

        // Release the observers after the lock is unlocked.
        withExtendedLifetime(liveObservers) {}

        for observation in removed {
            observation.invalidate()
        }

        observation.activate()
    }

    /// Removes every matching registration, then invalidates each one outside the lock.
    ///
    /// A concurrent call finds no matching registration and can return before the first call has invalidated them, so
    /// a notification posted in that window can still start a callback.
    internal func remove(_ observer: NSObject, keyID: String, context: UnsafeMutableRawPointer?) {
        let literalKeyID = LiteralKeyID.codeUnits(of: keyID)

        let (removed, liveObservers) = lock.withLockUnchecked { () -> ([any StoreKeyObservation], [NSObject]) in
            guard var bucket = observationsByKey.removeValue(forKey: literalKeyID) else {
                return ([], [])
            }

            let result = removeObservations(in: &bucket, matching: (observer, context))

            if !bucket.isEmpty {
                observationsByKey[literalKeyID] = bucket
            }

            return result
        }

        // Release the observers after the lock is unlocked.
        withExtendedLifetime(liveObservers) {}

        for observation in removed {
            observation.invalidate()
        }
    }

    // MARK: Private Static Interface

    private static let association = ObjectAssociation<StoreKeyObservationRegistry>()

    // MARK: Private Instance Interface

    private func insertObservation(
        _ observation: any StoreKeyObservation,
        into bucket: inout [any StoreKeyObservation]
    ) -> (removed: [any StoreKeyObservation], liveObservers: [NSObject]) {
        let result = removeObservations(in: &bucket, matching: nil)
        bucket.append(observation)

        return result
    }

    /// Removes the observations in `bucket` whose observer has been deallocated or that match `target`, returning them
    /// and every live observer read. Must be called with the lock held.
    ///
    /// Reading a weak observer retains it, and that reference becomes the last one if the observer is released on
    /// another thread. A removed observation can hold the last reference to an identifier bridged from an `NSString`.
    /// Releasing either can run a `deinit` that deregisters, so the caller releases the returned references only after
    /// the lock is unlocked.
    private func removeObservations(
        in bucket: inout [any StoreKeyObservation],
        matching target: (observer: NSObject, context: UnsafeMutableRawPointer?)?
    ) -> (removed: [any StoreKeyObservation], liveObservers: [NSObject]) {
        var liveObservers: [NSObject] = []
        var removed: [any StoreKeyObservation] = []

        bucket.removeAll { observation in
            // An observer that deregisters from its own `deinit` already reads as `nil` here.
            guard let observer = observation.observer else {
                removed.append(observation)

                return true
            }

            liveObservers.append(observer)

            guard
                let target,
                observer === target.observer,
                observation.context == target.context
            else {
                return false
            }

            removed.append(observation)

            return true
        }

        return (removed, liveObservers)
    }
}
