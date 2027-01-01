//
//  PropertyListStorage.swift
//  PersistentKeyValueKit
//
//  Created by Kyle Hughes on 9/15/26.
//

import Foundation

/// The rules by which Foundation stores keep property-list objects. Encoding, observation, and migration share these
/// rules.
internal enum PropertyListStorage {
    // MARK: Internal Static Interface

    /// Whether two storage objects have the same property-list types and values, recursively.
    ///
    /// A format-aware representation can decode objects differently when only their type differs, so verification
    /// distinguishes booleans from numbers, integers from reals, and single-precision from double-precision reals,
    /// which a binary property list preserves, even when they compare equal numerically. It also distinguishes an
    /// `NSDecimalNumber`, which only an exact copy preserves, from other reals, and compares decimals exactly. Reals
    /// and date intervals compare by bit pattern, as a binary property list keeps them, so a real `0.0` differs from
    /// `-0.0`, except that any two `NaN` values of the same width are equal regardless of payload or sign. Strings and
    /// dictionary keys compare by their literal UTF-16 contents, as Foundation stores them, rather than by Swift's
    /// canonical equivalence. The UIDs in a keyed archive's property list, which an in-memory store can hold, compare
    /// by value.
    ///
    /// By default, integers compare by value regardless of width: a property list stores an integer by its value, so
    /// `UserDefaults` returns an `Int32` as written only to the process that wrote it, and a 64-bit integer to other
    /// processes and launches. Pass `true` for `distinguishingIntegerWidths` when neither object has been serialized,
    /// such as in-memory values and in-process observation reads. Those objects keep an integer's width, which a
    /// representation can observe through `objCType`.
    static func equal(_ lhs: Any?, _ rhs: Any?, distinguishingIntegerWidths: Bool = false) -> Bool {
        guard let lhs else {
            return rhs == nil
        }
        guard let rhs else {
            return false
        }

        return equalObjects(
            lhs as AnyObject,
            rhs as AnyObject,
            distinguishingIntegerWidths: distinguishingIntegerWidths
        )
    }

    /// Returns an immutable deep copy of a property-list object that keeps every value exactly.
    ///
    /// Unlike binary property-list serialization, the copy keeps each number's Core Foundation type, including an
    /// integer's width and an `NSDecimalNumber`, which a serialized property list stores as a 64-bit integer and a
    /// double-precision real. A migration snapshot is such a copy of the stored object, so a representation decodes
    /// the value that an ordinary read returns.
    static func exactCopy(_ object: Any) throws -> Any {
        let object = object as AnyObject
        guard PropertyListSerialization.propertyList(object, isValidFor: .binary) else {
            throw PersistentKeyValueConversionError.invalidStorageValue
        }

        return immutableCopy(of: object)
    }

    // MARK: Private Static Interface

    /// Uses each object's Core Foundation type to select its Foundation class without repeatedly bridging
    /// whole containers. This also distinguishes a boolean from a number before comparing their values.
    private static func equalObjects(_ lhs: AnyObject, _ rhs: AnyObject, distinguishingIntegerWidths: Bool) -> Bool {
        let typeID = CFGetTypeID(lhs)
        guard typeID == CFGetTypeID(rhs) else {
            return false
        }

        switch typeID {
        case CFNumberGetTypeID():
            return numbersEqual(
                lhs as! NSNumber,
                rhs as! NSNumber,
                distinguishingIntegerWidths: distinguishingIntegerWidths
            )
        case CFBooleanGetTypeID():
            return (lhs as! NSNumber).boolValue == (rhs as! NSNumber).boolValue
        case CFStringGetTypeID():
            return (lhs as! NSString).isEqual(rhs)
        case CFDataGetTypeID():
            return (lhs as! NSData).isEqual(rhs)
        case CFDateGetTypeID():
            return realsEqual(
                (lhs as! NSDate).timeIntervalSinceReferenceDate,
                (rhs as! NSDate).timeIntervalSinceReferenceDate
            )
        case CFArrayGetTypeID():
            let lhs = lhs as! NSArray
            let rhs = rhs as! NSArray

            return lhs.count == rhs.count && (0 ..< lhs.count).allSatisfy { index in
                equalObjects(
                    lhs.object(at: index) as AnyObject,
                    rhs.object(at: index) as AnyObject,
                    distinguishingIntegerWidths: distinguishingIntegerWidths
                )
            }
        case CFDictionaryGetTypeID():
            return dictionariesEqual(
                lhs as! NSDictionary,
                rhs as! NSDictionary,
                distinguishingIntegerWidths: distinguishingIntegerWidths
            )
        case CFURLGetTypeID():
            return (lhs as! URL) == (rhs as! URL)
        default:
            return otherLeavesEqual(lhs, rhs)
        }
    }

    /// Foundation dictionaries keep keys that Swift strings would merge as canonically equivalent.
    private static func dictionariesEqual(
        _ lhs: NSDictionary,
        _ rhs: NSDictionary,
        distinguishingIntegerWidths: Bool
    ) -> Bool {
        guard lhs.count == rhs.count else {
            return false
        }

        var matches = true

        lhs.enumerateKeysAndObjects { key, value, stop in
            guard
                let other = rhs.object(forKey: key),
                equalObjects(
                    value as AnyObject,
                    other as AnyObject,
                    distinguishingIntegerWidths: distinguishingIntegerWidths
                )
            else {
                matches = false
                stop.pointee = true
                return
            }
        }

        return matches
    }

    /// Returns an immutable deep copy of a property-list object that holds no mutable container or leaf, so no
    /// reader, including a representation's decoder, can change it.
    ///
    /// The copy holds the Foundation objects that a store returns, so a Swift value such as a `Double` is bridged to
    /// its `NSNumber`. Numbers, including decimals, and dates are immutable, so the copy shares them.
    ///
    /// `object` must be a valid property list, as ``exactCopy(_:)`` checks before calling this. A
    /// property list cannot contain itself, so the recursion ends; a container that does contain itself would recurse
    /// forever.
    private static func immutableCopy(of object: AnyObject) -> AnyObject {
        // Validation has established the Foundation types. Dispatch without trying to bridge each leaf to a collection.
        switch CFGetTypeID(object) {
        case CFArrayGetTypeID():
            let array = object as! NSArray
            let elements = (0 ..< array.count).map {
                immutableCopy(of: array.object(at: $0) as AnyObject)
            }

            return NSArray(array: elements)
        case CFDictionaryGetTypeID():
            let dictionary = object as! NSDictionary
            let copy = NSMutableDictionary(capacity: dictionary.count)

            dictionary.enumerateKeysAndObjects { key, value, _ in
                copy[key] = immutableCopy(of: value as AnyObject)
            }

            return copy.copy() as AnyObject
        case CFStringGetTypeID():
            return (object as! NSString).copy() as AnyObject
        case CFDataGetTypeID():
            return (object as! NSData).copy() as AnyObject
        default:
            return object
        }
    }

    /// Whether two objects of a type that ``equal(_:_:distinguishingIntegerWidths:)`` does not otherwise compare, such
    /// as the UIDs in a keyed archive's property list, are the same binary property-list value.
    ///
    /// A UID compares by identity and has no public accessor for its value, but a binary property list stores only
    /// that value, so two objects of the same Core Foundation type are equal when they serialize to the same bytes.
    /// Objects that are not property lists are never equal.
    private static func otherLeavesEqual(_ lhs: AnyObject, _ rhs: AnyObject) -> Bool {
        guard
            let lhsData = try? PropertyListSerialization.data(fromPropertyList: lhs, format: .binary, options: 0),
            let rhsData = try? PropertyListSerialization.data(fromPropertyList: rhs, format: .binary, options: 0)
        else {
            return false
        }

        return (lhsData as NSData).isEqual(rhsData)
    }

    private static func numbersEqual(_ lhs: NSNumber, _ rhs: NSNumber, distinguishingIntegerWidths: Bool) -> Bool {
        let lhsDecimal = lhs as? NSDecimalNumber
        let rhsDecimal = rhs as? NSDecimalNumber
        guard lhsDecimal == nil, rhsDecimal == nil else {
            // `NSDecimalNumber` compares with other numbers through a double, so only decimals compare exactly.
            guard let lhsDecimal, let rhsDecimal else {
                return false
            }

            return lhsDecimal.compare(rhsDecimal) == .orderedSame
        }

        let lhsIsReal = CFNumberIsFloatType(lhs as CFNumber)
        guard lhsIsReal == CFNumberIsFloatType(rhs as CFNumber) else {
            return false
        }

        // A binary property list keeps a real's width but stores an integer by its value. An unserialized integer
        // keeps its width too.
        if lhsIsReal || distinguishingIntegerWidths {
            guard CFNumberGetByteSize(lhs as CFNumber) == CFNumberGetByteSize(rhs as CFNumber) else {
                return false
            }
        }

        guard lhsIsReal else {
            return lhs.isEqual(to: rhs)
        }

        return realsEqual(lhs.doubleValue, rhs.doubleValue)
    }

    private static func realsEqual(_ lhs: Double, _ rhs: Double) -> Bool {
        if lhs.isNaN || rhs.isNaN {
            return lhs.isNaN && rhs.isNaN
        }

        // Bit patterns distinguish `0.0` from `-0.0`, which compare equal but are different stored values.
        return lhs.bitPattern == rhs.bitPattern
    }
}
