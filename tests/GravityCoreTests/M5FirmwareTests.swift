// SPDX-License-Identifier: GPL-2.0-only
import Foundation
import Testing
@testable import GravityCore

// Synthetic opaque records only; no Apple binaries or device payloads are stored in Git.

private func derLength(_ count: Int) -> Data {
    if count < 128 { return Data([UInt8(count)]) }
    var octets: [UInt8] = []
    var remaining = count
    while remaining > 0 { octets.insert(UInt8(remaining & 0xff), at: 0); remaining >>= 8 }
    return Data([UInt8(0x80 | octets.count)] + octets)
}

private func derHighTag(tagClass: UInt8, constructed: Bool, number: UInt32, body: Data) -> Data {
    var octets: [UInt8] = [UInt8(number & 0x7f)]
    var remaining = number >> 7
    while remaining > 0 {
        octets.insert(UInt8(0x80 | (remaining & 0x7f)), at: 0)
        remaining >>= 7
    }
    let first: UInt8 = (tagClass << 6) | (constructed ? 0x20 : 0) | 0x1f
    return Data([first]) + Data(octets) + derLength(body.count) + body
}

private func fourccLEInteger(_ text: String) throws -> Data {
    let raw = Data(text.utf8)
    try require(raw.count == 4, "Expected 4-byte FourCC")
    let value = try raw.uint(0, 4, big: false)
    // Encode as 4-byte unsigned big-endian DER INTEGER matching BWC3.
    var bytes = Data()
    for shift in stride(from: 24, through: 0, by: -8) {
        bytes.append(UInt8(truncatingIfNeeded: value >> shift))
    }
    return der(2, bytes)
}

private func syntheticBWC3(w2cs: Data = Data("synthetic-w2cs".utf8),
                           wfcs: Data = Data("synthetic-wfcs".utf8),
                           btcs: Data = Data("synthetic-btcs".utf8)) throws -> Data {
    let items = try [("W2CS", w2cs), ("WFCS", wfcs), ("BTCS", btcs)].map { name, payload in
        seq([try fourccLEInteger(name), ascii("."), der(4, payload)])
    }
    let spaySet = der(0x31, items.reduce(Data(), +))
    let spay = derHighTag(tagClass: 3, constructed: true, number: 0x53504159, body: spaySet)
    let body = seq([integer(0x33435742), integer(1), spay])
    return seq([ascii("IMG4"), seq([ascii("IM4P"), ascii("BWC3"), ascii("synthetic"), der(4, body)])])
}

private func syntheticBootLayout() -> Data {
    // Nested 2ftb layout directory (word2 = 0x42) describing msww and mswb
    // with 16 KiB-aligned sizes placed past the directory bytes.
    let count = 2
    let tableEnd = CentauriFTAB.headerBytes + count * CentauriFTAB.entryBytes
    var layout = Data()
    let words: [UInt32] = [0, 1, CentauriFTAB.bootLayoutKind, 0, 0, 0, 0, 0]
    for w in words { layout.appendLE(UInt64(w)) }
    layout.append(CentauriFTAB.magic)
    layout.appendLE(UInt64(count))
    layout.appendLE(0)
    // msww at offset tableEnd (need not be page-aligned; size must be 16 KiB-aligned)
    layout.append(Data("msww".utf8))
    layout.appendLE(UInt64(tableEnd))
    layout.appendLE(0x4000)
    layout.appendLE(0)
    // mswb right after msww
    layout.append(Data("mswb".utf8))
    layout.appendLE(UInt64(tableEnd + 0x4000))
    layout.appendLE(0x8000)
    layout.appendLE(0)
    return layout
}

private func syntheticVendorFTAB() -> Data {
    let layout = syntheticBootLayout()
    let dummy = Data("synthetic-opaque-payload".utf8)
    let count = 2
    let tableEnd = CentauriFTAB.headerBytes + count * CentauriFTAB.entryBytes
    var ftab = Data()
    let words: [UInt32] = [0x1a00_1000, 1, 0, 0, 0, 0, 0, 0]
    for w in words { ftab.appendLE(UInt64(w)) }
    ftab.append(CentauriFTAB.magic)
    ftab.appendLE(UInt64(count))
    ftab.appendLE(0)
    ftab.append(Data("rkos".utf8))
    ftab.appendLE(UInt64(tableEnd))
    ftab.appendLE(UInt64(dummy.count))
    ftab.appendLE(0)
    ftab.append(CentauriFTAB.bootLayoutTag)
    ftab.appendLE(UInt64(tableEnd + dummy.count))
    ftab.appendLE(UInt64(layout.count))
    ftab.appendLE(0)
    ftab.append(dummy)
    ftab.append(layout)
    return ftab
}

private func u32Data(_ values: [UInt32]) -> Data {
    var data = Data()
    for v in values { data.appendLE(UInt64(v)) }
    return data
}

private func syntheticCentauriDeviceTree(sku: String = "X0") -> [[String: Any]] {
    var skuInfo = Data(count: 16)
    skuInfo[0] = 1
    let skuBytes = Array(sku.utf8)
    for (i, b) in skuBytes.enumerated() { skuInfo[8 + i] = b }
    return [["IORegistryEntryName": "arm-io", "IORegistryEntryChildren": [[
        "IORegistryEntryName": "centauri",
        "wifi-antenna-sku-info": skuInfo,
        "wifi_power_bo_2g_table": u32Data([0, 1, 0, 1, 0, 1]),
        "wifi_power_bo_2g_temp_threshold": u32Data([65]),
        "wifi_power_bo_5g_table": u32Data([0, 1, 0, 1, 0, 1]),
        "wifi_power_bo_5g_temp_threshold": u32Data([65]),
        "wifi_duty_cycle_table": u32Data([100, 50, 100, 50, 100, 50]),
        "wifi_duty_cycle_temp_threshold": u32Data([85]),
        "wifi_volt_lo_threshold": u32Data([0x4039_999a]),
        "wifi_volt_hi_threshold": u32Data([0x4053_3333])
    ]]]]
}

private func syntheticM5Camera(_ pin: ISPSetfile) -> (ISPSetfile, Data) {
    var data = Data((0..<4).map { UInt8(truncatingIfNeeded: pin.magic >> ((3 - $0) * 8)) })
    data.appendLE(1); data.appendLE(0, bytes: 8); data.appendLE(UInt64(pin.sections))
    for index in 0..<pin.sections {
        let length = index == pin.sections - 1 ? pin.size - data.count - 4 : 6
        data.appendLE(UInt64(length)); data.append(Data(repeating: 0x5a, count: length))
    }
    return (ISPSetfile(board: pin.board, name: pin.name, magic: pin.magic, size: pin.size,
        sections: pin.sections, sha256: data.sha256,
        requiresModuleCalibration: pin.requiresModuleCalibration,
        firmwareNameOverride: pin.firmwareNameOverride), data)
}

private func m5TestProfile(_ original: BoardProfile, firmware: any BoardFirmwareLoading) -> BoardProfile {
    BoardProfile(id: original.id, deviceClass: original.deviceClass, chipID: original.chipID,
        boardIDs: original.boardIDs, minimumMacOS: original.minimumMacOS,
        minimumSystemFirmware: original.minimumSystemFirmware, restore: original.restore,
        firmwareMachine: original.firmwareMachine, firmware: firmware, boot: original.boot,
        storage: original.storage, presentation: original.presentation,
        installationModes: original.installationModes, availability: original.availability,
        acceptsUnscopedImages: original.acceptsUnscopedImages)
}

@Test func m5ProfilesMatchExactHardwareAndAvailability() throws {
    let registry = BoardRegistry.builtIn
    let expected: [(id: String, deviceClass: String, chip: Int64, board: Int64, trackpad: Bool, hasCamera: Bool, standard: Bool)] = [
        ("j813", "j813ap", 0x8142, 0x24, true, true, true),
        ("j815", "j815ap", 0x8142, 0x26, true, false, false),
        ("j873s", "j873sap", 0x6050, 0x02, false, false, false)
    ]
    for item in expected {
        let hw = HardwareIdentity(deviceClass: item.deviceClass, chipID: item.chip, boardID: item.board)
        if !item.standard {
            do {
                _ = try registry.resolve(hw)
                Issue.record("\(item.id) resolved without developer mode")
            } catch let error as BoardSupportError {
                #expect(error.reason == .developerRequired && error.productNumber == item.id)
            }
        }
        let profile = try registry.resolve(hw, developer: !item.standard)
        #expect(profile.id == item.id && profile.firmwareMachine == item.id)
        #expect(profile.availability == (item.standard ? .standard : .developer))
        #expect(profile.presentation.status == (item.standard ? "Alpha" : "Untested"))
        #expect(profile.minimumMacOS == "27.3" && profile.minimumSystemFirmware == "27.3")
        #expect(profile.restore.version == "27.3")
        #expect(!profile.acceptsUnscopedImages)
        let loader = try #require(profile.firmware as? M5Firmware)
        #expect(loader.trackpad == item.trackpad)
        #expect((loader.camera != nil) == item.hasCamera)
        if let camera = loader.camera {
            #expect(camera.board == item.id)
            #expect(camera.firmwareName == "apple/isp/j813-imx958.dat")
        }
        // Wrong chip or board ID must never match.
        #expect(throws: BoardSupportError.self) {
            try registry.resolve(HardwareIdentity(deviceClass: item.deviceClass, chipID: 0x8132, boardID: item.board), developer: true)
        }
        #expect(throws: BoardSupportError.self) {
            try registry.resolve(HardwareIdentity(deviceClass: item.deviceClass, chipID: item.chip, boardID: 0xff), developer: true)
        }
    }
}

@Test func centauriNVRAMMatchesReferenceVectorAndRejectsBadSKUs() throws {
    let nvram = try CentauriNVRAM.makeAntennaNVRAM(sku: "X0")
    // Exact 42-byte layout verified against centauri_nvram.py:
    // magic=0x4e767653, crc32=0xd475f9cd, size=42, size=42, 1, 1, "wsku", 0, 2, 2<<16, "X0".
    #expect(nvram.count == 42)
    #expect(try nvram.uint(0, 4) == 0x4e76_7653)
    #expect(try nvram.uint(4, 4) == 0xd475_f9cd)
    #expect(try nvram.uint(8, 4) == 42)
    #expect(try nvram.uint(12, 4) == 42)
    #expect(try nvram.part(24, 4) == Data("wsku".utf8))
    #expect(try nvram.part(40, 2) == Data("X0".utf8))

    #expect(try CentauriNVRAM.antennaSKU(in: syntheticCentauriDeviceTree(sku: "X0")) == "X0")
    for bad in ["", "123456789", "X\0Y", "ü"] {
        #expect(throws: (any Error).self) { try CentauriNVRAM.makeAntennaNVRAM(sku: bad) }
    }
}

@Test func centauriAPPolicyMatchesReferenceGeometryAndRejectsOutOfRangeValues() throws {
    let props = CentauriAPPolicy.Properties(
        powerBackoff2G: [1, 2, 3, 4, 5, 6], powerBackoff2GTemp: 51,
        powerBackoff5G: [7, 8, 9, 10, 11, 12], powerBackoff5GTemp: 61,
        dutyCycle: [91, 81, 71, 61, 51, 41], dutyCycleTemp: 71,
        voltLow: 0x4000_0000, voltHigh: 0x4080_0000
    )
    let encoded = try CentauriAPPolicy.makeAPPolicy(props, record4: Data("test".utf8))
    #expect(encoded.count == 512)
    #expect(try encoded.part(0, 2) == Data([1, 31]))
    #expect(try encoded.part(2, 7) == Data([1, 2, 3, 4, 5, 6, 51]))
    #expect(try encoded.part(9, 7) == Data([7, 8, 9, 10, 11, 12, 61]))
    #expect(try encoded.part(16, 7) == Data([91, 81, 71, 61, 51, 41, 71]))
    #expect(try encoded.uint(23, 4) == 0x4000_0000)
    #expect(try encoded.uint(27, 4) == 0x4080_0000)
    #expect(try encoded.part(31, 11) == Data([2, 3, 1, 4, 6]) + Data("test".utf8) + Data([255, 2]))
    #expect(try encoded.part(42, 470) == Data(count: 470))

    let dtProps = try CentauriAPPolicy.extractProperties(in: syntheticCentauriDeviceTree())
    #expect(dtProps.powerBackoff2G == [0, 1, 0, 1, 0, 1] && dtProps.powerBackoff2GTemp == 65)
    #expect(dtProps.dutyCycle == [100, 50, 100, 50, 100, 50] && dtProps.dutyCycleTemp == 85)
    #expect(dtProps.voltLow == 0x4039_999a && dtProps.voltHigh == 0x4053_3333)

    #expect(throws: (any Error).self) { try CentauriAPPolicy.makeAPPolicy(props, record4: Data("123".utf8)) }
    #expect(throws: (any Error).self) { try CentauriAPPolicy.extractProperties(in: []) }
}

@Test func centauriCalibrationExtractsBWC3ComponentsInCanonicalOrder() throws {
    let w2 = Data("w2-payload".utf8), wf = Data("wf-payload-extra".utf8), bt = Data("bt".utf8)
    let raw = try syntheticBWC3(w2cs: w2, wfcs: wf, btcs: bt)
    let cal = try CentauriCalibration.extractCalibration(from: raw)
    #expect(try cal.uint(0, 4) == 3)
    #expect(cal.count == 256 + w2.count + wf.count + bt.count)
    let offsets = [256, 256 + w2.count, 256 + w2.count + wf.count]
    let payloads = [w2, wf, bt]
    for i in 0..<3 {
        let desc = 64 * (i + 1)
        #expect(Int(try cal.uint(desc + 8, 4)) == offsets[i])
        #expect(Int(try cal.uint(desc + 12, 4)) == payloads[i].count)
        #expect(try cal.part(offsets[i], payloads[i].count) == payloads[i])
    }
    var damaged = raw; damaged[damaged.count - 1] ^= 0xff
    #expect(throws: (any Error).self) { try CentauriCalibration.extractCalibration(from: Data("not-der".utf8)) }
}

@Test func centauriFTABPreparesShiftsOffsetsAndValidatesPreparedImage() throws {
    let vendor = syntheticVendorFTAB()
    let manifest = Data("synthetic-im4m-manifest".utf8)
    let nvram = try CentauriNVRAM.makeAntennaNVRAM(sku: "X0")
    let cal = try CentauriCalibration.extractCalibration(from: try syntheticBWC3())
    let apb = try CentauriAPPolicy.makeAPPolicy(try CentauriAPPolicy.extractProperties(in: syntheticCentauriDeviceTree()),
                                                record4: CentauriAPPolicy.neutralRecord4)
    let prepared = try CentauriFTAB.prepareImage(vendor: vendor, manifest: manifest,
                                                 nvram: nvram, calibration: cal, apPolicy: apb)
    #expect(prepared.count % 4096 == 0)
    try CentauriFTAB.validatePrepared(prepared)
    let dir = try CentauriFTAB.Directory.parse(prepared)
    #expect(dir.entries.count == 5) // rkos, 2ftb, nvrm, _cal, _apb
    #expect(Int(dir.headerWords[4]) == dir.tableEnd)
    #expect(Int(dir.headerWords[5]) == manifest.count)
    #expect(try prepared.part(dir.tableEnd, manifest.count) == manifest)
    #expect(try dir.opaquePayload(for: Data("nvrm".utf8)) == nvram)
    #expect(try dir.opaquePayload(for: Data("_cal".utf8)) == cal)
    #expect(try dir.opaquePayload(for: Data("_apb".utf8)) == apb)

    // Reject already-prepared images as vendor input.
    #expect(throws: (any Error).self) {
        try CentauriFTAB.prepareImage(vendor: prepared, manifest: manifest,
                                      nvram: nvram, calibration: cal, apPolicy: apb)
    }
}

@Test(arguments: ["j813", "j873s"])
func m5BoardFirmwareArchiveRoundTripsDeterministically(boardID: String) throws {
    let original = try BoardRegistry.builtIn.profile(id: boardID, developer: true)
    var loader = try #require(original.firmware as? M5Firmware)
    let temp = try TemporaryDirectory()
    let root = ProcessInfo.processInfo.environment["GRAVITY_FIRMWARE_COMPAT_FIXTURES"]
        .map { URL(fileURLWithPath: $0).appending(boardID) } ?? temp.url
    let recovery = root.appending("recovery"), raw = root.appending("raw"), source = root.appending("source")
    let fud = raw.appending("fud_firmware"), preboot = root.appending("preboot")
    try mkdir(recovery); try mkdir(source); try mkdir(fud); try mkdir(preboot)
    loader.host = root.appending("macos")
    loader.factory = root.appending("factory")
    loader.prebootRestoreOverride = preboot

    let ftabRel = boardID == "j873s"
        ? "Firmware/t2026macG2/Release/ftab.bin"
        : "Firmware/t2026macG1/Release/ftab.bin"
    try write(syntheticVendorFTAB(), to: fud.appending(ftabRel))
    try write(Data("synthetic-signed-manifest".utf8), to: preboot.appending("centauri/centauri.\(original.deviceClass).im4m"))
    try write(try syntheticBWC3(), to: loader.factory.appending("BWC3-00002026-fixture"))

    if loader.trackpad {
        let commands: [[String: Any]] = [
            ["Type": "Config", "Config": ["Interface Config": [["bInterfaceNumber": 1]]]],
            ["Type": "Binary", "Payload": Data("synthetic-trackpad".utf8), "Address": 4096]
        ]
        let xml = try PropertyListSerialization.data(fromPropertyList: ["C1FD1,4": commands], format: .xml, options: 0)
        let document = try XMLDocument(data: xml), dictionary = try #require(document.rootElement()?.elements(forName: "dict").first)
        try write(seq([ascii("IM4P"), ascii("mtfw"), ascii("synthetic"), der(4, Data(dictionary.xmlString.utf8))]),
                  to: fud.appending(boardID + "/Multitouch.im4p"))
    }
    var fixtureMetadata: [String: Any] = ["synthetic": true]
    if let pin = loader.camera {
        let (fixturePin, cameraData) = syntheticM5Camera(pin)
        loader.camera = fixturePin
        try write(cameraData, to: loader.host.appending("usr/libexec/appleh16camerad"))
        fixtureMetadata["camera_sha256"] = cameraData.sha256
    }

    let hardware = HardwareIdentity(deviceClass: original.deviceClass, chipID: original.chipID, boardID: original.boardIDs!.first!)
    let tree = syntheticCentauriDeviceTree(sku: "X0")
    let profile = m5TestProfile(original, firmware: loader)
    try loader.validateRecovery(FirmwareValidationContext(
        recovery: recovery, hardware: hardware, resources: root, deviceTree: tree,
        fud: fud, hostPrebootRestore: preboot, requireHostAndRestoreInputs: true
    ), events: { _ in })

    let context = FirmwareCollectionContext(
        recovery: recovery, fud: fud, kernel: nil, raw: raw,
        deviceTree: tree, hardware: hardware, resources: root, restore: fud,
        restoreIdentity: [:], hostPrebootRestore: preboot
    )
    let expected = root.appending("expected")
    try FirmwarePipeline.collect(board: profile, hardware: hardware, context: context,
                                 destination: expected, archive: source.appending("all_firmware.tar.gz"),
                                 commands: SystemCommands(), events: { _ in })

    // Remove all live host inputs to prove offline rebuild independence.
    for dir in [loader.host, loader.factory, preboot] where fm.fileExists(atPath: dir.path) {
        try fm.removeItem(at: dir)
    }
    let rebuilt = root.appending("rebuilt")
    try FirmwarePipeline.rebuild(source: source, destination: rebuilt, resources: root, boardID: boardID,
                                 registry: BoardRegistry(profiles: [profile]), developer: true,
                                 commands: SystemCommands(), events: { _ in })
    for name in ["firmware.tar", "firmware.cpio", "manifest.txt"] {
        #expect(try Data(contentsOf: expected.appending(name)) == Data(contentsOf: rebuilt.appending(name)))
    }
    try write(jsonData(fixtureMetadata), to: root.appending("fixture.json"))
    let manifestText = String(decoding: try Data(contentsOf: rebuilt.appending("manifest.txt")), as: UTF8.self)
    #expect(manifestText.contains("FILE apple/centauri/experimental-prepared.ftab SHA256 "))
    #expect(manifestText.contains("apple/tpmtfw-\(boardID).bin") == loader.trackpad)
    #expect(manifestText.contains("apple/isp/j813-imx958.dat") == (loader.camera != nil))
    #expect(!manifestText.contains("asmedia/"))
    #expect(!manifestText.contains("brcm/"))

    if loader.trackpad {
        try fm.moveItem(at: fud.appending(boardID), to: fud.appending("j999"))
        let rejected = try FirmwarePackage(root.appending("rejected"))
        #expect(throws: (any Error).self) { try loader.collect(context, into: rejected, events: { _ in }) }
        try rejected.close()
    }
}

/// Opt-in read-only verification against local macOS 27.3 / M5 Pro host inputs.
/// Never reads or stores Apple payloads in Git; disabled unless env var is set.
@Test(.enabled(if: ProcessInfo.processInfo.environment["GRAVITY_M5_VERIFY_REAL_INPUTS"] == "1"))
func m5RealLocalAndM5ProInputsVerifyByteCompatibility() throws {
    let env = ProcessInfo.processInfo.environment
    // 1. Verify M5 Pro (J873s) Centauri FTAB packer produces byte-identical output
    //    to the known-good prepared FTAB when given matching inputs.
    if let prebootDir = env["GRAVITY_M5PRO_PREBOOT"],
       let knownGoodPath = env["GRAVITY_M5PRO_KNOWN_GOOD_FTAB"] {
        let prebootURL = URL(fileURLWithPath: prebootDir)
        let vendor = try Data(contentsOf: prebootURL.appending("centauri-ftab.bin"))
        let manifest = try Data(contentsOf: prebootURL.appending("centauri.j873sap.im4m"))
        let knownGood = try Data(contentsOf: URL(fileURLWithPath: knownGoodPath))
        let knownDir = try CentauriFTAB.Directory.parse(knownGood)
        let knownCal = try knownDir.opaquePayload(for: Data("_cal".utf8))
        let knownAPB = try knownDir.opaquePayload(for: Data("_apb".utf8))
        let knownRecord4 = try knownAPB.part(36, 4)

        let nvram = try CentauriNVRAM.makeAntennaNVRAM(sku: "X0")
        let policyProps = CentauriAPPolicy.Properties(
            powerBackoff2G: [0, 1, 0, 1, 0, 1], powerBackoff2GTemp: 65,
            powerBackoff5G: [0, 1, 0, 1, 0, 1], powerBackoff5GTemp: 65,
            dutyCycle: [100, 50, 100, 50, 100, 50], dutyCycleTemp: 85,
            voltLow: 0x4039_999a, voltHigh: 0x4053_3333
        )
        let apPolicy = try CentauriAPPolicy.makeAPPolicy(policyProps, record4: knownRecord4)
        let prepared = try CentauriFTAB.prepareImage(vendor: vendor, manifest: manifest,
                                                     nvram: nvram, calibration: knownCal, apPolicy: apPolicy)
        #expect(prepared == knownGood)
    }

    // 2. Verify live local J813 inputs (ioreg, FactoryData BWC3, Preboot ftab/im4m,
    //    J813_Multitouch.im4p, appleh16camerad) collect and rebuild byte-identically.
    if let j813Preboot = env["GRAVITY_J813_PREBOOT_RESTORE"] {
        let prebootURL = URL(fileURLWithPath: j813Preboot)
        let system = try MacSystem(commands: SystemCommands())
        let temp = try TemporaryDirectory()
        let raw = temp.url.appending("raw"), source = temp.url.appending("source")
        let fud = raw.appending("fud_firmware")
        try mkdir(source); try mkdir(fud.appending("j813"))
        try copy(prebootURL.appending("Firmware/J813_Multitouch.im4p"), fud.appending("j813/Multitouch.im4p"))
        var loader = try #require(J813.profile.firmware as? M5Firmware)
        loader.prebootRestoreOverride = prebootURL
        let profile = m5TestProfile(J813.profile, firmware: loader)
        try loader.validateRecovery(FirmwareValidationContext(
            recovery: temp.url, hardware: system.hardware, resources: temp.url,
            deviceTree: system.tree, fud: fud, hostPrebootRestore: prebootURL,
            requireHostAndRestoreInputs: true
        ), events: { _ in })
        let context = FirmwareCollectionContext(
            recovery: temp.url, fud: fud, kernel: nil, raw: raw,
            deviceTree: system.tree, hardware: system.hardware, resources: temp.url,
            restore: prebootURL, restoreIdentity: [:], hostPrebootRestore: prebootURL
        )
        let expected = temp.url.appending("expected"), rebuilt = temp.url.appending("rebuilt")
        try FirmwarePipeline.collect(board: profile, hardware: system.hardware, context: context,
                                     destination: expected, archive: source.appending("all_firmware.tar.gz"),
                                     commands: SystemCommands(), events: { _ in })
        try FirmwarePipeline.rebuild(source: source, destination: rebuilt, resources: temp.url,
                                     boardID: "j813", registry: BoardRegistry(profiles: [profile]),
                                     developer: true, commands: SystemCommands(), events: { _ in })
        for name in ["firmware.tar", "firmware.cpio", "manifest.txt"] {
            #expect(try Data(contentsOf: expected.appending(name)) == Data(contentsOf: rebuilt.appending(name)))
        }
    }
}
