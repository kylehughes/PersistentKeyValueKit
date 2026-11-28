//
//  PersistentKeyValuePublisher.swift
//  PersistentKeyValueKit
//
//  Created by Kyle Hughes on 5/2/26.
//

import Combine
import Foundation
import os

/// A Combine `Publisher` that produces values for a key in a ``PersistentKeyValueStore`` as changes occur.
///
/// `PersistentKeyValuePublisher` observes the same store changes as ``PersistentKeyValues``. By default, each
/// subscription emits the current value, followed by subsequent changes. The current value is read when the publisher
/// receives its subscriber, and it is delivered when the subscriber first requests demand, even if the key changed in
/// between; any such change is delivered after it. To observe only changes without the initial value, pass
/// `emitsInitialValue: false`.
///
/// If downstream demand is exhausted, subsequent changes are coalesced. When more demand is requested, the publisher
/// emits the latest current value instead of replaying every intermediate transition.
///
/// Each change value is read from the store after the store reports a change, and values are delivered serially in
/// the order they are read. Changes that occur close together can be observed as one value, and consecutive values can
/// be equal. A representation may write the observed key while decoding; that write is delivered as a later value. A
/// subscription that is cancelled while its value is being read, including by the representation, does not deliver
/// that value.
///
/// - Important: The publisher does not schedule delivery on any queue. Values are delivered synchronously on the
///   thread that requests demand or that reports a store change, which can be a background thread. While one thread
///   is delivering values, changes reported on other threads are delivered by that thread, so a concurrent write can
///   return before its change is delivered. Likewise, while the subscriber is in `receive(subscription:)`, only the
///   subscribing thread delivers values. Demand requested and changes reported on other threads during that call
///   deliver nothing themselves. When the subscribing thread requests demand or reports a store change during that
///   call, it delivers values until none is deliverable, including values that other threads made deliverable, before
///   `receive(subscription:)` returns. When `receive(subscription:)` returns, the subscribing thread delivers any
///   deliverable values still queued. Blocking in `receive(subscription:)` while waiting for another thread to deliver
///   a value will deadlock. Use `receive(on: DispatchQueue.main)` before updating UI.
/// - Important: Each subscription registers with the store. It deregisters when the subscription is cancelled or
///   released.
/// - Note: For `UserDefaults` keys whose identifiers are empty, begin with `@`, contain a period (`.`) code unit
///   (even inside a combined character) or NUL, or are `valueForKey:` or `ValueForKey:`, only changes made in the
///   current process request a read of the key. Changes made by another process, such as an app extension that shares
///   an app group, or caused only by `addSuite(named:)` or `removeSuite(named:)`, are not delivered by themselves and
///   can become visible when a later in-process change is read.
///   For other `UserDefaults` keys, key-value observation does not report a write of a value that Foundation considers
///   equal to the stored value, such as an `Int64` over an equal `Int32` or `-0.0` over `0.0`, so the observed value
///   can remain the previous, numerically equal value.
/// - SeeAlso: ``PersistentKeyProtocol/changesPublisher(in:)`` for observing only subsequent changes.
/// - SeeAlso: ``PersistentKeyValues`` for observing changes from async code.
public struct PersistentKeyValuePublisher<Key> where Key: PersistentKeyProtocol {
    /// Whether each subscription emits the current value before later changes.
    public let emitsInitialValue: Bool

    /// The key being observed.
    public let key: Key

    /// The store that the key is being observed in.
    public let store: any PersistentKeyValueStore

    // MARK: Public Initialization

    /// Creates a Combine `Publisher` that produces values for a key in a ``PersistentKeyValueStore`` as changes occur.
    ///
    /// - Parameter key: The key to observe.
    /// - Parameter store: The ``PersistentKeyValueStore`` to observe the key in.
    /// - Parameter emitsInitialValue: Whether each subscription emits the current value before later changes. Defaults
    ///   to `true`.
    @inlinable
    public init(
        _ key: Key,
        store: any PersistentKeyValueStore,
        emitsInitialValue: Bool = true
    ) {
        self.key = key
        self.store = store
        self.emitsInitialValue = emitsInitialValue
    }
}

// MARK: - Publisher Extension

extension PersistentKeyValuePublisher: Publisher {
    // MARK: Public Typealiases

    public typealias Failure = Never
    public typealias Output = Key.Value

    // MARK: Publisher Implementation

    public func receive<Downstream>(subscriber: Downstream)
    where
        Downstream: Subscriber,
        Downstream.Failure == Failure,
        Downstream.Input == Output
    {
        let subscription = Subscription(
            downstream: subscriber,
            key: key,
            store: store,
            emitsInitialValue: emitsInitialValue
        )

        subscriber.receive(subscription: subscription)
        subscription.finishSubscribing()
    }
}

// MARK: - Subscription Definition

extension PersistentKeyValuePublisher {
    /// A subscription that bridges `PersistentKeyValueStore` changes to a Combine subscriber.
    ///
    /// - Important: This type is manually `Sendable` because `PersistentKeyValueStore` cannot require `Sendable`
    ///   conformance from `UserDefaults` or `NSUbiquitousKeyValueStore`. Access to mutable subscription state is
    ///   protected by `core`'s lock, and conforming stores are required to be thread-safe.
    private final class Subscription<Downstream>:
        Combine.Subscription,
        PersistentKeyValueSubscriptionHandoffObserving,
        @unchecked Sendable
    where
        Downstream: Subscriber,
        Downstream.Failure == Never,
        Downstream.Input == Key.Value
    {
        internal var didFinishSubscribing: (() -> Void)?

        private let bridge: StoreKeyObserverBridge
        private let core: Core

        // MARK: Core Definition

        /// Holds mutable subscription state in a reference type so Swift does not emit generic value witness tables for
        /// the combined `(Key, Downstream)` state struct, while letting `bridge` invoke change handling without
        /// retaining the `Subscription` wrapper.
        private final class Core: StoreKeyObserverHandler, @unchecked Sendable {
            private let key: Key
            private let lock = OSAllocatedUnfairLock()
            private let store: any PersistentKeyValueStore

            private var demand: Subscribers.Demand = .none
            private var downstream: Downstream?
            private var hasPendingChange = false
            private var isCancelled = false
            private var isEmitting = false
            private var pendingInitialValue: Key.Value?
            /// The thread that is delivering the subscription to the subscriber, or `nil` once delivery returns.
            ///
            /// Until then, only this thread delivers values, so another thread cannot call the subscriber while it is
            /// still receiving the subscription. When delivery returns, this thread delivers the values queued
            /// meanwhile.
            private var subscribingThread: pthread_t?

            // MARK: Internal Initialization

            internal init(downstream: Downstream, key: Key, store: any PersistentKeyValueStore) {
                self.downstream = downstream
                self.key = key
                self.store = store
                // The publisher creates the subscription on the thread that delivers it to the subscriber.
                subscribingThread = pthread_self()
            }

            // MARK: StoreKeyObserverHandler Implementation

            internal func handleStoreKeyChange() {
                let shouldEmit = lock.withLockUnchecked { () -> Bool in
                    guard !isCancelled else {
                        return false
                    }

                    hasPendingChange = true

                    // A thread that is already emitting, or that is still subscribing, delivers the values queued here.
                    guard canBecomeEmitter() else {
                        return false
                    }

                    isEmitting = true

                    return true
                }

                guard shouldEmit else {
                    return
                }

                emitUntilDrained()
            }

            // MARK: Internal Instance Interface

            internal func cancel(deregistering bridge: StoreKeyObserverBridge) {
                let released = lock.withLockUnchecked { () -> (Downstream?, Key.Value?)? in
                    guard !isCancelled else {
                        return nil
                    }

                    let released = (downstream, pendingInitialValue)

                    demand = .none
                    downstream = nil
                    hasPendingChange = false
                    isCancelled = true
                    pendingInitialValue = nil

                    return released
                }

                guard let released else {
                    return
                }

                // Releasing the subscriber can run a `deinit` that cancels this subscription again, so release it only
                // after the lock is unlocked.
                withExtendedLifetime(released) {}

                store.deregister(bridge, for: key, context: nil)
            }

            internal func finishSubscribing(beforeDelivering: (() -> Void)?) {
                let deliversQueuedValues = lock.withLockUnchecked { () -> Bool in
                    subscribingThread = nil

                    guard !isEmitting, canEmit() else {
                        return false
                    }

                    // Become the emitter under the lock that ends subscription delivery, so a thread that requests
                    // demand after the lock is unlocked cannot deliver the values queued while subscribing.
                    isEmitting = true

                    return true
                }

                beforeDelivering?()

                guard deliversQueuedValues else {
                    return
                }

                emitUntilDrained()
            }

            internal func request(_ demand: Subscribers.Demand) {
                guard demand > .none else {
                    return
                }

                let shouldEmit = lock.withLockUnchecked { () -> Bool in
                    guard !isCancelled else {
                        return false
                    }

                    self.demand += demand

                    guard canBecomeEmitter() else {
                        return false
                    }

                    isEmitting = true

                    return true
                }

                guard shouldEmit else {
                    return
                }

                emitUntilDrained()
            }

            internal func setInitialValue(_ initialValue: Key.Value) {
                lock.withLockUnchecked {
                    pendingInitialValue = initialValue
                }
            }

            // MARK: Private Instance Interface

            /// Whether the current thread can start delivering values. Must be called with the lock held.
            private func canBecomeEmitter() -> Bool {
                guard !isEmitting else {
                    return false
                }

                guard let subscribingThread else {
                    return true
                }

                return pthread_equal(subscribingThread, pthread_self()) != 0
            }

            private func canEmit() -> Bool {
                !isCancelled
                    && downstream != nil
                    && demand > .none
                    && (pendingInitialValue != nil || hasPendingChange)
            }

            /// Delivers values until none can be delivered, then releases emitter ownership. The caller must own it.
            private func emitUntilDrained() {
                while let emission = nextEmission() {
                    // The emission can hold the last reference to the subscriber after a concurrent cancellation, so
                    // keep it alive until the lock is unlocked.
                    withExtendedLifetime(emission) {
                        deliver(emission)
                    }
                }
            }

            private func deliver(_ emission: Emission) {
                let value: Key.Value

                switch emission.value {
                case .current:
                    // Read outside the lock: decoding can write the observed key and report a change synchronously.
                    value = store.get(key)
                case let .initial(initialValue):
                    value = initialValue
                }

                // Decoding runs consumer code that can cancel this subscription.
                guard !lock.withLockUnchecked({ isCancelled }) else {
                    return
                }

                let additionalDemand = emission.downstream.receive(value)

                lock.withLockUnchecked {
                    if !isCancelled {
                        demand += additionalDemand
                    }
                }
            }

            private func nextEmission() -> Emission? {
                lock.withLockUnchecked { () -> Emission? in
                    guard canEmit(), let downstream else {
                        // Release emitter ownership while holding the state lock so a concurrent callback cannot queue
                        // a change between the final emission check and ownership release.
                        isEmitting = false

                        return nil
                    }

                    let value: EmissionValue

                    if let initialValue = pendingInitialValue {
                        pendingInitialValue = nil
                        value = .initial(initialValue)
                    } else {
                        hasPendingChange = false
                        value = .current
                    }

                    if demand != .unlimited {
                        demand -= .max(1)
                    }

                    return Emission(downstream: downstream, value: value)
                }
            }
        }

        // MARK: Emission Definition

        /// A value reserved for delivery, with its demand already consumed.
        private struct Emission {
            let downstream: Downstream
            let value: EmissionValue
        }

        private enum EmissionValue {
            /// The current value, read after the reservation is made and the lock is released.
            case current
            /// The value read when the subscription was created.
            case initial(Key.Value)
        }

        // MARK: Internal Initialization

        internal init(
            downstream: Downstream,
            key: Key,
            store: any PersistentKeyValueStore,
            emitsInitialValue: Bool
        ) {
            let core = Core(downstream: downstream, key: key, store: store)
            let changeHandler: any StoreKeyObserverHandler = core

            self.core = core
            bridge = StoreKeyObserverBridge(keyID: key.id) {
                changeHandler.handleStoreKeyChange()
            }

            store.register(
                observer: bridge,
                for: key,
                with: nil,
                and: #selector(StoreKeyObserverBridge.didReceive(_:))
            )

            guard emitsInitialValue else {
                return
            }

            core.setInitialValue(store.get(key))
        }

        // MARK: Deinitialization

        deinit {
            cancel()
        }

        // MARK: Subscription Implementation

        internal func request(_ demand: Subscribers.Demand) {
            core.request(demand)
        }

        internal func cancel() {
            core.cancel(deregistering: bridge)
        }

        // MARK: Internal Instance Interface

        /// Ends subscription delivery and delivers the values that other threads queued while it was in progress.
        internal func finishSubscribing() {
            core.finishSubscribing(beforeDelivering: didFinishSubscribing)
        }
    }
}

// MARK: - Subscription Handoff Observing Definition

/// A subscription that lets tests run code when the subscribing thread stops being the only thread that delivers
/// values.
protocol PersistentKeyValueSubscriptionHandoffObserving: AnyObject {
    /// Runs on the subscribing thread after the subscriber returns from `receive(subscription:)`, before the values
    /// queued while it subscribed are delivered.
    ///
    /// Set it from `receive(subscription:)`. It is only read on the subscribing thread.
    var didFinishSubscribing: (() -> Void)? { get set }
}
