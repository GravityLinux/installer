// SPDX-License-Identifier: GPL-2.0-only
import Foundation
import Testing
@testable import GravityCore

@Test func rawFirmwareArchiveRetainsLongHardlinksWhenAppendingSources() throws {
    let temporary = try TemporaryDirectory(), root = temporary.url
    let first = root.appending("board-profile.json"), source = root.appending("raw-source")
    try write(Data("small initial archive".utf8), to: first)
    let name = "bluetooth/" + String(repeating: "x", count: 110) + ".ptb"
    let secondName = "bluetooth/" + String(repeating: "y", count: 110) + ".ptb"
    let payload = Data("shared AMKOR and USI patch data".utf8)
    try write(payload, to: source.appending(name))
    try fm.linkItem(at: source.appending(name), to: source.appending(secondName))
    let archive = root.appending("all_firmware.tar.gz")
    try FirmwareArchive.create(at: archive, sources: [
        FirmwareArchiveSource(source: first, name: "board-profile.json"),
        FirmwareArchiveSource(source: source, name: "firmware")
    ], commands: SystemCommands())
    let unpacked = root.appending("unpacked"); try mkdir(unpacked)
    _ = try SystemCommands().run("/usr/bin/tar", ["-xf", archive.path, "-C", unpacked.path], input: nil)
    #expect(try Data(contentsOf: unpacked.appending("firmware/" + name)) == payload)
    #expect(try Data(contentsOf: unpacked.appending("firmware/" + secondName)) == payload)
}
