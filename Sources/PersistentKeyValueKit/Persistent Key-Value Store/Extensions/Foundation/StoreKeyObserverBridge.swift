//
//  StoreKeyObserverBridge.swift
//  PersistentKeyValueKit
//
//  Created by Kyle Hughes on 11/27/26.
//

import Foundation

/// A non-generic Objective-C observer that forwards key-value observation and `NSUbiquitousKeyValueStore` change
/// notifications for a single key to a Swift callback.
///
/// Keeping the `NSObject` subclass non-generic avoids instantiating a separate Objective-C class in the runtime for
/// every observed `Key` or Combine `Downstream` type.
internal final class StoreKeyObserverBridge: NSObject, Sendable {
    private let keyID: String
    private let onChange: @Sendable () -> Void

    // MARK: Internal Initialization

    internal init(keyID: String, onChange: @escaping @Sendable () -> Void) {
        self.keyID = keyID
        self.onChange = onChange

        super.init()
    }

    // MARK: NSObject Implementation

    /// - SeeAlso: https://forums.swift.org/t/crash-when-running-in-swift-6-language-mode/72431/2
    @objc
    internal nonisolated func didReceive(_ notification: Notification) {
        guard NSUbiquitousKeyValueStore.changeNotification(notification, mayAffectKeyID: keyID) else {
            return
        }

        onChange()
    }

    /// - SeeAlso: https://forums.swift.org/t/crash-when-running-in-swift-6-language-mode/72431/2
    internal nonisolated override func observeValue(
        forKeyPath keyPath: String?,
        of object: Any?,
        change: [NSKeyValueChangeKey: Any]?,
        context: UnsafeMutableRawPointer?
    ) {
        guard keyPath == nil || keyPath == keyID else {
            return
        }

        onChange()
    }
}

/// Transfers a ``PersistentKeyValueStore`` existential across `@Sendable` boundaries for observation callbacks.
///
/// Conforming stores are required by ``PersistentKeyValueStore`` to be thread-safe.
internal struct UncheckedSendableStore: @unchecked Sendable {
    internal let store: any PersistentKeyValueStore

    internal init(_ store: any PersistentKeyValueStore) {
        self.store = store
    }
}

/// Erases non-`Sendable` generic parameters (such as Combine's `Subscriber`) at the `@Sendable` observer boundary.
internal protocol StoreKeyObserverHandler: Sendable {
    func handleStoreKeyChange()
}
