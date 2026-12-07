// SPDX-License-Identifier: GPL-2.0-only
import Foundation

/// One definite-length DER element.
struct DERNode {
    let tag: Tag
    let data: Data

    init(tag: Tag, data: Data) { self.tag = tag; self.data = data }

    var text: String { String(decoding: data, as: UTF8.self) }
    func integer() throws -> UInt64 {
        try require(tag == 2 && !data.isEmpty && data.count <= 8 && data[data.startIndex] & 0x80 == 0, "Invalid DER integer")
        var result: UInt64 = 0; for byte in data { result = result << 8 | UInt64(byte) }; return result
    }
    func children() throws -> [DERNode] {
        try require(tag.constructed, "DER \(tag) has no children")
        return try DERNode.parse(data)
    }

    /// Parses a run of definite-length elements.
    static func parse(_ data: Data) throws -> [DERNode] {
        var result: [DERNode] = []; var position = 0
        while position < data.count {
            let tag = try Tag.read(data, at: &position)
            try require(position < data.count, "Truncated DER length")
            var length = Int(data[data.startIndex + position]); position += 1
            if length & 0x80 != 0 {
                let bytes = length & 0x7f
                try require((1...4).contains(bytes), "Invalid DER length")
                length = Int(try data.uint(position, bytes, big: true)); position += bytes
                try require(length >= 128, "Noncanonical DER length")
            }
            let value = try data.part(position, length); position += length
            result.append(DERNode(tag: tag, data: value))
        }
        return result
    }

    static func sequence(_ data: Data) throws -> [DERNode] {
        let nodes = try parse(data); try require(nodes.count == 1 && nodes[0].tag == 0x30, "Expected one DER sequence")
        return try nodes[0].children()
    }
}

extension DERNode {
    /// A DER identifier: class, primitive/constructed, and tag number (X.690 8.1.2).
    ///
    /// Apple's IMG4 containers and factory calibration records use private tags whose
    /// numbers are four-character codes, encoded in the high-tag-number form: an
    /// identifier octet with all five tag bits set, followed by base-128 octets.
    /// Keeping the full number means such a tag can never be mistaken for a
    /// universal one like SEQUENCE (0x30).
    struct Tag: Hashable, Sendable, CustomStringConvertible, ExpressibleByIntegerLiteral {
        enum TagClass: UInt8, Sendable { case universal = 0, application = 1, contextSpecific = 2, privateUse = 3 }

        let tagClass: TagClass
        let constructed: Bool
        let number: UInt32

        /// The longest high-tag-number encoding accepted: five base-128 octets
        /// hold any 32-bit number, which covers every four-character code.
        static let maximumNumberOctets = 5

        init(tagClass: TagClass, constructed: Bool, number: UInt32) {
            self.tagClass = tagClass; self.constructed = constructed; self.number = number
        }

        /// A single-octet identifier such as `0x30` (SEQUENCE) or `4` (OCTET STRING),
        /// so call sites can keep comparing `node.tag == 0x30`.
        init(integerLiteral identifier: UInt8) {
            precondition(identifier & 0x1f != 0x1f, "Use init(tagClass:constructed:number:) for high-tag-number identifiers")
            self.init(tagClass: TagClass(rawValue: identifier >> 6)!, constructed: identifier & 0x20 != 0, number: UInt32(identifier & 0x1f))
        }

        /// Reads one identifier at `position` and advances past it.
        static func read(_ data: Data, at position: inout Int) throws -> Tag {
            try require(position < data.count, "Truncated DER tag")
            let first = data[data.startIndex + position]; position += 1
            let tagClass = TagClass(rawValue: first >> 6)!, constructed = first & 0x20 != 0
            guard first & 0x1f == 0x1f else { return Tag(tagClass: tagClass, constructed: constructed, number: UInt32(first & 0x1f)) }

            var number: UInt64 = 0
            for index in 0..<maximumNumberOctets {
                try require(position < data.count, "Truncated DER tag")
                let octet = data[data.startIndex + position]; position += 1
                // A leading 0x80 octet pads the number with zero bits, which DER forbids.
                try require(index > 0 || octet & 0x7f != 0, "Noncanonical DER tag")
                number = number << 7 | UInt64(octet & 0x7f)
                if octet & 0x80 == 0 {
                    // Numbers below 31 must use the single-octet form.
                    try require(number >= 31, "Noncanonical DER tag")
                    try require(number <= UInt64(UInt32.max), "DER tag number is too large")
                    return Tag(tagClass: tagClass, constructed: constructed, number: UInt32(number))
                }
            }
            throw InstallerError("DER tag number is too large")
        }

        var description: String { "\(tagClass) \(constructed ? "constructed" : "primitive") \(number)" }
    }
}
