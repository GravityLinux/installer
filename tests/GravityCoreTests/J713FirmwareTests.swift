// SPDX-License-Identifier: GPL-2.0-only
import Foundation
import Testing
@testable import GravityCore

/// Synthetic equivalents of the air-j713 Python branch's firmware fixtures.
/// No Apple binaries or machine calibration are used.
struct J713FirmwareFixture {
    let root: URL
    let recovery: URL, fud: URL, kernel: URL
    let hardware = HardwareIdentity(deviceClass: "j713ap", chipID: 0x8132, boardID: 0x2c)
    static let skus = ["ID", "X0", "X2", "X3"]
    static var wifiNames: Set<String> {
        Set(["4388c0", "4388c2"].flatMap { stepping -> [String] in
            let base = "brcm/brcmfmac\(stepping)-pcie.apple,garden"
            return [base + ".bin", base + ".sig"] + skus.flatMap { sku in
                ["bin", "clm_blob", "txcap_blob"].map { base + "-\(sku).\($0)" } +
                    ["a", "u"].map { base + "-WLMT-\($0)-4.9-\(sku).txt" }
            }
        })
    }
    static let bluetoothNames: Set<String> = [
        "brcm/brcmbt4388c2-apple,garden-a.bin", "brcm/brcmbt4388c2-apple,garden-a.ptb",
        "brcm/brcmbt4388c2-apple,garden-u.bin", "brcm/brcmbt4388c2-apple,garden-u.ptb"
    ]
    var wifi: URL { recovery.appending("usr/share/firmware/wifi") }
    var bluetooth: URL { recovery.appending("usr/share/firmware/bluetooth") }
    init(_ root: URL) throws {
        self.root = root; recovery = root.appending("recovery"); fud = root.appending("fud_firmware"); kernel = root.appending("source/kernelcache.fixture")
        let base = wifi.appending("C-4388__s-C2")
        try write(Data("garden-base-firmware".utf8), to: base.appending("garden.trx"))
        try write(Data("garden-signature".utf8), to: base.appending("garden.sig"))
        for sku in Self.skus {
            for ext in ["trx", "clmb", "txcb"] { try write(Data(("garden-" + ext).utf8), to: base.appending("garden-\(sku).\(ext)")) }
            for vendor in ["a", "u"] {
                try write(Data("boardrev =0x14\nvendor=\(vendor)\nsku=\(sku)\n".utf8), to: base.appending("P-garden-\(sku)_M-WLMT_V-\(vendor)__m-4.9.txt"))
            }
        }
        // These must not leak into the board-specific outputs.
        try write(Data("other-board".utf8), to: base.appending("sakhalin.trx"))
        try write(Data("unlisted-variant".utf8), to: base.appending("garden.clmb"))
        for vendor in ["AMKOR", "USI"] {
            for ext in ["bin", "ptb"] {
                try write(Data(("garden-" + vendor + "-" + ext).utf8), to: bluetooth.appending("BCM4388C2_23.5_PCIE_macOS_Willamette_Garden_CLPC_OS_\(vendor)_20251203.\(ext)"))
            }
        }
        for name in ["BCM4388C2_1_PCIE_macOS_Willamette_Sakhalin_AMKOR.bin", "BCM4388C2_1_PCIE_macOS_Willamette_Garden_AMKOR_USI.bin", "BCM4388C2_1_PCIE_macOS_Willamette_Garden_USI_DEV.bin"] {
            try write(Data("incorrect-bluetooth".utf8), to: bluetooth.appending(name))
        }
        let commands: [[String: Any]] = [
            ["Type": "Config", "Config": ["Interface Config": [["bInterfaceNumber": 1]]]],
            ["Type": "Binary", "Payload": Data("synthetic-trackpad".utf8), "Address": 4096]
        ]
        let xml = try PropertyListSerialization.data(fromPropertyList: ["C1FD0,0": commands], format: .xml, options: 0)
        let document = try XMLDocument(data: xml), dictionary = try #require(document.rootElement()?.elements(forName: "dict").first)
        let payload = seq([ascii("IM4P"), ascii("mtfw"), ascii("synthetic"), der(4, Data(dictionary.xmlString.utf8))])
        try write(payload, to: fud.appending("Firmware/Multitouch-fixture.im4p"))
        try mkdir(fud.appending("j713"))
        try fm.createSymbolicLink(atPath: fud.appending("j713/Multitouch.im4p").path, withDestinationPath: "../Firmware/Multitouch-fixture.im4p")
        var bytes = Data("2214A_RCFG".utf8); bytes.append(Data(count: 0x2f - bytes.count)); bytes.appendLE(0x18000)
        bytes.append(Data(repeating: 0x42, count: 0x18000))
        try write(seq([ascii("IM4P"), ascii("krnl"), ascii("synthetic"), der(4, bytes)]), to: kernel)
    }
    func collectAndRebuild() throws {
        let original = J713.profile, source = root.appending("source"), expected = root.appending("expected"), rebuilt = root.appending("rebuilt")
        let host = root.appending("macos")
        let pin = J616cISPData.setfile.forBoard("j713")
        var table = Data((0..<4).map { UInt8(truncatingIfNeeded: pin.magic >> ((3 - $0) * 8)) })
        table.appendLE(1); table.appendLE(0, bytes: 8); table.appendLE(UInt64(pin.sections))
        for index in 0..<pin.sections {
            let length = index == pin.sections - 1 ? pin.size - table.count - 4 : 6
            table.appendLE(UInt64(length)); table.append(Data(repeating: 0x5a, count: length))
        }
        let fixturePin = ISPSetfile(board: pin.board, name: pin.name, magic: pin.magic, size: pin.size,
            sections: pin.sections, sha256: table.sha256, requiresModuleCalibration: pin.requiresModuleCalibration)
        try write(table, to: host.appending("usr/libexec/appleh16camerad"))
        let board = BoardProfile(id: original.id, deviceClass: original.deviceClass, chipID: original.chipID,
            boardIDs: original.boardIDs, minimumMacOS: original.minimumMacOS,
            minimumSystemFirmware: original.minimumSystemFirmware, restore: original.restore,
            firmwareMachine: original.firmwareMachine,
            firmware: J713Firmware(host: host, camera: fixturePin),
            presentation: original.presentation)
        let context = FirmwareCollectionContext(recovery: recovery, fud: fud, kernel: kernel, raw: root.appending("raw"),
            deviceTree: [:], hardware: hardware, resources: root, restore: root, restoreIdentity: [:])
        try board.firmware.validateRecovery(FirmwareValidationContext(recovery: recovery, hardware: hardware, resources: root), events: { _ in })
        try FirmwarePipeline.collect(board: board, hardware: hardware, context: context, destination: expected,
            archive: source.appending("all_firmware.tar.gz"), commands: SystemCommands(), events: { _ in })
        try fm.removeItem(at: host)
        try FirmwarePipeline.rebuild(source: source, destination: rebuilt, resources: root, boardID: board.id,
            registry: BoardRegistry(profiles: [board]), commands: SystemCommands(), events: { _ in })
        for name in ["manifest.txt", "firmware.tar", "firmware.cpio", "u-boot/asmedia/asm2214a-apple.bin"] {
            #expect(try Data(contentsOf: expected.appending(name)) == Data(contentsOf: rebuilt.appending(name)))
        }
        let manifest = try String(contentsOf: expected.appending("manifest.txt"))
        let names = Set(manifest.split(separator: "\n").map { String($0.split(separator: " ")[1]) })
        #expect(names == Self.wifiNames.union(Self.bluetoothNames).union(["apple/tpmtfw-j713.bin", "apple/isp_2224_01XX.dat", "asmedia/asm2214a-apple.bin"]))
        #expect(!fm.fileExists(atPath: root.appending("raw/apple/bluetooth-beamforming.json").path))
        #expect(!fm.fileExists(atPath: root.appending("raw/apple/wifi-calibration.json").path))
    }
}

@Test func j713MatchesOnlyThe13InchM4AirAndUsesQualifiedRestore() throws {
    let hardware = HardwareIdentity(deviceClass: "J713AP", chipID: 0x8132, boardID: 0x2c)
    let board = try BoardRegistry.builtIn.resolve(hardware)
    #expect(board.id == "j713" && board.presentation.productNumber == "j713")
    #expect(board.availability == .standard && board.minimumMacOS == "26.5" && board.minimumSystemFirmware == "26.6.2")
    #expect(board.restore.member == J773g.restore.member && board.restore.decodedSHA256 == J773g.restore.decodedSHA256)
    for device in ["j715ap", "j613ap"] {
        #expect(throws: BoardSupportError.self) { try BoardRegistry.builtIn.resolve(HardwareIdentity(deviceClass: device, chipID: 0x8132, boardID: 0x2c), developer: true) }
    }
    #expect(throws: BoardSupportError.self) { try BoardRegistry.builtIn.resolve(HardwareIdentity(deviceClass: "j713ap", chipID: 0x8140, boardID: 0x2c), developer: true) }
    let identity: [String: Any] = ["ApBoardID": "0x2c", "ApChipID": "0x8132", "Info": ["DeviceClass": "j713ap", "RestoreBehavior": "Erase", "Variant": "macOS Customer"]]
    #expect(try board.restore.selectIdentity(in: ["BuildIdentities": [identity]], hardware: hardware)["ApBoardID"] as? String == "0x2c")
}

@Test func j713WifiAndBluetoothIncludeAllQualifiedVariants() throws {
    let temp = try TemporaryDirectory(), fixture = try J713FirmwareFixture(temp.url)
    try write(Data("truncated-filename".utf8), to: fixture.bluetooth.appending("BCM4388C2_PCIE.bin"))
    let wifi = try J713FirmwareCollectors.wifi(fixture.wifi), bluetooth = try J713FirmwareCollectors.bluetooth(fixture.bluetooth)
    #expect(Set(wifi.map(\.name)) == J713FirmwareFixture.wifiNames && wifi.count == 44)
    #expect(Set(bluetooth.map(\.name)) == J713FirmwareFixture.bluetoothNames)
    #expect(String(decoding: try #require(wifi.first { $0.name == "brcm/brcmfmac4388c2-pcie.apple,garden-WLMT-u-4.9-X0.txt" }).data, as: UTF8.self) == "boardrev=0x14\nvendor=u\nsku=X0\n")
    #expect(String(decoding: try #require(bluetooth.first { $0.name == "brcm/brcmbt4388c2-apple,garden-u.bin" }).data, as: UTF8.self) == "garden-USI-bin")
    #expect(throws: (any Error).self) { try J773gFirmwareCollectors.wifi(fixture.wifi) }
    #expect(throws: (any Error).self) { try J773gFirmwareCollectors.bluetooth(fixture.bluetooth) }
}

@Test func j713RejectsIncompleteRadioFirmwareBeforeInstallation() throws {
    let temp = try TemporaryDirectory(), fixture = try J713FirmwareFixture(temp.url)
    let context = FirmwareValidationContext(recovery: fixture.recovery, hardware: fixture.hardware, resources: temp.url)
    let wifi = fixture.wifi.appending("C-4388__s-C2/garden-X3.txcb"), saved = try Data(contentsOf: wifi)
    try fm.removeItem(at: wifi)
    #expect(throws: (any Error).self) { try J713.profile.firmware.validateRecovery(context, events: { _ in }) }
    try write(saved, to: wifi)
    try fm.removeItem(at: fixture.bluetooth.appending("BCM4388C2_23.5_PCIE_macOS_Willamette_Garden_CLPC_OS_USI_20251203.bin"))
    #expect(throws: (any Error).self) { try J713.profile.firmware.validateRecovery(context, events: { _ in }) }
}

@Test func j713FirmwareArchiveRoundTripsWithoutHostFactoryCalibration() throws {
    let temp = try TemporaryDirectory(), fixture = try J713FirmwareFixture(temp.url)
    try fixture.collectAndRebuild()
    try fm.removeItem(at: fixture.fud.appending("j713/Multitouch.im4p"))
    #expect(throws: (any Error).self) { try Multitouch.files(fixture.fud, requireTrackpadFor: "j713") }
}
