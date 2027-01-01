// SPDX-License-Identifier: GPL-2.0-only
import Foundation
import Testing
@testable import GravityCore

private struct M4Identity: Sendable {
    let board: String
    let chip: Int64
    let boardID: Int64
    let radio: String
    let trackpad: Bool
    var hardware: HardwareIdentity { HardwareIdentity(deviceClass: board + "ap", chipID: chip, boardID: boardID) }
}
// Independently recorded from Apple's 25G83 manifest and device-tree data.
private let m4Identities = [
    M4Identity(board: "j575c", chip: 0x6041, boardID: 2, radio: "aruba", trackpad: false),
    M4Identity(board: "j604", chip: 0x8132, boardID: 0x22, radio: "guam", trackpad: true),
    M4Identity(board: "j614c", chip: 0x6041, boardID: 4, radio: "mriya", trackpad: true),
    M4Identity(board: "j614s", chip: 0x6040, boardID: 4, radio: "mriya", trackpad: true),
    M4Identity(board: "j616c", chip: 0x6041, boardID: 6, radio: "hostomel", trackpad: true),
    M4Identity(board: "j616s", chip: 0x6040, boardID: 6, radio: "hostomel", trackpad: true),
    M4Identity(board: "j713", chip: 0x8132, boardID: 0x2c, radio: "garden", trackpad: true),
    M4Identity(board: "j715", chip: 0x8132, boardID: 0x2e, radio: "kos", trackpad: true),
    M4Identity(board: "j773g", chip: 0x8132, boardID: 0x2a, radio: "sakhalin", trackpad: false),
    M4Identity(board: "j773s", chip: 0x6040, boardID: 2, radio: "sakhalin", trackpad: false)
]

private func m4TestProfile(_ original: BoardProfile, firmware: any BoardFirmwareLoading) -> BoardProfile {
    BoardProfile(id: original.id, deviceClass: original.deviceClass, chipID: original.chipID,
        boardIDs: original.boardIDs, minimumMacOS: original.minimumMacOS,
        minimumSystemFirmware: original.minimumSystemFirmware, restore: original.restore,
        firmwareMachine: original.firmwareMachine, firmware: firmware, boot: original.boot,
        storage: original.storage, presentation: original.presentation,
        installationModes: original.installationModes, availability: original.availability,
        acceptsUnscopedImages: original.acceptsUnscopedImages)
}

@Test func m4FamilyMatchesExactProductsAndLeavesBothIMacsUnsupported() throws {
    let registry = BoardRegistry.builtIn
    let standardBoards: Set<String> = ["j604", "j614c", "j614s", "j616c", "j616s", "j700", "j713", "j715", "j773g", "j773s"]
    let m5DeveloperBoards = ["j813", "j815", "j873s"]
    #expect(Set(registry.profiles.map(\.id)) == Set(m4Identities.map(\.board) + ["j700"] + m5DeveloperBoards))
    #expect(Set(registry.availableProfiles().map(\.id)) == standardBoards)
    #expect(Set(registry.availableProfiles(developer: true).map(\.id)) == Set(m4Identities.map(\.board) + ["j700"] + m5DeveloperBoards))
    for identity in m4Identities {
        let isStandard = standardBoards.contains(identity.board)
        if !isStandard {
            do {
                _ = try registry.resolve(identity.hardware)
                Issue.record("Untested board \(identity.board) resolved without developer mode")
            } catch let error as BoardSupportError {
                #expect(error.reason == .developerRequired && error.productNumber == identity.board)
                #expect(error.supportedBoards == standardBoards.sorted())
            }
        }
        let profile = try registry.resolve(identity.hardware, developer: !isStandard)
        #expect(profile.id == identity.board && profile.firmwareMachine == identity.board)
        #expect(profile.minimumSystemFirmware == "26.6.2")
        #expect(profile.availability == (isStandard ? .standard : .developer))
        #expect(profile.presentation.status == (isStandard ? "Alpha" : "Untested"))
        #expect(profile.acceptsUnscopedImages == (identity.board == "j773g"))
        #expect(throws: BoardSupportError.self) {
            try registry.resolve(HardwareIdentity(deviceClass: identity.board + "ap", chipID: 0x8140, boardID: identity.boardID), developer: true)
        }
        if identity.board != "j773g" {
            #expect(throws: BoardSupportError.self) {
                try registry.resolve(HardwareIdentity(deviceClass: identity.board + "ap", chipID: identity.chip, boardID: 255), developer: true)
            }
        }
        if let loader = profile.firmware as? M4Firmware {
            #expect(loader.radio.module == identity.radio && loader.trackpad == identity.trackpad)
            #expect(loader.camera?.board == (loader.camera == nil ? nil : identity.board))
            #expect((loader.camera != nil) == ["j604", "j614c", "j614s", "j616c", "j616s", "j713", "j715"].contains(identity.board))
        }
    }
    #expect(J700.profile.presentation.status == "Alpha")
    for (device, board) in [("j623ap", 0x24), ("j624ap", 0x26)] {
        #expect(throws: BoardSupportError.self) {
            try registry.resolve(HardwareIdentity(deviceClass: device, chipID: 0x8132, boardID: Int64(board)), developer: true)
        }
    }
}

private func syntheticM4Camera(_ pin: ISPSetfile) -> (ISPSetfile, Data) {
    var data = Data((0..<4).map { UInt8(truncatingIfNeeded: pin.magic >> ((3 - $0) * 8)) })
    data.appendLE(1); data.appendLE(0, bytes: 8); data.appendLE(UInt64(pin.sections))
    for index in 0..<pin.sections {
        let length = index == pin.sections - 1 ? pin.size - data.count - 4 : 6
        data.appendLE(UInt64(length)); data.append(Data(repeating: 0x5a, count: length))
    }
    return (ISPSetfile(board: pin.board, name: pin.name, magic: pin.magic, size: pin.size,
        sections: pin.sections, sha256: data.sha256, requiresModuleCalibration: pin.requiresModuleCalibration), data)
}

@Test(arguments: m4Identities.filter { !["j713", "j773g"].contains($0.board) }.map(\.board))
func m4BoardFirmwareArchiveRoundTrips(boardID: String) throws {
    let identity = try #require(m4Identities.first { $0.board == boardID })
    let original = try BoardRegistry.builtIn.profile(id: boardID, developer: true)
    var loader = try #require(original.firmware as? M4Firmware)
    let temporary = try TemporaryDirectory()
    let root = ProcessInfo.processInfo.environment["GRAVITY_FIRMWARE_COMPAT_FIXTURES"]
        .map { URL(fileURLWithPath: $0).appending(boardID) } ?? temporary.url
    let recovery = root.appending("recovery"), raw = root.appending("raw"), source = root.appending("source")
    loader.host = root.appending("macos"); loader.factory = root.appending("factory")
    let wifi = recovery.appending("usr/share/firmware/wifi"), bt = recovery.appending("usr/share/firmware/bluetooth")
    for (name, path) in loader.radio.wifiAliases {
        try write(Data((name.hasSuffix(".txt") ? "boardrev =0x14\n" : "synthetic-" + name).utf8), to: wifi.appending(path))
    }
    for vendor in ["AMKOR", "USI"] {
        for ext in ["bin", "ptb"] {
            try write(Data(("synthetic-" + vendor + ext).utf8), to: bt.appending("BCM4388C2_fixture_PCIE_macOS_Willamette_\(identity.radio.capitalized)_OS_\(vendor)_fixture.\(ext)"))
        }
    }
    let fud = raw.appending("fud_firmware"); try mkdir(fud)
    if identity.trackpad {
        let commands: [[String: Any]] = [
            ["Type": "Config", "Config": ["Interface Config": [["bInterfaceNumber": 1]]]],
            ["Type": "Binary", "Payload": Data("synthetic-trackpad".utf8), "Address": 4096]
        ]
        let xml = try PropertyListSerialization.data(fromPropertyList: ["C1FD0,0": commands], format: .xml, options: 0)
        let document = try XMLDocument(data: xml), dictionary = try #require(document.rootElement()?.elements(forName: "dict").first)
        try write(seq([ascii("IM4P"), ascii("mtfw"), ascii("synthetic"), der(4, Data(dictionary.xmlString.utf8))]),
                  to: fud.appending(boardID + "/Multitouch.im4p"))
    }
    var fixtureMetadata: [String: Any] = ["synthetic": true]
    if let pin = loader.camera {
        let (fixturePin, data) = syntheticM4Camera(pin); loader.camera = fixturePin
        try write(data, to: loader.host.appending("usr/libexec/appleh16camerad"))
        fixtureMetadata["camera_sha256"] = data.sha256
    }
    var tree: [[String: Any]] = []
    if loader.collectFactoryCalibration {
        let records = try RadioKind.allCases.map { kind in
            seq([integer(try Data(kind.record.utf8).uint(0, 4)), ascii("synthetic"), der(4, Data(("BLOB-" + kind.rawValue).utf8))])
        }
        let payload = seq([integer(try Data("BWCl".utf8).uint(0, 4))] + records)
        try write(seq([ascii("IMG4"), seq([ascii("IM4P"), ascii("BWCl"), ascii("synthetic"), der(4, payload)])]),
                  to: loader.factory.appending("BWCl-\(identity.radio)-4388-C2-fixture"))
        tree = [["IORegistryEntryName": "chosen", "mac-address-wifi0": Data([2,17,34,51,68,85]), "mac-address-bluetooth0": Data([2,17,34,51,68,85])]]
    }
    let kernel = source.appending("kernelcache.fixture")
    var bytes = Data("2214A_RCFG".utf8); bytes.append(Data(count: 0x2f - bytes.count)); bytes.appendLE(0x18000)
    bytes.append(Data(repeating: 0x42, count: 0x18000))
    try write(seq([ascii("IM4P"), ascii("krnl"), ascii("synthetic"), der(4, bytes)]), to: kernel)
    let profile = m4TestProfile(original, firmware: loader)
    let context = FirmwareCollectionContext(recovery: recovery, fud: fud, kernel: kernel, raw: raw,
        deviceTree: tree, hardware: identity.hardware, resources: root, restore: root, restoreIdentity: [:])
    try loader.validateRecovery(FirmwareValidationContext(recovery: recovery, hardware: identity.hardware, resources: root), events: { _ in })
    try FirmwarePipeline.collect(board: profile, hardware: identity.hardware, context: context,
        destination: root.appending("expected"), archive: source.appending("all_firmware.tar.gz"), commands: SystemCommands(), events: { _ in })
    if fm.fileExists(atPath: loader.host.path) { try fm.removeItem(at: loader.host) }
    let rebuilt = root.appending("rebuilt")
    try FirmwarePipeline.rebuild(source: source, destination: rebuilt, resources: root, boardID: boardID,
        registry: BoardRegistry(profiles: [profile]), developer: true, commands: SystemCommands(), events: { _ in })
    for name in ["firmware.tar", "firmware.cpio", "manifest.txt"] {
        #expect(try Data(contentsOf: root.appending("expected/" + name)) == Data(contentsOf: rebuilt.appending(name)))
    }
    try write(jsonData(fixtureMetadata), to: root.appending("fixture.json"))
    // Every laptop must fail if its own trackpad is absent, even if another
    // board's trackpad data exists in the same raw archive.
    if identity.trackpad {
        try fm.moveItem(at: fud.appending(boardID), to: fud.appending("j999"))
        let rejected = try FirmwarePackage(root.appending("rejected"))
        #expect(throws: (any Error).self) {
            try loader.collect(context, into: rejected, events: { _ in })
        }
        try rejected.close()
    }
}

@Test(.serialized, .enabled(if: ProcessInfo.processInfo.environment["GRAVITY_M4_IPSW"] != nil),
      arguments: m4Identities.map(\.board))
func m4RealIPSWCollectionsRebuildIdentically(boardID: String) throws {
    let env = ProcessInfo.processInfo.environment, temporary = try TemporaryDirectory()
    let identity = try #require(m4Identities.first { $0.board == boardID })
    let original = try BoardRegistry.builtIn.resolve(identity.hardware, developer: true)
    let archive = try ZIPArchive(URL(fileURLWithPath: try #require(env["GRAVITY_M4_IPSW"])))
    let manifest = try plist(archive.data("BuildManifest.plist"))
    let build = try original.restore.selectIdentity(in: manifest, hardware: identity.hardware)
    let recovery = URL(fileURLWithPath: try #require(env["GRAVITY_M4_RECOVERY"]))
    let macos = URL(fileURLWithPath: try #require(env["GRAVITY_M4_MACOS"]))
    var profile = original
    if var loader = original.firmware as? M4Firmware {
        loader.host = macos; loader.factory = temporary.url.appending("absent-factory")
        profile = m4TestProfile(original, firmware: loader)
    } else if boardID == "j773g" {
        profile = m4TestProfile(original, firmware: J773gFirmware(factory: temporary.url.appending("absent-factory")))
    }
    try profile.firmware.validateRecovery(FirmwareValidationContext(recovery: recovery,
        hardware: identity.hardware, resources: temporary.url), events: { _ in })
    let source = temporary.url.appending("source"), raw = temporary.url.appending("raw")
    let fud = raw.appending("fud_firmware"); try mkdir(fud.appending(boardID))
    var copied = Set<String>(), kernel: URL?
    for (key, entry) in dict(build["Manifest"]).sorted(by: { $0.key < $1.key }) {
        let info = dict(dict(entry)["Info"]), path = string(info["Path"])
        if path.hasPrefix("kernelcache.") && kernel == nil {
            kernel = source.appending(URL(fileURLWithPath: path).lastPathComponent)
            try archive.extract(path, to: kernel!)
        }
        guard info["IsFUDFirmware"] as? Bool == true,
              info["IsLoadedByiBoot"] as? Bool != true,
              info["IsLoadedByiBootStage1"] as? Bool != true, path.hasSuffix(".im4p") else { continue }
        if copied.insert(path).inserted { try archive.extract(path, to: fud.appending(path)) }
        try fm.createSymbolicLink(atPath: fud.appending(boardID + "/" + key + ".im4p").path,
                                  withDestinationPath: "../" + path)
    }
    let context = FirmwareCollectionContext(recovery: recovery, fud: fud, kernel: kernel, raw: raw,
        deviceTree: [:], hardware: identity.hardware, resources: temporary.url, restore: fud, restoreIdentity: build)
    let output = temporary.url.appending("expected"), rebuilt = temporary.url.appending("rebuilt")
    try FirmwarePipeline.collect(board: profile, hardware: identity.hardware, context: context,
        destination: output, archive: source.appending("all_firmware.tar.gz"), commands: SystemCommands(), events: { _ in })
    try FirmwarePipeline.rebuild(source: source, destination: rebuilt, resources: temporary.url, boardID: boardID,
        registry: BoardRegistry(profiles: [profile]), developer: true, commands: SystemCommands(), events: { _ in })
    for name in ["firmware.tar", "firmware.cpio", "manifest.txt"] {
        #expect(try Data(contentsOf: output.appending(name)) == Data(contentsOf: rebuilt.appending(name)))
    }
    if let destination = env["GRAVITY_M4_QUALIFY_OUTPUT"] {
        let retained = URL(fileURLWithPath: destination).appending(boardID)
        try copy(source, retained.appending("source")); try copy(output, retained.appending("expected"))
    }
}
