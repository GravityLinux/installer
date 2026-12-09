// SPDX-License-Identifier: GPL-2.0-only
import Foundation
import Testing
@testable import GravityCore

@Test func audioTuningsParsesAcousticIDFromDeviceTree() throws {
    let le35 = Data([35, 0, 0, 0])
    let tree: [String: Any] = [
        "IORegistryEntryName": "device-tree",
        "IORegistryEntryChildren": [
            [
                "IORegistryEntryName": "product",
                "IORegistryEntryChildren": [
                    ["IORegistryEntryName": "audio", "acoustic-id": le35]
                ]
            ]
        ]
    ]
    #expect(try AudioTunings.acousticID(in: tree) == 35)
    #expect(try AudioTunings.acousticID(in: [["IORegistryEntryName": "chosen"]]) == nil)

    let badTree: [[String: Any]] = [["IORegistryEntryName": "audio", "acoustic-id": Data([1, 2])]]
    #expect(throws: InstallerError.self) { _ = try AudioTunings.acousticID(in: badTree) }
}

@Test func audioTuningsValidatesAndCollectsIntoArchiveSource() throws {
    let temp = try TemporaryDirectory(prefix: "gravity-audio-test")
    let host = temp.url.appending("host")
    let raw = temp.url.appending("raw")
    try mkdir(raw)

    let aidRoot = host.appending("System/Library/Audio/Tunings/AID35")
    try write(Data("graph".utf8), to: aidRoot.appending("DSP/Graphs/builtin_speaker_out.dspg"))
    try write(Data("strip".utf8), to: aidRoot.appending("DSP/Strips/builtin_speaker_out_general.austrip"))
    try write(Data("spp3".utf8), to: aidRoot.appending("DSP/Strips/aid35-aufx-spp3-appl.plist"))

    let tree: [[String: Any]] = [["IORegistryEntryName": "audio", "acoustic-id": Data([35, 0, 0, 0])]]
    try AudioTunings.validate(deviceTree: tree, host: host)

    let source = try #require(try AudioTunings.collect(deviceTree: tree, raw: raw, host: host))
    #expect(source.name == "audio")
    #expect(try Data(contentsOf: source.source.appending("AID35/DSP/Graphs/builtin_speaker_out.dspg")) == Data("graph".utf8))
    #expect(try Data(contentsOf: source.source.appending("AID35/DSP/Strips/aid35-aufx-spp3-appl.plist")) == Data("spp3".utf8))

    // Removing a required speaker tuning file must fail validation before partitioning.
    try fm.removeItem(at: aidRoot.appending("DSP/Strips/builtin_speaker_out_general.austrip"))
    #expect(throws: InstallerError.self) { try AudioTunings.validate(deviceTree: tree, host: host) }
}

@Test func audioTuningsRejectsSymlinkEscape() throws {
    let temp = try TemporaryDirectory(prefix: "gravity-audio-escape")
    let host = temp.url.appending("host")
    let secret = temp.url.appending("outside.plist")
    try write(Data("secret".utf8), to: secret)

    let aidRoot = host.appending("System/Library/Audio/Tunings/AID36")
    try write(Data("graph".utf8), to: aidRoot.appending("DSP/Graphs/builtin_speaker_out.dspg"))
    try write(Data("strip".utf8), to: aidRoot.appending("DSP/Strips/builtin_speaker_out_general.austrip"))
    try fm.createSymbolicLink(at: aidRoot.appending("DSP/Strips/escape.plist"), withDestinationURL: secret)

    let tree: [[String: Any]] = [["IORegistryEntryName": "audio", "acoustic-id": Data([36, 0, 0, 0])]]
    #expect(throws: InstallerError.self) { try AudioTunings.validate(deviceTree: tree, host: host) }
}

@Test func audioTuningsRequiresPropstripReferencedFiles() throws {
    let temp = try TemporaryDirectory(prefix: "gravity-audio-propstrip")
    let host = temp.url.appending("host")
    let aidRoot = host.appending("System/Library/Audio/Tunings/AID37")
    try write(Data("graph".utf8), to: aidRoot.appending("DSP/Graphs/builtin_speaker_out.dspg"))
    try write(Data("strip".utf8), to: aidRoot.appending("DSP/Strips/builtin_speaker_out_general.austrip"))
    let propstrip: [String: Any] = [
        "Boxes": [[
            "Name": "LSM",
            "Properties": [[
                "Number": 6632,
                "Path": "/System/Library/Audio/Tunings/AID37/DSP/Strips/aid37-aufx-flow-appl.plist"
            ]]
        ]]
    ]
    let propData = try PropertyListSerialization.data(fromPropertyList: propstrip, format: .xml, options: 0)
    try write(propData, to: aidRoot.appending("DSP/Strips/builtin_speaker_out_general.propstrip"))

    let tree: [[String: Any]] = [["IORegistryEntryName": "audio", "acoustic-id": Data([37, 0, 0, 0])]]
    #expect(throws: InstallerError.self) { try AudioTunings.validate(deviceTree: tree, host: host) }

    try write(Data("flow".utf8), to: aidRoot.appending("DSP/Strips/aid37-aufx-flow-appl.plist"))
    try AudioTunings.validate(deviceTree: tree, host: host)
}
