// SPDX-License-Identifier: GPL-2.0-only
import Foundation
import Testing
@testable import GravityCore

/// Encodes a high-tag-number identifier: class bits, constructed bit, 0x1f, base-128 number.
private func highTag(_ tagClass: DERNode.Tag.TagClass, constructed: Bool = true, _ number: UInt32) -> Data {
    var octets: [UInt8] = []; var n = number
    repeat { octets.insert(UInt8(n & 0x7f), at: 0); n >>= 7 } while n > 0
    for index in octets.indices.dropLast() { octets[index] |= 0x80 }
    return Data([tagClass.rawValue << 6 | (constructed ? 0x20 : 0) | 0x1f] + octets)
}
private func element(_ identifier: Data, _ body: Data) -> Data { identifier + der(0, body).dropFirst() }
/// A tag number spelled as a four-character code, most significant byte first.
private func fourCC(_ code: String) throws -> UInt32 { UInt32(try Data(code.utf8).uint(0, 4, big: true)) }
/// A record identifier as the calibration walkers compare it.
private func recordID(_ code: String) throws -> UInt64 { try Data(code.utf8).uint(0, 4) }

@Test func singleOctetTagsKeepTheirClassConstructionAndNumber() throws {
    let nodes = try DERNode.parse(seq([integer(7)]) + ascii("IM4P") + der(0xa1, Data()))
    #expect(nodes.map(\.tag) == [0x30, 0x16, 0xa1] as [DERNode.Tag])
    #expect(nodes[0].tag == DERNode.Tag(tagClass: .universal, constructed: true, number: 16))
    #expect(nodes[2].tag == DERNode.Tag(tagClass: .contextSpecific, constructed: true, number: 1))
    #expect(try nodes[0].children()[0].integer() == 7)
}

@Test func highTagNumbersDecodeApplesFourCharacterCodes() throws {
    // The same five-octet identifier as the J700 BWC2 fixture: private, constructed, 'SPAY'.
    let node = try #require(try DERNode.parse(element(Data([0xff, 0x85, 0x9a, 0xc1, 0x82, 0x59]), seq([integer(1)]))).first)
    #expect(node.tag == DERNode.Tag(tagClass: .privateUse, constructed: true, number: try fourCC("SPAY")))
    #expect(node.tag != 0x30)
    #expect(try node.children()[0].tag == 0x30)

    for number: UInt32 in [31, 127, 128, 16_383, 16_384, try fourCC("BNCH"), UInt32.max] {
        let parsed = try DERNode.parse(element(highTag(.contextSpecific, constructed: false, number), Data([1])))
        #expect(parsed.map(\.tag) == [DERNode.Tag(tagClass: .contextSpecific, constructed: false, number: number)])
        #expect(parsed.first?.data == Data([1]))
    }
}

@Test func malformedTagsAndLengthsAreRejected() {
    let rejected: [(String, Data)] = [
        ("truncated identifier", Data([0xff])),
        ("truncated continuation", Data([0xff, 0x81])),
        ("leading zero octet", Data([0xff, 0x80, 0x1f, 0x00])),
        ("long form below 31", Data([0xbf, 0x1e, 0x00])),
        ("more than five octets", Data([0xff, 0x81, 0x80, 0x80, 0x80, 0x80, 0x00, 0x00])),
        ("number above 32 bits", Data([0xff, 0x90, 0x80, 0x80, 0x80, 0x00, 0x00])),
        ("missing length", Data([0x30])),
        ("indefinite length", Data([0x30, 0x80, 0x00, 0x00])),
        ("noncanonical long length", Data([0x04, 0x81, 0x05]) + Data(count: 5)),
        ("value past the end", Data([0x04, 0x05, 0x00])),
    ]
    for (name, data) in rejected {
        #expect(throws: (any Error).self, "\(name)") { try DERNode.parse(data) }
    }
    #expect(throws: (any Error).self) { try DERNode.parse(der(4, Data([0x30, 0x00])))[0].children() }
}

/// Regression for "Invalid DER tag" on the M4 Mac mini: its BWCl factory record
/// nests calibration entries inside private high-tag-number containers.
@Test func macMiniCalibrationIsFoundInsideHighTagNumberContainers() throws {
    let blob = Data("BLOB".utf8) + Data(count: 12)
    let record = seq([integer(try recordID("BTBF")), ascii("synthetic"), der(4, blob)])
    let container = element(highTag(.privateUse, try fourCC("BTCL")), der(0x31, record))
    let other = element(highTag(.privateUse, constructed: false, try fourCC("SRNM")), Data("C02SYNTH".utf8))
    let payload = seq([integer(try recordID("BWCl")), other, container])
    let factory = seq([ascii("IMG4"), seq([ascii("IM4P"), ascii("BWCl"), ascii("synthetic"), der(4, payload)])])
    #expect(try RadioCalibration.extract(factory, record: "BTBF") == blob)
}

// MARK: - Apple-shaped factory records
// Calibration records live in a private `SPAY` set next to `META` and `MANI`
// blocks, all high-tag-number elements.

private func wrapper(_ code: String, constructed: Bool = true, _ body: Data) throws -> Data {
    element(highTag(.privateUse, constructed: constructed, try fourCC(code)), body)
}

/// A BWCl payload as the j773g reads it. `spayFirst` moves SPAY after META/MANI,
/// and `depth` buries the records under that many extra private containers.
private func appleShapedBWCl(_ blobs: [Data], record: String, spayFirst: Bool = true, depth: Int = 0) throws -> Data {
    var records = der(0x31, try blobs.map { seq([integer(try recordID(record)), ascii("."), der(4, $0)]) }.reduce(Data(), +))
    for level in 0..<depth { records = try wrapper(String(format: "NS%02d", level), records) }
    let spay = try wrapper("SPAY", records)
    let meta = try wrapper("META", der(0x31, Data()))
    let mani = try wrapper("MANI", seq([der(4, Data([0])), der(4, Data([0])), der(4, Data([0]))]))
    let blocks = spayFirst ? spay + meta + mani : meta + mani + spay
    let payload = integer(try recordID("BWCl")) + integer(0x03000300) + blocks
    return seq([ascii("IMG4"), seq([ascii("IM4P"), ascii("BWCl"), ascii("1.0"), der(4, der(0x30, payload))])])
}

@Test func appleShapedCalibrationRecordsAreExtractedForBothRadios() throws {
    let blob = Data("BLOB-synthetic-calibration".utf8)
    for record in ["BTBF", "WCAL"] {
        #expect(try RadioCalibration.extract(appleShapedBWCl([blob], record: record), record: record) == blob)
        #expect(try RadioCalibration.extract(appleShapedBWCl([blob], record: record, spayFirst: false), record: record) == blob)
        // Exactly one record, and it must be a valid blob.
        #expect(throws: (any Error).self) { try RadioCalibration.extract(appleShapedBWCl([blob, blob], record: record), record: record) }
        #expect(throws: (any Error).self) { try RadioCalibration.extract(appleShapedBWCl([Data("bad!".utf8)], record: record), record: record) }
    }
    // A record for the other radio is not a match.
    #expect(throws: (any Error).self) { try RadioCalibration.extract(appleShapedBWCl([blob], record: "WCAL"), record: "BTBF") }
}

@Test func privateWrappersKeepDistinctTagNumbers() throws {
    let factory = try appleShapedBWCl([Data("BLOB".utf8)], record: "BTBF")
    let payload = try DERNode.sequence(try DERNode.sequence(factory)[1].children()[3].data)
    let wrappers = payload.dropFirst(2).map(\.tag)
    #expect(wrappers.map(\.number) == [try fourCC("SPAY"), try fourCC("META"), try fourCC("MANI")])
    #expect(wrappers.allSatisfy { $0.tagClass == .privateUse && $0.constructed })
    #expect(Set(wrappers).count == 3)
    #expect(!wrappers.contains(0x30) && !wrappers.contains(0x31))
    #expect(try payload[2].children().first?.tag == 0x31)
}

@Test func calibrationSearchHonorsTheNestingLimitThroughPrivateWrappers() throws {
    let blob = Data("BLOB".utf8) + Data(count: 4)
    #expect(try RadioCalibration.extract(appleShapedBWCl([blob], record: "BTBF", depth: 4), record: "BTBF") == blob)
    let tooDeep = try appleShapedBWCl([blob], record: "BTBF", depth: 12)
    #expect { try RadioCalibration.extract(tooDeep, record: "BTBF") } throws: { ($0 as? InstallerError)?.message.contains("nesting exceeds limit") == true }
}

/// j700 now shares the parser; its BWC2 walker must also see past sibling private blocks.
@Test func j700FindsCalibrationNextToPrivateMetadataBlocks() throws {
    let table = factoryOCATable()
    let oca2 = seq([integer(try Data("OCA2".utf8).uint(0, 4)), ascii("."), der(4, table)])
    let wcal = seq([integer(try Data("WCAL".utf8).uint(0, 4)), ascii("."), der(4, Data("BLOB".utf8) + Data(count: 12))])
    let blocks = try wrapper("META", der(0x31, Data())) + (try wrapper("SPAY", der(0x31, oca2 + wcal)))
        + (try wrapper("SRNM", constructed: false, Data("C02SYNTH".utf8)))
    let payload = integer(try Data("BWC2".utf8).uint(0, 4)) + integer(0x03000300) + blocks
    let factory = seq([ascii("IMG4"), seq([ascii("IM4P"), ascii("BWC2"), ascii("1.0"), der(4, der(0x30, payload))])])
    let records = try J700FactoryCalibration.records(factory)
    #expect(records["OCA2"] == table)
    #expect(records["WCAL"] == Data("BLOB".utf8) + Data(count: 12))
}
