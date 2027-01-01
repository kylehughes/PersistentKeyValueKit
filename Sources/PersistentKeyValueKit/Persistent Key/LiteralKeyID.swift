//
//  LiteralKeyID.swift
//  PersistentKeyValueKit
//
//  Created by Kyle Hughes on 11/18/26.
//

import Foundation

/// The literal identity of a key identifier: the UTF-16 code units by which Foundation stores compare keys.
///
/// Swift `String` equality treats canonically equivalent spellings, such as composed and decomposed "café", as equal,
/// while Foundation stores keep them as different keys. An identifier bridged from an `NSString` can also contain
/// unpaired surrogates, such as one truncated in the middle of an emoji by `NSString.substring(to:)`. Its `utf16` view
/// reports U+FFFD for each of them, so distinct Foundation keys would read the same code units; these functions read
/// or compare that identifier's code units through the `NSString` instead.
///
/// Reading an identifier bridged from an `NSString` can call a subclass's character accessor, which can access a
/// store. While holding a lock, compare only identifiers known to have contiguous UTF-8 storage or code units
/// collected with ``codeUnits(of:)`` before locking.
@usableFromInline
internal enum LiteralKeyID {
    // MARK: Internal Static Interface

    /// Returns the UTF-16 code units of `keyID`, which name the same Foundation store key exactly when they are equal.
    @usableFromInline
    internal static func codeUnits(of keyID: String) -> [UInt16] {
        // Contiguous UTF-8 is valid Unicode, so its UTF-16 view is exact. Any other identifier is bridged from an
        // `NSString`, which can hold unpaired surrogates.
        guard !keyID.isContiguousUTF8 else {
            return Array(keyID.utf16)
        }

        let string = keyID as NSString
        var codeUnits = [UInt16](repeating: 0, count: string.length)
        string.getCharacters(&codeUnits, range: NSRange(location: 0, length: codeUnits.count))

        return codeUnits
    }

    /// Hashes a literal identifier in one buffer, using UTF-8 for every valid Unicode spelling.
    @usableFromInline
    internal static func hash(_ keyID: String, into hasher: inout Hasher) {
        if keyID.utf8.withContiguousStorageIfAvailable({ bytes in
            hasher.combine(bytes: UnsafeRawBufferPointer(bytes))
        }) != nil {
            return
        }

        // Each UTF-16 code unit needs at most three UTF-8 bytes. Convert without replacing unpaired surrogates.
        let string = keyID as NSString
        let length = string.length
        withUnsafeTemporaryAllocation(of: UInt8.self, capacity: 3 * length) { bytes in
            var written = 0
            let converted = CFStringGetBytes(
                string,
                CFRange(location: 0, length: length),
                CFStringBuiltInEncodings.UTF8.rawValue,
                0,
                false,
                bytes.baseAddress,
                bytes.count,
                &written
            )

            if converted == length {
                hasher.combine(bytes: UnsafeRawBufferPointer(start: bytes.baseAddress, count: written))
            } else {
                // Separate ill-formed identifiers from valid UTF-8, including a literal U+FFFD.
                hasher.combine(UInt8.max)
                codeUnits(of: keyID).withUnsafeBytes { hasher.combine(bytes: $0) }
            }
        }
    }

    /// Returns whether two key identifiers name the same Foundation store key.
    @usableFromInline
    internal static func match(_ lhs: String, _ rhs: String) -> Bool {
        // Contiguous UTF-8 is valid Unicode, so byte equality also gives literal UTF-16 equality.
        if let equal = lhs.utf8.withContiguousStorageIfAvailable({ left in
            rhs.utf8.withContiguousStorageIfAvailable { right in
                guard left.count == right.count else {
                    return false
                }

                return left.isEmpty || memcmp(left.baseAddress!, right.baseAddress!, left.count) == 0
            } ?? match(native: lhs, foundation: rhs)
        }) {
            return equal
        }

        if rhs.isContiguousUTF8 {
            return match(native: rhs, foundation: lhs)
        }

        // Without `.compareNonliteral`, Core Foundation compares UTF-16 code units, including unpaired surrogates.
        return CFStringCompare(lhs as CFString, rhs as CFString, []) == .compareEqualTo
    }

    // MARK: Private Static Interface

    /// The number of code units read from a Foundation string at a time when it has no contiguous UTF-16 buffer.
    private static let chunkLength = 64

    /// Returns whether the contiguous UTF-8 string `native` and the string `foundation` bridged from an `NSString` have
    /// the same UTF-16 code units.
    ///
    /// Core Foundation compares a Swift-native string through its bridged object, which is slow for long identifiers
    /// that share a prefix, so this compares the native string's UTF-16 view with the Foundation string's code units
    /// directly, without copying them.
    private static func match(native: String, foundation: String) -> Bool {
        let string = foundation as NSString
        let length = string.length

        // Core Foundation exposes its character buffer only when the string stores UTF-16.
        if let characters = CFStringGetCharactersPtr(string) {
            return withExtendedLifetime(string) {
                native.utf16.elementsEqual(UnsafeBufferPointer(start: characters, count: length))
            }
        }

        // Any other string, such as an 8-bit Core Foundation string or an `NSString` subclass, copies its code units.
        return withUnsafeTemporaryAllocation(of: UInt16.self, capacity: chunkLength) { chunk in
            var nativeCodeUnits = native.utf16.makeIterator()
            var location = 0

            while location < length {
                let count = min(chunk.count, length - location)

                string.getCharacters(chunk.baseAddress!, range: NSRange(location: location, length: count))

                for index in 0 ..< count {
                    guard nativeCodeUnits.next() == chunk[index] else {
                        return false
                    }
                }

                location += count
            }

            return nativeCodeUnits.next() == nil
        }
    }
}
