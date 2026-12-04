// SPDX-License-Identifier: GPL-2.0-only
import Foundation
import Testing
@testable import GravityCore

@Test func alsCalibrationExtractsArchivesAndRebuildsDeterministically() throws {
    let calBytes = Data("synthetic-aop-als-calibration-blob".utf8)
    let tree: [[String: Any]] = [[
        "IORegistryEntryName": "als",
        "IORegistryEntryChildren": [[
            "IORegistryEntryName": "AppleSPU",
            "CalibrationData": calBytes,
        ]]
    ]]
    let temp = try TemporaryDirectory(prefix: "gravity-als-test")
    let raw = temp.url.appending("raw"), initial = temp.url.appending("initial")
    let factory = temp.url.appending("factory")
    try write(Data("synthetic-hmca-record".utf8), to: factory.appending("HmCA-fixture"))

    let first = try FirmwarePackage(initial)
    let source = try #require(try ALSCalibration.collect(alsTree: tree, raw: raw, into: first, factory: factory))
    try first.close()
    #expect(source.name == "als")
    #expect(fm.fileExists(atPath: raw.appending("als/factory/HmCA-fixture").path))

    let archive = temp.url.appending("all_firmware.tar.gz")
    try FirmwareArchive.create(at: archive, sources: [source], commands: SystemCommands())
    let unpacked = temp.url.appending("unpacked"); try mkdir(unpacked)
    _ = try SystemCommands().run("/usr/bin/tar", ["-xf", archive.path, "-C", unpacked.path], input: nil)

    let rebuilt = temp.url.appending("rebuilt")
    let second = try FirmwarePackage(rebuilt)
    try ALSCalibration.rebuild(from: unpacked, into: second)
    try second.close()
    for name in ["manifest.txt", "firmware.tar", "firmware.cpio"] {
        #expect(try Data(contentsOf: initial.appending(name)) == Data(contentsOf: rebuilt.appending(name)))
    }

    // Tampered ALS payload must fail closed.
    try write(Data("tampered-als-payload".utf8), to: unpacked.appending("als/apple/aop-als-cal.bin"))
    let bad = try FirmwarePackage(temp.url.appending("bad"))
    #expect(throws: (any Error).self) { try ALSCalibration.rebuild(from: unpacked, into: bad) }
    try bad.close()
}

@Test func alsCalibrationSkipsCleanlyWhenAbsent() throws {
    let temp = try TemporaryDirectory(prefix: "gravity-als-absent")
    let pkg = try FirmwarePackage(temp.url.appending("out"))
    #expect(try ALSCalibration.collect(alsTree: nil, raw: temp.url.appending("raw"), into: pkg) == nil)
    try ALSCalibration.rebuild(from: temp.url.appending("raw"), into: pkg)
    try pkg.close()
}
