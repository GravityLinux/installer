// SPDX-License-Identifier: GPL-2.0-only
import Foundation

/// Pure-Swift Apple Centauri N1 prepared-FTAB container builder and input
/// extractors. Only directory headers, DER data containers, and platform
/// metadata are interpreted; signed manifests and executable payloads remain
/// opaque.
enum CentauriFTAB {
    static let headerBytes = 48
    static let entryBytes = 16
    static let maxEntries = 4096
    static let maxImageBytes = 32 * 1024 * 1024
    static let magic = Data("rkosftab".utf8)
    static let bootLayoutTag = Data("2ftb".utf8)
    static let bootLayoutKind: UInt32 = 0x42
    static let imageAlignment = 4096
    static let radioRegionAlignment = 0x4000
    static let deviceInputTags = ["nvrm", "_cal", "_apb", "_bpb"].map { Data($0.utf8) }
    static let requiredDeviceInputTags = Array(deviceInputTags.prefix(3))
    static let radioRegionTags = ["msww", "mswb"].map { Data($0.utf8) }

    struct Entry: Equatable, Sendable {
        let tag: Data
        let offset: Int
        let size: Int
        let flags: UInt32
    }

    struct Directory: Sendable {
        let headerWords: [UInt32]
        let reserved: UInt32
        let entries: [Entry]
        let tableEnd: Int
        let data: Data

        static func parse(_ data: Data, layout: Bool = false) throws -> Directory {
            try require(data.count >= headerBytes && data.count <= maxImageBytes, "Invalid Centauri FTAB size")
            try require(try data.part(32, 8) == magic, "Invalid Centauri FTAB magic")
            var words: [UInt32] = []
            words.reserveCapacity(8)
            for index in 0..<8 {
                words.append(UInt32(try data.uint(index * 4, 4)))
            }
            try require(words[1] == 1, "Unsupported Centauri FTAB format version")
            try require(words[2] == (layout ? bootLayoutKind : 0), "Unexpected Centauri FTAB kind")
            let count = Int(try data.uint(40, 4))
            let reserved = UInt32(try data.uint(44, 4))
            try require((1...maxEntries).contains(count), "Invalid Centauri FTAB entry count")
            let tableEnd = headerBytes + count * entryBytes
            try require(tableEnd <= data.count, "Centauri FTAB directory exceeds image bounds")
            var entries: [Entry] = []
            entries.reserveCapacity(count)
            var seenTags = Set<Data>()
            for index in 0..<count {
                let base = headerBytes + index * entryBytes
                let tag = try data.part(base, 4)
                let offset = Int(try data.uint(base + 4, 4))
                let size = Int(try data.uint(base + 8, 4))
                let flags = UInt32(try data.uint(base + 12, 4))
                try require(seenTags.insert(tag).inserted, "Duplicate Centauri FTAB directory tag")
                if size != 0 {
                    try require(offset >= tableEnd, "Centauri FTAB entry overlaps directory")
                }
                let (end, overflow) = offset.addingReportingOverflow(size)
                try require(!overflow && end <= maxImageBytes, "Centauri FTAB entry exceeds transfer limit")
                if !layout {
                    try require(end <= data.count, "Centauri FTAB entry exceeds image size")
                }
                entries.append(Entry(tag: tag, offset: offset, size: size, flags: flags))
            }
            return Directory(headerWords: words, reserved: reserved, entries: entries, tableEnd: tableEnd, data: data)
        }

        func entry(for tag: Data) throws -> Entry {
            guard let found = entries.first(where: { $0.tag == tag }) else {
                throw InstallerError("Missing required Centauri FTAB tag \(String(decoding: tag, as: UTF8.self))")
            }
            return found
        }

        func opaquePayload(for tag: Data) throws -> Data {
            let found = try entry(for: tag)
            return try data.part(found.offset, found.size)
        }
    }

    /// Validate a prepared FTAB against the Linux centauri_firmware.rs invariants.
    static func validatePrepared(_ data: Data) throws {
        let directory = try Directory.parse(data, layout: false)
        try require(data.count & (imageAlignment - 1) == 0, "Prepared Centauri FTAB is not 4 KiB aligned")
        let manifestStart = Int(directory.headerWords[4])
        let manifestBytes = Int(directory.headerWords[5])
        let (manifestEnd, overflow) = manifestStart.addingReportingOverflow(manifestBytes)
        try require(!overflow && manifestStart == directory.tableEnd && manifestBytes > 0 && manifestEnd <= data.count,
                    "Invalid Centauri FTAB manifest bounds")
        for entry in directory.entries where entry.size != 0 {
            try require(entry.offset >= manifestEnd, "Centauri FTAB entry overlaps signed manifest")
        }
        for tag in requiredDeviceInputTags {
            try require(try directory.entry(for: tag).size > 0, "Empty Centauri FTAB device input")
        }
        let layoutData = try directory.opaquePayload(for: bootLayoutTag)
        let allocation = try Directory.parse(layoutData, layout: true)
        var allocationBytes = layoutData.count
        for entry in allocation.entries {
            allocationBytes = max(allocationBytes, entry.offset + entry.size)
        }
        try require(allocationBytes <= maxImageBytes, "Centauri runtime allocation exceeds limit")
        for tag in radioRegionTags {
            let region = try allocation.entry(for: tag)
            try require(region.size > 0 && (region.size & (radioRegionAlignment - 1)) == 0 &&
                        region.offset >= layoutData.count && region.offset + region.size <= allocationBytes,
                        "Invalid Centauri radio region layout")
        }
    }

    /// Package an unmodified vendor FTAB with its signed manifest and device inputs.
    static func prepareImage(vendor: Data, manifest: Data, nvram: Data, calibration: Data,
                             apPolicy: Data, bootParameters: Data? = nil) throws -> Data {
        let directory = try Directory.parse(vendor, layout: false)
        try require(directory.headerWords[2] == 0 && directory.headerWords[4] == 0 && directory.headerWords[5] == 0,
                    "Expected an unprepared Centauri vendor FTAB")
        try require(!manifest.isEmpty, "Centauri signed manifest is empty")
        var selected: [(tag: Data, data: Data)] = [
            (deviceInputTags[0], nvram),
            (deviceInputTags[1], calibration),
            (deviceInputTags[2], apPolicy)
        ]
        if let bootParameters {
            try require(!bootParameters.isEmpty, "Centauri boot parameters payload is empty")
            selected.append((deviceInputTags[3], bootParameters))
        }
        for item in selected {
            try require(!item.data.isEmpty, "Centauri device input is empty")
        }
        let totalCount = directory.entries.count + selected.count
        try require(totalCount <= maxEntries, "Prepared Centauri FTAB exceeds entry limit")
        let vendorTags = Set(directory.entries.map(\.tag))
        try require(deviceInputTags.allSatisfy { !vendorTags.contains($0) },
                    "Vendor Centauri FTAB already contains device inputs")

        let newTableEnd = directory.tableEnd + selected.count * entryBytes
        let delta = (newTableEnd - directory.tableEnd) + manifest.count
        let inputsSize = selected.reduce(0) { $0 + $1.data.count }
        let unpaddedSize = vendor.count + delta + inputsSize
        let alignedSize = (unpaddedSize + imageAlignment - 1) & ~(imageAlignment - 1)
        try require(alignedSize <= maxImageBytes, "Prepared Centauri FTAB exceeds 32 MiB transfer limit")

        var words = directory.headerWords
        words[4] = UInt32(newTableEnd)
        words[5] = UInt32(manifest.count)

        var output = Data()
        output.reserveCapacity(alignedSize)
        for word in words { output.appendLE(UInt64(word)) }
        output.append(magic)
        output.appendLE(UInt64(totalCount))
        output.appendLE(UInt64(directory.reserved))

        for entry in directory.entries {
            output.append(entry.tag)
            output.appendLE(UInt64(entry.offset + delta))
            output.appendLE(UInt64(entry.size))
            output.appendLE(UInt64(entry.flags))
        }
        var cursor = vendor.count + delta
        for item in selected {
            output.append(item.tag)
            output.appendLE(UInt64(cursor))
            output.appendLE(UInt64(item.data.count))
            output.appendLE(0)
            cursor += item.data.count
        }
        output.append(manifest)
        output.append(try vendor.part(directory.tableEnd, vendor.count - directory.tableEnd))
        for item in selected { output.append(item.data) }
        output.pad(to: imageAlignment)
        try require(output.count == alignedSize, "Prepared Centauri FTAB size mismatch")
        try validatePrepared(output)
        return output
    }
}

/// Encodes the Centauri antenna-SKU NVRAM store (`nvrm`) from IODeviceTree metadata.
enum CentauriNVRAM {
    static let magic: UInt32 = 0x4e767653
    static let headerWord16: UInt32 = 1
    static let headerWord20: UInt32 = 1
    static let entryWord4: UInt32 = 0
    static let entryWord12: UInt32 = 2 << 16
    static let antennaSKUTag = Data("wsku".utf8)
    static let maxAntennaSKUBytes = 8

    static func validateSKU(_ sku: String) throws -> [UInt8] {
        let bytes = Array(sku.utf8)
        try require((1...maxAntennaSKUBytes).contains(bytes.count), "Centauri antenna SKU must be 1 to 8 ASCII bytes")
        try require(bytes.allSatisfy { $0 >= 1 && $0 <= 127 }, "Centauri antenna SKU must be printable ASCII without NUL")
        return bytes
    }

    static func makeAntennaNVRAM(sku: String) throws -> Data {
        let bytes = try validateSKU(sku)
        var entry = Data()
        entry.append(antennaSKUTag)
        entry.appendLE(UInt64(entryWord4))
        entry.appendLE(UInt64(bytes.count))
        entry.appendLE(UInt64(entryWord12))
        entry.append(contentsOf: bytes)
        let size = UInt64(24 + entry.count)
        var result = Data()
        result.appendLE(UInt64(magic))
        result.appendLE(UInt64(entry.crc32))
        result.appendLE(size)
        result.appendLE(size)
        result.appendLE(UInt64(headerWord16))
        result.appendLE(UInt64(headerWord20))
        result.append(entry)
        return result
    }

    /// Read the antenna SKU string from IODeviceTree's `/arm-io/centauri`
    /// `wifi-antenna-sku-info` property (8-byte field starting at byte offset 8).
    static func antennaSKU(in deviceTree: Any) throws -> String {
        let node = try CentauriDeviceTree.centauriNode(in: deviceTree)
        guard let raw = node["wifi-antenna-sku-info"] as? Data, raw.count >= 16 else {
            throw InstallerError("Missing or truncated Centauri wifi-antenna-sku-info in device tree")
        }
        var slice = try raw.part(8, 8)
        while slice.last == 0 { slice.removeLast() }
        let sku = String(decoding: slice, as: UTF8.self)
        _ = try validateSKU(sku)
        return sku
    }
}

/// Extracts unchanged calibration blocks (`W2CS`, `WFCS`, `BTCS`) from this
/// Mac's `BWC3-*` factory calibration container into the Centauri `_cal` layout.
enum CentauriCalibration {
    static let maxFactoryBytes = 32 * 1024 * 1024
    static let alignment = 64
    static let componentOrder = ["W2CS", "WFCS", "BTCS"]
    static let spayTag = DERNode.Tag(tagClass: .privateUse, constructed: true, number: 0x53504159)

    static func factoryComponents(from data: Data) throws -> [String: Data] {
        try require((100...maxFactoryBytes).contains(data.count), "Invalid BWC3 factory calibration size")
        let outer = try DERNode.sequence(data)
        try require(outer.count >= 2 && outer[0].tag == 0x16 && outer[0].text == "IMG4" && outer[1].tag == 0x30,
                    "Expected IMG4 container for BWC3 factory calibration")
        let payload = try outer[1].children()
        try require(payload.count == 4 && payload[0].tag == 0x16 && payload[0].text == "IM4P" &&
                    payload[1].tag == 0x16 && payload[1].text == "BWC3" &&
                    payload[2].tag == 0x16 && payload[3].tag == 4,
                    "Expected uncompressed BWC3 IM4P payload")
        let body = try DERNode.sequence(payload[3].data)
        try require(body.count >= 3 && body[0].tag == 2 && body[1].tag == 2,
                    "Missing BWC3 integer header fields")
        let sections = body.dropFirst(2).filter { $0.tag == spayTag }
        try require(sections.count == 1, "Missing or duplicate BWC3 SPAY section")
        let contents = try sections[0].children()
        try require(contents.count == 1 && contents[0].tag == 0x31, "Expected BWC3 SPAY DER SET")
        var components: [String: Data] = [:]
        for item in try contents[0].children() {
            try require(item.tag == 0x30, "Expected BWC3 calibration component sequence")
            let fields = try item.children()
            try require(fields.count == 3 && fields[0].tag == 2 && fields[0].data.count == 4 &&
                        (fields[0].data[fields[0].data.startIndex] & 0x80) == 0 &&
                        fields[1].tag == 0x16 && fields[1].text == "." &&
                        fields[2].tag == 4 && !fields[2].data.isEmpty,
                        "Unsupported BWC3 calibration component fields")
            var nameData = Data()
            nameData.appendLE(try fields[0].integer(), bytes: 4)
            let name = String(decoding: nameData, as: UTF8.self)
            try require(components[name] == nil, "Duplicate BWC3 calibration component \(name)")
            components[name] = fields[2].data
        }
        try require(Set(components.keys) == Set(componentOrder), "Unsupported BWC3 calibration component set")
        return components
    }

    static func extractCalibration(from data: Data) throws -> Data {
        let components = try factoryComponents(from: data)
        let headerBytes = alignment * (1 + componentOrder.count)
        let totalSize = headerBytes + componentOrder.reduce(0) { $0 + components[$1]!.count }
        try require(totalSize <= maxFactoryBytes, "Centauri calibration exceeds supported bounds")
        var output = Data(count: totalSize)
        output.replaceSubrange(0..<4, with: { var d = Data(); d.appendLE(UInt64(componentOrder.count)); return d }())
        var cursor = headerBytes
        for (index, name) in componentOrder.enumerated() {
            let value = components[name]!
            let descriptor = alignment * (index + 1)
            var meta = Data()
            meta.appendLE(UInt64(cursor))
            meta.appendLE(UInt64(value.count))
            output.replaceSubrange((descriptor + 8)..<(descriptor + 16), with: meta)
            output.replaceSubrange(cursor..<(cursor + value.count), with: value)
            cursor += value.count
        }
        return output
    }

    static func findFactoryRecord(in directory: URL) throws -> (url: URL, data: Data) {
        let entries = try fm.contentsOfDirectory(at: directory, includingPropertiesForKeys: nil)
            .filter { $0.lastPathComponent.hasPrefix("BWC3-") }
            .sorted { $0.path < $1.path }
        try require(entries.count == 1, "Expected one Centauri BWC3 factory calibration record")
        let url = entries[0]
        let attrs = try fm.attributesOfItem(atPath: url.path)
        try require(int(attrs[.size]) <= maxFactoryBytes, "Centauri BWC3 factory record exceeds size limit")
        let data = try Data(contentsOf: url)
        _ = try extractCalibration(from: data)
        return (url, data)
    }
}

/// Builds the 512-byte Centauri AP-policy TLV record (`_apb`) from platform metadata.
enum CentauriAPPolicy {
    static let policyBytes = 512
    static let policyTLV: UInt8 = 1
    static let profileTLV: UInt8 = 2
    static let bootVaryingTLV: UInt8 = 4
    static let endTLV: UInt8 = 255
    static let profileValue: UInt8 = 1
    /// Neutral placeholder for TLV record 4, whose semantics remain unassigned.
    /// Hardware qualification must supply or ratify the final value before
    /// promoting Centauri boards out of developer mode.
    static let neutralRecord4 = Data([0, 0, 0, 0])

    struct Properties: Codable, Equatable, Sendable {
        let powerBackoff2G: [UInt8]
        let powerBackoff2GTemp: UInt8
        let powerBackoff5G: [UInt8]
        let powerBackoff5GTemp: UInt8
        let dutyCycle: [UInt8]
        let dutyCycleTemp: UInt8
        let voltLow: UInt32
        let voltHigh: UInt32
    }

    private static func tlv(_ kind: UInt8, _ payload: Data) throws -> Data {
        try require(payload.count <= 253, "Centauri AP policy TLV payload too large")
        return Data([kind, UInt8(payload.count + 2)]) + payload
    }

    static func makeAPPolicy(_ properties: Properties, record4: Data) throws -> Data {
        try require(record4.count == 4, "Centauri AP policy record4 must be 4 bytes")
        try require(properties.powerBackoff2G.count == 6 &&
                    properties.powerBackoff5G.count == 6 &&
                    properties.dutyCycle.count == 6,
                    "Centauri AP policy tables must each have 6 entries")
        var body = Data()
        body.append(contentsOf: properties.powerBackoff2G)
        body.append(properties.powerBackoff2GTemp)
        body.append(contentsOf: properties.powerBackoff5G)
        body.append(properties.powerBackoff5GTemp)
        body.append(contentsOf: properties.dutyCycle)
        body.append(properties.dutyCycleTemp)
        body.appendLE(UInt64(properties.voltLow))
        body.appendLE(UInt64(properties.voltHigh))
        var encoded = Data()
        encoded.append(try tlv(policyTLV, body))
        encoded.append(try tlv(profileTLV, Data([profileValue])))
        encoded.append(try tlv(bootVaryingTLV, record4))
        encoded.append(try tlv(endTLV, Data()))
        try require(encoded.count <= policyBytes, "Centauri AP policy exceeds 512 bytes")
        encoded.append(Data(count: policyBytes - encoded.count))
        return encoded
    }

    private static func readUInt32Cells(_ value: Any?, name: String, count: Int) throws -> [UInt32] {
        if let data = value as? Data {
            try require(data.count == count * 4, "Invalid Centauri property \(name) length")
            return try (0..<count).map { UInt32(try data.uint($0 * 4, 4)) }
        }
        if let numbers = value as? [NSNumber] {
            try require(numbers.count == count, "Invalid Centauri property \(name) count")
            return try numbers.map {
                let raw = $0.int64Value
                try require(raw >= 0 && raw <= Int64(UInt32.max), "Out-of-range Centauri property \(name)")
                return UInt32(raw)
            }
        }
        if count == 1, let number = value as? NSNumber {
            let raw = number.int64Value
            try require(raw >= 0 && raw <= Int64(UInt32.max), "Out-of-range Centauri property \(name)")
            return [UInt32(raw)]
        }
        throw InstallerError("Missing or unsupported Centauri property \(name)")
    }

    private static func readByteTable(_ node: [String: Any], name: String) throws -> [UInt8] {
        try readUInt32Cells(node[name], name: name, count: 6).map {
            try require($0 <= 255, "Centauri policy table \(name) value exceeds 255")
            return UInt8($0)
        }
    }

    private static func readByteScalar(_ node: [String: Any], name: String) throws -> UInt8 {
        let value = try readUInt32Cells(node[name], name: name, count: 1)[0]
        try require(value <= 255, "Centauri policy threshold \(name) exceeds 255")
        return UInt8(value)
    }

    static func extractProperties(in deviceTree: Any) throws -> Properties {
        let node = try CentauriDeviceTree.centauriNode(in: deviceTree)
        return Properties(
            powerBackoff2G: try readByteTable(node, name: "wifi_power_bo_2g_table"),
            powerBackoff2GTemp: try readByteScalar(node, name: "wifi_power_bo_2g_temp_threshold"),
            powerBackoff5G: try readByteTable(node, name: "wifi_power_bo_5g_table"),
            powerBackoff5GTemp: try readByteScalar(node, name: "wifi_power_bo_5g_temp_threshold"),
            dutyCycle: try readByteTable(node, name: "wifi_duty_cycle_table"),
            dutyCycleTemp: try readByteScalar(node, name: "wifi_duty_cycle_temp_threshold"),
            voltLow: try readUInt32Cells(node["wifi_volt_lo_threshold"], name: "wifi_volt_lo_threshold", count: 1)[0],
            voltHigh: try readUInt32Cells(node["wifi_volt_hi_threshold"], name: "wifi_volt_hi_threshold", count: 1)[0]
        )
    }
}

enum CentauriDeviceTree {
    static func centauriNode(in deviceTree: Any) throws -> [String: Any] {
        var matches: [[String: Any]] = []
        func visit(_ object: Any) {
            if let node = object as? [String: Any] {
                if string(node["IORegistryEntryName"]) == "centauri" && node["wifi-antenna-sku-info"] != nil {
                    matches.append(node)
                }
                for value in node.values { visit(value) }
            } else if let nodes = object as? [Any] {
                for node in nodes { visit(node) }
            }
        }
        visit(deviceTree)
        try require(matches.count == 1, "Missing or ambiguous /arm-io/centauri node in device tree")
        return matches[0]
    }
}
