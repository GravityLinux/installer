// SPDX-License-Identifier: GPL-2.0-only
import Foundation
import Testing
@testable import GravityCore

// Synthetic opaque records only; no extracted Apple tables are stored in Git.
private func ispFixture() -> (ISPSetfile, Data) {
    var table = Data([0x12, 0x34, 0x01, 0x06])
    table.appendLE(1); table.appendLE(0, bytes: 8); table.appendLE(2)
    for tag in [0x1234, 0x5678] {
        table.appendLE(8); table.appendLE(0)
        table.appendLE(UInt64(tag), bytes: 2); table.appendLE(0xbeef, bytes: 2)
    }
    return (ISPSetfile(board: "fixture", name: "1234_01XX", magic: 0x12340106,
        size: table.count, sections: 2, sha256: table.sha256, requiresModuleCalibration: true), table)
}

@Test func ispExtractsUnalignedTableAndDeduplicatesUniversalCopies() throws {
    let (spec, table) = ispFixture()
    let daemon = Data(repeating: 0xa5, count: 7) + table + Data(repeating: 0x5a, count: 13) + table
    let file = try spec.extract(daemon)
    #expect(file.name == "apple/isp_1234_01XX.dat")
    #expect(file.data == table)
    #expect(!file.includeInBootloader)
}

@Test func ispRejectsMissingTruncatedMalformedAndUnqualifiedTables() throws {
    let (spec, table) = ispFixture()
    #expect(throws: (any Error).self) { try spec.extract(Data()) }
    #expect(throws: (any Error).self) { try spec.extract(Data(table.dropLast())) }
    var invalid = table; invalid.replaceSubrange(20..<24, with: [0xff, 0xff, 0xff, 0xff])
    #expect(throws: (any Error).self) { try spec.extract(invalid) }
    invalid = table; invalid[16] = 3
    #expect(throws: (any Error).self) { try spec.extract(invalid) }
    invalid = table; invalid[invalid.count - 1] ^= 1
    #expect(throws: (any Error).self) { try spec.extract(invalid) }
    // A malformed false positive must not hide a later valid copy.
    #expect(try spec.extract(Data([0x12, 0x34, 0x01, 0x06]) + Data(repeating: 0xff, count: 44) + table).data == table)
}

@Test func ispRejectsConflictingStructurallyValidCopies() throws {
    let (spec, table) = ispFixture()
    var other = table; other[other.count - 1] ^= 1
    #expect(throws: (any Error).self) { try spec.extract(table + other) }
}

@Test func ispArchiveRebuildRepeatsPackageWithoutTheSourceMacOSVolume() throws {
    let (spec, table) = ispFixture(); let temp = try TemporaryDirectory()
    let host = temp.url.appending("macos")
    try write(Data(repeating: 0xa5, count: 7) + table + table,
              to: host.appending("usr/sbin/appleh16camerad"))
    let collector = ISPData(setfile: spec)
    try collector.validateSource(in: host)
    let raw = temp.url.appending("raw"), initial = temp.url.appending("initial")
    let package = try FirmwarePackage(initial)
    let sources = try collector.collect(from: host, raw: raw, into: package)
    try package.close()
    #expect(sources.count == 1 && sources[0].name == "isp/fixture")
    let metadataURL = raw.appending("isp/fixture/isp-metadata.json")
    let metadata = dict(try JSONSerialization.jsonObject(with: Data(contentsOf: metadataURL)))
    #expect(string(metadata["stage"]) == "extracted-template")
    #expect(metadata["requiresModuleCalibration"] as? Bool == true)
    #expect(string(metadata["name"]) == "apple/isp_1234_01XX.dat")
    #expect(string(metadata["source"]) == "usr/sbin/appleh16camerad")

    let archive = temp.url.appending("all_firmware.tar.gz")
    try FirmwareArchive.create(at: archive, sources: sources, commands: SystemCommands())
    let unpacked = temp.url.appending("unpacked"); try mkdir(unpacked)
    _ = try SystemCommands().run("/usr/bin/tar", ["-xf", archive.path, "-C", unpacked.path], input: nil)
    try fm.removeItem(at: host)
    let rebuilt = temp.url.appending("rebuilt"), second = try FirmwarePackage(rebuilt)
    try collector.rebuild(from: unpacked, into: second); try second.close()
    for name in ["firmware.tar", "firmware.cpio", "manifest.txt"] {
        #expect(try Data(contentsOf: initial.appending(name)) == Data(contentsOf: rebuilt.appending(name)))
    }
    let extracted = try SystemCommands().run("/usr/bin/tar", ["-xOf", rebuilt.appending("firmware.tar").path, spec.firmwareName], input: nil)
    #expect(extracted == table)
    // The archive contains data plus provenance, not a copy of the executable.
    let entries = String(decoding: try SystemCommands().run("/usr/bin/tar", ["-tzf", archive.path], input: nil), as: UTF8.self)
    #expect(!entries.contains("appleh16camerad"))
}

@Test func ispSupportsBoardSpecificFirmwareNameOverride() throws {
    let (baseSpec, table) = ispFixture()
    let spec = baseSpec.forBoard("j813", firmwareName: "apple/isp/j813-imx958.dat")
    #expect(spec.board == "j813" && spec.firmwareName == "apple/isp/j813-imx958.dat")
    let temp = try TemporaryDirectory()
    let host = temp.url.appending("macos"), raw = temp.url.appending("raw")
    try write(table, to: host.appending("usr/libexec/appleh16camerad"))
    let collector = ISPData(setfile: spec)
    let initial = temp.url.appending("initial"), first = try FirmwarePackage(initial)
    let sources = try collector.collect(from: host, raw: raw, into: first)
    try first.close()
    #expect(sources.count == 1 && sources[0].name == "isp/j813")
    let rebuilt = temp.url.appending("rebuilt"), second = try FirmwarePackage(rebuilt)
    try collector.rebuild(from: raw, into: second)
    try second.close()
    for name in ["firmware.tar", "firmware.cpio", "manifest.txt"] {
        #expect(try Data(contentsOf: initial.appending(name)) == Data(contentsOf: rebuilt.appending(name)))
    }
    let extracted = try SystemCommands().run("/usr/bin/tar", ["-xOf", rebuilt.appending("firmware.tar").path, "apple/isp/j813-imx958.dat"], input: nil)
    #expect(extracted == table)
}

@Test func ispRebuildRejectsDamagedTemplateOrCalibrationStageMetadata() throws {
    let (spec, table) = ispFixture(); let temp = try TemporaryDirectory()
    let host = temp.url.appending("macos"), raw = temp.url.appending("raw")
    try write(table, to: host.appending("usr/libexec/appleh16camerad"))
    let collector = ISPData(setfile: spec), first = try FirmwarePackage(temp.url.appending("initial"))
    _ = try collector.collect(from: host, raw: raw, into: first); try first.close()
    let payload = raw.appending("isp/fixture/" + spec.firmwareName)
    var bad = table; bad[bad.count - 1] ^= 1; try write(bad, to: payload)
    let second = try FirmwarePackage(temp.url.appending("rebuilt"))
    #expect(throws: (any Error).self) { try collector.rebuild(from: raw, into: second) }
    try write(table, to: payload)
    let metadataURL = raw.appending("isp/fixture/isp-metadata.json")
    var metadata = dict(try JSONSerialization.jsonObject(with: Data(contentsOf: metadataURL)))
    metadata["requiresModuleCalibration"] = false
    try write(jsonData(metadata), to: metadataURL)
    #expect(throws: (any Error).self) { try collector.rebuild(from: raw, into: second) }
    try second.close()
}

@Test func ispLegacyArchiveStillRequiresPinnedDataAndPreservesBoardMetadata() throws {
    let (spec, table) = ispFixture(), temp = try TemporaryDirectory()
    let raw = temp.url.appending("raw"), host = temp.url.appending("macos")
    let saved = raw.appending("neo-board-data")
    let boardMetadata = Data("board metadata must survive ISP collection".utf8)
    try write(boardMetadata, to: saved.appending("metadata.json"))
    try write(table, to: host.appending("usr/libexec/appleh16camerad"))
    let collector = ISPData(setfile: spec, archiveName: "neo-board-data")
    let package = try FirmwarePackage(temp.url.appending("initial"))
    let sources = try collector.collect(from: host, raw: raw, into: package)
    try package.close()
    #expect(sources.count == 1 && sources[0].name == "neo-board-data")
    #expect(try Data(contentsOf: saved.appending("metadata.json")) == boardMetadata)
    try fm.removeItem(at: saved.appending(ISPData.metadataName))
    let rebuilt = try FirmwarePackage(temp.url.appending("rebuilt"))
    #expect(throws: (any Error).self) { try collector.rebuild(from: raw, into: rebuilt) }
    try collector.rebuild(from: raw, into: rebuilt, allowLegacyMetadata: true)
    try rebuilt.close()
    var damaged = table; damaged[damaged.count - 1] ^= 1
    try write(damaged, to: saved.appending(spec.firmwareName))
    // Even a matching newly calculated saved hash cannot qualify changed bytes.
    try write(jsonData(["camera_sha256": damaged.sha256]), to: saved.appending("metadata.json"))
    let rejected = try FirmwarePackage(temp.url.appending("rejected"))
    #expect(throws: (any Error).self) {
        try collector.rebuild(from: raw, into: rejected, allowLegacyMetadata: true)
    }
    try rejected.close()
}

@Test(.enabled(if: ProcessInfo.processInfo.environment["GRAVITY_ISP_CAMERA_DAEMON"] != nil),
      arguments: ["j700", "j616c"])
func ispRealDaemonMatchesBoardPinsAndRebuildsOffline(board: String) throws {
    let source = URL(fileURLWithPath: ProcessInfo.processInfo.environment["GRAVITY_ISP_CAMERA_DAEMON"]!)
    let data = try Data(contentsOf: source)
    let spec = board == "j700" ? J700FirmwareCollectors.cameraSetfile : J616cISPData.setfile
    let file = try spec.extract(data)
    #expect(file.data.count == spec.size)
    #expect(file.data.sha256 == spec.sha256)
    let temp = try TemporaryDirectory(), host = temp.url.appending("macos")
    try write(data, to: host.appending("usr/libexec/appleh16camerad"))
    let output = ProcessInfo.processInfo.environment["GRAVITY_ISP_EXTRACT_OUTPUT"]
        .map { URL(fileURLWithPath: $0).appending(board) } ?? temp.url.appending("output")
    let package = try FirmwarePackage(output)
    let collector = ISPData(setfile: spec, archiveName: board == "j700" ? "neo-board-data" : nil)
    try collector.validateSource(in: host)
    let sources = try collector.collect(from: host, raw: output.appending("raw"), into: package)
    try package.close()
    let archive = output.appending("all_firmware.tar.gz")
    try FirmwareArchive.create(at: archive, sources: sources, commands: SystemCommands())
    let unpacked = temp.url.appending("unpacked"); try mkdir(unpacked)
    _ = try SystemCommands().run("/usr/bin/tar", ["-xf", archive.path, "-C", unpacked.path], input: nil)
    try fm.removeItem(at: host)
    let rebuilt = output.appending("rebuilt"), second = try FirmwarePackage(rebuilt)
    try collector.rebuild(from: unpacked, into: second); try second.close()
    for name in ["firmware.tar", "firmware.cpio", "manifest.txt"] {
        #expect(try Data(contentsOf: output.appending(name)) == Data(contentsOf: rebuilt.appending(name)))
    }
    let extracted = try SystemCommands().run("/usr/bin/tar",
        ["-xOf", rebuilt.appending("firmware.tar").path, spec.firmwareName], input: nil)
    #expect(extracted == file.data)
    // Qualify the migration path for archives made before ISP provenance existed.
    if board == "j700" {
        try fm.removeItem(at: unpacked.appending("neo-board-data/" + ISPData.metadataName))
        let legacy = try FirmwarePackage(output.appending("legacy-rebuilt"))
        try collector.rebuild(from: unpacked, into: legacy, allowLegacyMetadata: true)
        try legacy.close()
        #expect(try Data(contentsOf: output.appending("firmware.cpio")) ==
                    Data(contentsOf: output.appending("legacy-rebuilt/firmware.cpio")))
    }
}
