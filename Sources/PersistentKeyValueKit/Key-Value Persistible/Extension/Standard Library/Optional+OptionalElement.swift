//
//  Optional+OptionalElement.swift
//  PersistentKeyValueKit
//
//  Created by Kyle Hughes on 11/19/26.
//

// MARK: - OptionalElement Definition

/// An `Optional`, used to constrain conformances to collections of optionals and to find a `nil` value at any level of
/// nesting.
@usableFromInline
internal protocol OptionalElement {
    associatedtype Wrapped

    var optionalValue: Wrapped? { get }

    static func nonNilElements(in values: [Self]) -> [Wrapped]
}

extension OptionalElement {
    /// The wrapped value, if any, as `Any`.
    var wrappedObject: Any? {
        optionalValue.map {
            $0 as Any
        }
    }
}

// MARK: - OptionalElement Extension

extension Optional: OptionalElement {
    @inlinable
    var optionalValue: Wrapped? {
        self
    }

    /// Filter one level of optionals. Unwrap here so unspecialized callers avoid dispatching through
    /// the protocol for every element.
    @inlinable
    static func nonNilElements(in values: [Self]) -> [Wrapped] {
        var result: [Wrapped] = []
        result.reserveCapacity(values.count)

        for case let value? in values {
            result.append(value)
        }

        return result
    }
}
