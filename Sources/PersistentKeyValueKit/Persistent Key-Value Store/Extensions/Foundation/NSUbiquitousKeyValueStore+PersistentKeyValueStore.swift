//
//  NSUbiquitousKeyValueStore+PersistentKeyValueStore.swift
//  PersistentKeyValueKit
//
//  Created by Kyle Hughes on 6/11/22.
//

import Foundation
import os

// MARK: - PersistentKeyValueStore Extension

extension NSUbiquitousKeyValueStore: PersistentKeyValueStore {
    /// The notification that is posted when the value of a key changes internally.
    ///
    /// Foundation posts `didChangeExternallyNotification` for changes that arrive from iCloud and for events such as
    /// quota violations, not for local writes. `PersistentKeyValueKit` therefore posts this notification for local
    /// writes and removals, with the writing store as the notification's object, so only observation registered with
    /// that same instance is notified. Use `NSUbiquitousKeyValueStore.default` for every read, write, and observation,
    /// as Apple requires.
    ///
    /// The store-level `set(_:to:)` and `remove(_:)` post it after each call, even when the key ignores the operation
    /// and leaves storage unchanged, such as a ``PersistentDebugKey`` in a Release build. A key's own `set(to:in:)` and
    /// `remove(from:)` post nothing, so use the store methods for local writes that observers must see. Migrations post
    /// it for the keys they write or remove.
    public static let didChangeInternallyNotification = NSNotification.Name(
        "NSUbiquitousKeyValueStore.DidChangeInternally"
    )

    /// The migration capability for this ubiquitous key-value store.
    public var migrationEndpoint: PersistentKeyValueMigrationEndpoint {
        PersistentKeyValueMigrationEndpoint(
            backend: UbiquitousKeyValueMigrationBackend(self)
        )
    }
    
    // MARK: Getting Values

    @inlinable
    public func get<Key>(_ key: Key) -> Key.Value where Key: PersistentKeyProtocol {
        key.get(from: self)
    }
    
    // MARK: Setting Values
    
    @inlinable
    public func set<Key>(_ key: Key, to value: Key.Value) where Key: PersistentKeyProtocol {
        key.set(to: value, in: self)
        
        Self.postInternalChangeNotification(for: key, from: self)
    }
    
    // MARK: Removing Values

    @inlinable
    public func remove<Key>(_ key: Key) where Key: PersistentKeyProtocol {
        key.remove(from: self)
        
        Self.postInternalChangeNotification(for: key, from: self)
    }
    
    // MARK: Observing Keys
    
    public func deregister<Key>(
        _ observer: NSObject,
        for key: Key,
        context: UnsafeMutableRawPointer?
    ) where Key : PersistentKeyProtocol {
        StoreKeyObservationRegistry.registry(for: self).remove(observer, keyID: key.id, context: context)
    }
    
    public func register<Key>(
        observer target: NSObject,
        for key: Key,
        with context: UnsafeMutableRawPointer?,
        and selector: Selector
    ) where Key: PersistentKeyProtocol {
        StoreKeyObservationRegistry.registry(for: self).insert(
            UbiquitousKeyValueStoreKeyObservation(
                observer: target,
                keyID: key.id,
                context: context,
                selector: selector,
                store: self
            )
        )
    }
    
    // MARK: Internal Static Interface
    
    /// Returns whether a change notification from this store may have changed the value for `keyID`.
    ///
    /// Apple permits external change notifications without a changed-keys list, and an account change replaces every
    /// value in the local store, so both are treated as changes to every key. Changed keys are compared literally, as
    /// the store compares keys, so a change to one spelling of a canonically equivalent key does not match another.
    internal static func changeNotification(_ notification: Notification, mayAffectKeyID keyID: String) -> Bool {
        let userInfo = notification.userInfo

        if userInfo?[reasonKey] as? Int == NSUbiquitousKeyValueStoreAccountChange {
            return true
        }

        guard let changedKeyIDs = userInfo?[changedKeysKey] as? [String] else {
            return true
        }

        return changedKeyIDs.contains {
            LiteralKeyID.match($0, keyID)
        }
    }

    @usableFromInline
    internal static func postInternalChangeNotification<Key>(
        for key: Key,
        from ubiquitousKeyValueStore: NSUbiquitousKeyValueStore
    ) where Key: PersistentKeyProtocol {
        postInternalChangeNotification(for: key.id, from: ubiquitousKeyValueStore)
    }
    
    @usableFromInline
    internal static func postInternalChangeNotification(
        for keyID: String,
        from ubiquitousKeyValueStore: NSUbiquitousKeyValueStore
    ) {
        let userInfo: [AnyHashable: Any] = [changedKeysKey: [keyID]]

        // Only package registrations can use the known key. If this check misses a registration that
        // receives the post, it filters the ordinary notification using userInfo.
        if StoreKeyObservationRegistry.hasObservations(for: ubiquitousKeyValueStore) {
            let notification = NSNotification(
                name: didChangeInternallyNotification,
                object: ubiquitousKeyValueStore,
                userInfo: userInfo
            )
            InternalChange.association.setValue(InternalChange(keyID: keyID), for: notification)
            NotificationCenter.default.post(notification as Notification)
        } else {
            NotificationCenter.default.post(
                name: didChangeInternallyNotification,
                object: ubiquitousKeyValueStore,
                userInfo: userInfo
            )
        }
    }

    // MARK: Private Static Interface

    private static let changedKeysKey = NSUbiquitousKeyValueStoreChangedKeysKey
    private static let reasonKey = NSUbiquitousKeyValueStoreChangeReasonKey
}

// MARK: - Internal Change Definition

/// Associates the key with the immutable notification created for a local write. NotificationCenter still
/// selects the recipients of each post, so a subscription started during delivery waits for the next one.
private final class InternalChange {
    static let association = ObjectAssociation<InternalChange>()

    let keyID: String

    init(keyID: String) {
        self.keyID = keyID
    }
}

// MARK: - UbiquitousKeyValueStoreKeyObservation Definition

/// Forwards a store's change notifications for one key to a registered observer's selector.
///
/// - Important: This type is manually `Sendable` because notifications are delivered on the posting thread. Access to
///   `isInvalidated` is protected by an unfair lock, its other stored properties are immutable after initialization,
///   and `observer` is a weak reference.
private final class UbiquitousKeyValueStoreKeyObservation: NSObject, StoreKeyObservation, @unchecked Sendable {
    let context: UnsafeMutableRawPointer?
    let keyID: String
    let literalKeyID: [UInt16]
    private(set) weak var observer: NSObject?

    private let isInvalidated: OSAllocatedUnfairLock<Bool>
    private let selector: Selector
    // The store retains this observation through its registry, so a strong reference would form a cycle. Only
    // `activate()` reads it, and the store's own registration calls that.
    private unowned let store: NSUbiquitousKeyValueStore

    // MARK: Internal Initialization

    init(
        observer: NSObject,
        keyID: String,
        context: UnsafeMutableRawPointer?,
        selector: Selector,
        store: NSUbiquitousKeyValueStore
    ) {
        self.context = context
        self.keyID = keyID
        self.observer = observer
        self.selector = selector
        self.store = store

        isInvalidated = OSAllocatedUnfairLock(initialState: false)
        literalKeyID = LiteralKeyID.codeUnits(of: keyID)

        super.init()
    }

    // MARK: StoreKeyObservation Implementation

    func activate() {
        NotificationCenter.default.addObserver(
            self,
            selector: #selector(didReceive(_:)),
            name: NSUbiquitousKeyValueStore.didChangeExternallyNotification,
            object: store
        )
        NotificationCenter.default.addObserver(
            self,
            selector: #selector(didReceiveInternalChange(_:)),
            name: NSUbiquitousKeyValueStore.didChangeInternallyNotification,
            object: store
        )

        // Invalidation that raced installation could have run before an observer was added, so remove it again.
        if isInvalidated.withLock({ $0 }) {
            NotificationCenter.default.removeObserver(self)
        }
    }

    func invalidate() {
        isInvalidated.withLock {
            $0 = true
        }

        NotificationCenter.default.removeObserver(self)
    }

    // MARK: Private Instance Interface

    @objc
    private func didReceiveInternalChange(_ notification: NSNotification) {
        // A caller can post the public name too, and Foundation can copy a notification while bridging it.
        // Only the original local notification can bypass the full payload check.
        guard let change = InternalChange.association.value(for: notification) else {
            didReceive(notification as Notification)
            return
        }

        guard
            !isInvalidated.withLock({ $0 }),
            let observer,
            LiteralKeyID.match(change.keyID, keyID)
        else {
            return
        }

        _ = observer.perform(selector, with: notification as Notification)
    }

    @objc
    private func didReceive(_ notification: Notification) {
        guard
            !isInvalidated.withLock({ $0 }),
            let observer,
            NSUbiquitousKeyValueStore.changeNotification(notification, mayAffectKeyID: keyID)
        else {
            return
        }

        _ = observer.perform(selector, with: notification)
    }
}

// MARK: - Static Accessors

extension PersistentKeyValueStore where Self == NSUbiquitousKeyValueStore {
    // MARK: Public Static Interface
    
    /// A convenient way to access `NSUbiquitousKeyValueStore.default`.
    @inlinable
    public static var ubiquitous: Self {
        .default
    }
}
