//
//  Dictionary<String, KeyValuePersistible>+KeyValuePersistible.swift
//  PersistentKeyValueKit
//
//  Created by Kyle Hughes on 10/7/24.
//

import Foundation

// MARK: - KeyValuePersistible Extension

extension Dictionary: KeyValuePersistible where Key == String, Value: KeyValuePersistible {
    // MARK: Public Static Interface

    /// The representation of a `String`-keyed dictionary in a ``PersistentKeyValueStore``.
    ///
    /// Writes are all or nothing: if any value fails to encode, the store or container is left unchanged, so a failed
    /// write never partially overwrites a stored dictionary. Values that encode to `nil`, such as `nil` optionals, are
    /// omitted. A value representation defined outside this package writes each entry with its
    /// ``PersistentKeyValueRepresentation/set(_:to:in:)-91w4n``, which fails when it leaves the requested entry absent,
    /// as the default writer does when the value's `encode` returns `nil`. A custom writer can supply a valid entry
    /// independently of the value's scalar `encode`. Ordinary reads keep every entry that decodes and omit entries that
    /// fail to decode, because entries are independent. Checked conversion through ``decode(storageObject:format:)``,
    /// which migration uses, fails if any entry fails to decode (unless a custom value representation's container hook
    /// omits nested entries).
    ///
    /// Foundation keeps keys that Swift treats as equal as separate entries, such as canonically equivalent spellings
    /// like composed and decomposed "café", or keys that differ only in unpaired UTF-16 surrogates, which Swift
    /// repairs. A Swift dictionary holds at most one of them. An ordinary read of a stored dictionary with such keys
    /// keeps at most one of the entries, which one is unspecified, and omits it if its value cannot decode. Checked
    /// conversion fails instead.
    ///
    /// An ordinary read leaves undecodable and colliding entries in storage, but the native setters replace the whole
    /// dictionary in the writable defaults domain or iCloud store. Writing the decoded dictionary back therefore
    /// deletes the omitted entries there, even when you edited only a different entry, and on iCloud that deletion can
    /// propagate to other devices. An older client that cannot decode an entry written by a newer one erases it by
    /// saving an edit. If an added suite supplied the dictionary, the write hides that suite's dictionary, which
    /// keeps its entries. If a higher-priority domain such as a launch argument supplies the dictionary, saving an
    /// edit still replaces the writable-domain dictionary, including entries the getter never returned, while the
    /// override keeps supplying the visible value. An optional or proxy representation preserves its wrapped reader's
    /// filtering, as does a built-in collection that nests it, so a checked migration can succeed with fewer entries
    /// when an external reader filters.
    @inlinable
    public static var persistentKeyValueRepresentation: some PersistentKeyValueRepresentation<Self> {
        PrimitivePersistentKeyValueRepresentation()
    }
}

// MARK: - BuiltInContainerPrimitive Extension

extension Dictionary: BuiltInContainerPrimitive where Key == String, Value: KeyValuePersistible {}

// MARK: - BuiltInPrimitive Extension

extension Dictionary: BuiltInPrimitive where Key == String, Value: KeyValuePersistible {}

// MARK: - PrimitiveKeyValuePersistible Extension

extension Dictionary: PrimitiveKeyValuePersistible
where
    Key == String,
    Value: KeyValuePersistible
{
    /// Decodes a dictionary from a stored `[String: Any]` dictionary.
    ///
    /// Throws if any entry fails to decode, or if the stored dictionary has keys that Swift treats as equal, such as
    /// canonically equivalent spellings or keys that differ only in unpaired UTF-16 surrogates, which a Swift dictionary
    /// cannot hold separately. This checked conversion is stricter than
    /// ordinary reads, which omit entries that fail to decode, so a migration reports the failure instead of dropping
    /// data. Built-in value representations decode each entry with their own checked conversion and rethrow the first
    /// error. Other value representations decode each entry with their
    /// ``PersistentKeyValueRepresentation/get(_:from:)-teh7`` exactly as it is implemented and throw
    /// ``PersistentKeyValueConversionError/invalidStorageValue`` when it returns `nil`.
    @inlinable
    public static func decode(
        storageObject: Any,
        format: PersistentKeyValueStorageFormat
    ) throws -> [String: Value] {
        guard let objects = storageObject as? [String: Any] else {
            throw PersistentKeyValueConversionError.invalidStorageValue
        }

        // Bridging to a Swift dictionary merges canonically equivalent keys that Foundation stores separately.
        if let nativeObjects = storageObject as? NSDictionary, nativeObjects.count != objects.count {
            throw PersistentKeyValueConversionError.invalidStorageValue
        }

        return try Value.persistentKeyValueRepresentation.checkedDictionary(decoding: objects)
    }

    /// Encodes the dictionary into a `[String: Any]` dictionary.
    ///
    /// Throws if any value fails to encode. Built-in value representations encode each value with their own checked
    /// conversion, omit values that encode to `nil`, and rethrow the first error. Other value representations encode
    /// each entry with their ``PersistentKeyValueRepresentation/set(_:to:in:)-91w4n`` exactly as it is implemented and
    /// throw ``PersistentKeyValueConversionError/encodingFailed`` when it leaves the entry absent or writes an entry
    /// that is not a property list that `UserDefaults` and `NSUbiquitousKeyValueStore` accept.
    @inlinable
    public func encode(format: PersistentKeyValueStorageFormat) throws -> Any? {
        try Value.persistentKeyValueRepresentation.checkedPropertyListDictionary(encoding: self)
    }

    // MARK: Interfacing with Property List Array

    /// Decodes every element of `propertyListArray` as a dictionary, returning `nil` if any element is not a
    /// dictionary.
    ///
    /// Entries of each dictionary that fail to decode are omitted, as in other dictionary reads.
    public static func get(from propertyListArray: [Any]) -> [Self]? {
        let representation = Value.persistentKeyValueRepresentation

        var originalArray: [Self] = []

        originalArray.reserveCapacity(propertyListArray.count)

        for propertyListElement in propertyListArray {
            guard let propertyListDictionary = propertyListElement as? [String: Any] else {
                return nil
            }

            originalArray.append(representation.dictionary(decoding: propertyListDictionary))
        }

        return originalArray
    }

    /// Replaces `propertyListArray` with the encoded dictionaries.
    ///
    /// Leaves `propertyListArray` unchanged if any entry of any dictionary fails to encode.
    @inlinable
    public static func set(_ values: [Self], to propertyListArray: inout [Any]) {
        guard
            let propertyListDictionaries = Value.persistentKeyValueRepresentation.propertyListDictionaries(
                encoding: values
            )
        else {
            return
        }

        propertyListArray = propertyListDictionaries
    }

    // MARK: Interfacing with Property List Dictionary

    /// Decodes the dictionary at `dictionaryKey`, returning `nil` if it is absent or is not a dictionary.
    ///
    /// Entries that fail to decode are omitted from the result but stay in storage. Writing the result back replaces
    /// the whole stored dictionary and deletes them.
    @inlinable
    public static func get(_ dictionaryKey: String, from propertyListDictionary: [String: Any]) -> Self? {
        guard let propertyListDictionary = propertyListDictionary[dictionaryKey] as? [String: Any] else {
            return nil
        }

        return Value.persistentKeyValueRepresentation.dictionary(decoding: propertyListDictionary)
    }

    /// Sets the encoded dictionary at `dictionaryKey`, omitting entries whose value encodes to `nil`.
    ///
    /// Leaves `propertyListDictionary` unchanged if any entry fails to encode, including an entry that the
    /// ``PersistentKeyValueRepresentation/set(_:to:in:)-91w4n`` of a value representation defined outside this package
    /// leaves absent, as the default implementation does for a value that encodes to `nil`.
    @inlinable
    public static func set(_ dictionaryKey: String, to value: Self, in propertyListDictionary: inout [String: Any]) {
        guard let encodedDictionary = Value.persistentKeyValueRepresentation.propertyListDictionary(encoding: value)
        else {
            return
        }

        propertyListDictionary[dictionaryKey] = encodedDictionary
    }

    // MARK: Interfacing with User Defaults

    /// Decodes the dictionary at `userDefaultsKey`, returning `nil` if it is absent or is not a dictionary.
    ///
    /// Entries that fail to decode, and all but one of any entries with keys that Swift treats as equal, are omitted
    /// from the result but stay in storage. Writing the result back replaces the whole dictionary in the writable domain
    /// and deletes the omitted entries there. If an added suite supplied the dictionary that was read, the write can hide
    /// that suite's dictionary, which keeps its entries.
    @inlinable
    public static func get(_ userDefaultsKey: String, from userDefaults: UserDefaults) -> Self? {
        guard let propertyListDictionary = userDefaults.dictionary(forKey: userDefaultsKey) else {
            return nil
        }

        return Value.persistentKeyValueRepresentation.dictionary(decoding: propertyListDictionary)
    }

    /// Writes the encoded dictionary, omitting entries whose value encodes to `nil`.
    ///
    /// Leaves `userDefaults` unchanged if any entry fails to encode, including an entry that the
    /// ``PersistentKeyValueRepresentation/set(_:to:in:)-91w4n`` of a value representation defined outside this package
    /// leaves absent, as the default implementation does for a value that encodes to `nil`.
    @inlinable
    public static func set(_ userDefaultsKey: String, to value: Self, in userDefaults: UserDefaults) {
        let representation = Value.persistentKeyValueRepresentation

        guard let propertyListDictionary = representation.propertyListDictionary(encoding: value) else {
            return
        }

        userDefaults.set(propertyListDictionary, forKey: userDefaultsKey)
    }

    // MARK: Interfacing with Ubiquitous Key-Value Store

    /// Decodes the dictionary at `ubiquitousStoreKey`, returning `nil` if it is absent or is not a dictionary.
    ///
    /// Entries that fail to decode, and all but one of any entries with keys that Swift treats as equal, are omitted
    /// from the result but stay in storage. Writing the result back replaces the whole stored dictionary and deletes them,
    /// and that deletion can propagate to the user's other devices.
    @inlinable
    public static func get(_ ubiquitousStoreKey: String, from ubiquitousStore: NSUbiquitousKeyValueStore) -> Self? {
        guard let propertyListDictionary = ubiquitousStore.dictionary(forKey: ubiquitousStoreKey) else {
            return nil
        }

        return Value.persistentKeyValueRepresentation.dictionary(decoding: propertyListDictionary)
    }

    /// Writes the encoded dictionary, omitting entries whose value encodes to `nil`.
    ///
    /// Leaves `ubiquitousStore` unchanged if any entry fails to encode, including an entry that the
    /// ``PersistentKeyValueRepresentation/set(_:to:in:)-91w4n`` of a value representation defined outside this package
    /// leaves absent, as the default implementation does for a value that encodes to `nil`.
    @inlinable
    public static func set(
        _ ubiquitousStoreKey: String,
        to value: Self,
        in ubiquitousStore: NSUbiquitousKeyValueStore
    ) {
        let representation = Value.persistentKeyValueRepresentation

        guard let propertyListDictionary = representation.propertyListDictionary(encoding: value) else {
            return
        }

        ubiquitousStore.set(propertyListDictionary, forKey: ubiquitousStoreKey)
    }
}

// MARK: - Container Conversion

extension Dictionary where Key == String {
    /// Reuses the key layout without copying a large reservation into every converted dictionary.
    @inlinable
    internal func mapStoredValues<Transformed>(
        _ transform: (Value) throws -> Transformed
    ) rethrows -> [String: Transformed] {
        // mapValues keeps the original capacity. An array can contain many copies of one sparse dictionary.
        if capacity / 4 <= count {
            return try mapValues(transform)
        }

        var result = [String: Transformed](minimumCapacity: count)

        for (key, value) in self {
            result.updateValue(try transform(value), forKey: key)
        }

        return result
    }
}

extension Dictionary where Key == String, Value: OptionalElement {
    /// When all values are present, reuse the key layout unless the table is sparse. Only `Optional` conforms to
    /// `OptionalElement`, so this dictionary yields a value for every key on the second pass too.
    @inlinable
    internal func mapNonNilValues<Transformed>(
        _ transform: (Value.Wrapped) -> Transformed
    ) -> [String: Transformed] {
        var presentCount = 0

        for value in values where value.optionalValue != nil {
            presentCount += 1
        }

        guard presentCount > 0 else {
            return [:]
        }

        if presentCount == count {
            return mapStoredValues { transform($0.optionalValue!) }
        }

        // Leave room for insertion in dense results, but avoid retaining a large table for a few survivors.
        let capacity = count / 4 <= presentCount ? count : presentCount
        var result = [String: Transformed](minimumCapacity: capacity)

        for (key, value) in self {
            if let value = value.optionalValue {
                result.updateValue(transform(value), forKey: key)
            }
        }

        return result
    }
}
