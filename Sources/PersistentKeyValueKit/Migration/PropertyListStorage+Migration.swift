//
//  PropertyListStorage+Migration.swift
//  PersistentKeyValueKit
//
//  Created by Kyle Hughes on 11/19/26.
//

import Foundation

// MARK: - Migration Extension

extension PropertyListStorage {
    // MARK: Internal Static Interface

    /// Verifies that an already-validated immutable property-list object survives binary property-list serialization as
    /// ``equal(_:_:)`` compares them, and optionally checks its serialized byte count against `maxByteCount`.
    ///
    /// A migration write commits the exact object returned by `encodeStorageValue`, as an ordinary `set` writes the
    /// encoded object, so a read in the same process returns what the representation encoded. A serialized property
    /// list stores an `NSDecimalNumber` as a double-precision real, which can round an integer or change how a
    /// representation decodes it, so a migration write of such an object fails before anything is written. An integer's
    /// width is not part of its stored value, so a write of an `Int32` does not fail even though other processes read
    /// it as a 64-bit integer.
    static func validatedStorableObject(_ object: Any, maxByteCount: Int? = nil) throws -> Any {
        let data = try PropertyListSerialization.data(fromPropertyList: object, format: .binary, options: 0)
        let frozen = try PropertyListSerialization.propertyList(from: data, options: [], format: nil)

        guard equal(object, frozen) else {
            throw PersistentKeyValueConversionError.encodingFailed
        }

        if let maxByteCount, data.count > maxByteCount {
            throw PersistentKeyValueConversionError.invalidStorageValue
        }

        return object
    }
}
