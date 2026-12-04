// SPDX-License-Identifier: GPL-2.0-only
import Foundation
import Testing
@testable import GravityCore

private let j700Hardware = HardwareIdentity(deviceClass: "j700ap", chipID: 0x8140, boardID: 0x64)
private let devHardware = HardwareIdentity(deviceClass: "j998ap", chipID: 0x8140, boardID: 0x65)
private let devProfile = BoardProfile(
    id: "j998", deviceClass: "j998ap", chipID: 0x8140, boardIDs: [0x65],
    minimumMacOS: "26.6", minimumSystemFirmware: "26.6.2", restore: QualifiedRestore.v26_6_2,
    firmwareMachine: "j700", firmware: J700Firmware(),
    presentation: BoardPresentation(symbol: "laptopcomputer", status: "Experimental",
        notes: "Synthetic developer-gated test board.",
        powerButtonHelp: "Hold the power button.", postInstallNote: "Test only."),
    availability: .developer)

private func registryWithDeveloperBoard() throws -> BoardRegistry {
    try BoardRegistry(profiles: BoardRegistry.builtIn.profiles + [devProfile], legacyProfileID: "j773g")
}

private struct HardwareProbe: CommandRunning {
    let hardware: HardwareIdentity
    func run(_ executable: String, _ arguments: [String], input: Data?) throws -> Data {
        try require(executable == "/usr/sbin/ioreg" && arguments == ["-alp", "IODeviceTree"], "Board preflight performed an unexpected operation")
        var chip = Data(), board = Data(); chip.appendLE(UInt64(hardware.chipID)); board.appendLE(UInt64(hardware.boardID))
        return try PropertyListSerialization.data(fromPropertyList: [["IORegistryEntryChildren": [
            ["IOObjectClass": "IOPlatformExpertDevice", "compatible": Data((hardware.deviceClass + "\0").utf8),
             "IORegistryEntryChildren": [["IORegistryEntryName": "chosen", "chip-id": chip, "board-id": board]]]
        ]]], format: .xml, options: 0)
    }
}

@Test func boardsAreGatedInTheSharedRegistryAndUseOnlyProductNumbers() throws {
    let builtInStandard = BoardRegistry.builtIn.availableProfiles().map(\.id).sorted()
    #expect(builtInStandard.contains("j773g") && builtInStandard.contains("j700"))
    let j700 = try BoardRegistry.builtIn.resolve(j700Hardware)
    #expect(j700.presentation.productNumber == "j700")
    let j700Data = try JSONEncoder().encode(j700.presentation), j700JSON = try dict(JSONSerialization.jsonObject(with: j700Data))
    #expect(string(j700JSON["productNumber"]) == "j700" && j700JSON["name"] == nil)

    let registry = try registryWithDeveloperBoard()
    let standard = registry.availableProfiles().map(\.id).sorted()
    #expect(standard.contains("j773g") && standard.contains("j700") && !standard.contains("j998"))
    #expect(Set(registry.availableProfiles(developer: true).map(\.id)).isSuperset(of: standard + ["j998"]))
    do { _ = try registry.resolve(devHardware); Issue.record("Developer board was available without developer mode") }
    catch let error as BoardSupportError {
        #expect(error.reason == .developerRequired && error.productNumber == "j998")
        #expect(error.hardware == devHardware && error.supportedBoards == standard)
    }
    #expect(throws: BoardSupportError.self) { try registry.profile(id: "j998") }
    #expect(throws: BoardSupportError.self) { try registry.savedProfile(id: "j998", hardware: devHardware) }
    let board = try registry.resolve(devHardware, developer: true)
    #expect(board.presentation.productNumber == board.id)
    let data = try JSONEncoder().encode(board.presentation), json = try dict(JSONSerialization.jsonObject(with: data))
    #expect(string(json["productNumber"]) == "j998" && json["name"] == nil)
}

@Test func developerModeNeverAcceptsUnregisteredOrMismatchedHardware() throws {
    let registry = try registryWithDeveloperBoard()
    for hardware in [HardwareIdentity(deviceClass: "j999ap", chipID: 0x8140, boardID: 0x64),
                     HardwareIdentity(deviceClass: "j700ap", chipID: 0x8132, boardID: 0x64),
                     HardwareIdentity(deviceClass: "j700ap", chipID: 0x8140, boardID: 1)] {
        for developer in [false, true] {
            do { _ = try registry.resolve(hardware, developer: developer); Issue.record("Unknown hardware was accepted") }
            catch let error as BoardSupportError {
                #expect(error.reason == .unsupported && error.productNumber == hardware.productNumber)
                #expect(error.hardware == hardware && !error.supportedBoards.isEmpty)
                #expect(developer || !error.supportedBoards.contains("j998"))
            }
        }
    }
}

@Test func boardPreflightRejectsUnsupportedHardwareWithoutAuthorizationOrDiskAccess() async throws {
    let registry = try registryWithDeveloperBoard()
    let config = EngineConfiguration(resourceDirectory: URL(fileURLWithPath: "/unused")), unknown = HardwareIdentity(deviceClass: "j999ap", chipID: 0x8140, boardID: 0x64)
    let engine = InstallerEngine(configuration: config, commands: HardwareProbe(hardware: unknown), boards: registry)
    do { _ = try await engine.checkBoardSupport(); Issue.record("Unknown board passed preflight") }
    catch let error as BoardSupportError {
        #expect(error.reason == .unsupported && error.productNumber == "j999")
        #expect(try JSONDecoder().decode(BoardSupportError.self, from: JSONEncoder().encode(error)).reason == .unsupported)
    }
    let gated = InstallerEngine(configuration: config, commands: HardwareProbe(hardware: devHardware), boards: registry)
    do { _ = try await gated.checkBoardSupport(); Issue.record("Gated board passed preflight") }
    catch let error as BoardSupportError { #expect(error.reason == .developerRequired) }
    var developerConfig = config; developerConfig.developer = true
    let unchecked = InstallerEngine(configuration: developerConfig, commands: HardwareProbe(hardware: devHardware), boards: registry)
    await #expect(throws: BoardSupportError.self) { try await unchecked.checkBoardSupport() }
    developerConfig.developerOptions.allowUnsupportedMacs = true
    let developer = InstallerEngine(configuration: developerConfig, commands: HardwareProbe(hardware: devHardware), boards: registry)
    #expect(try await developer.checkBoardSupport().productNumber == "j998")
}

@Test func recoveryPreservesExplicitDeveloperChoiceAndRejectsMissingChoice() throws {
    let registry = try registryWithDeveloperBoard()
    let temp = try TemporaryDirectory(), config = try stage2Fixture(temp)
    var record = try JSONDecoder().decode(Stage2Record.self, from: Data(contentsOf: config))
    record.boardProfileID = "j998"; record.hardware = devHardware
    try write(JSONEncoder().encode(record), to: config)
    #expect(throws: BoardSupportError.self) { try Stage2Context(config, boards: registry) }
    #expect(try Stage2Context(config, boards: registry, developer: true).board.id == "j998")
    record.developerMode = true; try write(JSONEncoder().encode(record), to: config)
    #expect(try Stage2Context(config, boards: registry).board.id == "j998")
    record.hardware = HardwareIdentity(deviceClass: "j773gap", chipID: 0x8132, boardID: 1)
    try write(JSONEncoder().encode(record), to: config)
    #expect(throws: (any Error).self) { try Stage2Context(config, boards: registry) }
}

@Test func firmwareRebuildCannotBypassDeveloperGateThroughSavedMetadata() async throws {
    let registry = try registryWithDeveloperBoard()
    let temp = try TemporaryDirectory(), source = temp.url.appending("source"), raw = temp.url.appending("raw"), destination = temp.url.appending("result")
    try mkdir(source)
    try write(JSONEncoder().encode(FirmwareArchiveInfo(version: 1, boardProfileID: "j998", hardware: devHardware)), to: raw.appending(FirmwareArchive.metadataName))
    _ = try SystemCommands().run("/usr/bin/tar", ["-czf", source.appending("all_firmware.tar.gz").path, "-C", raw.path, "."], input: nil)
    let engine = InstallerEngine(configuration: EngineConfiguration(resourceDirectory: temp.url, demo: true), boards: registry)
    do { try await engine.rebuildFirmware(source: source, destination: destination); Issue.record("Saved board metadata bypassed developer mode") }
    catch let error as BoardSupportError { #expect(error.reason == .developerRequired) }
    #expect(!fm.fileExists(atPath: destination.path))
}
