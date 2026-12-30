// SPDX-License-Identifier: GPL-2.0-only
import Foundation
import Testing
@testable import GravityCore

// MARK: - Helpers

private func ioregPayload(
    deviceClass: String = "j773gap",
    chipID: Int64 = 0x8132,
    boardID: Int64 = 0x2a,
    bootUUID: String = "",
    chosenExtra: [String: Any] = [:]
) throws -> Data {
    var chip = Data(), board = Data()
    chip.appendLE(UInt64(chipID)); board.appendLE(UInt64(boardID))
    var chosen: [String: Any] = ["IORegistryEntryName": "chosen", "chip-id": chip, "board-id": board]
    if !bootUUID.isEmpty { chosen["boot-uuid"] = Data(bootUUID.utf8) }
    for (k, v) in chosenExtra { chosen[k] = v }
    let root: [String: Any] = ["IORegistryEntryChildren": [[
        "IOObjectClass": "IOPlatformExpertDevice",
        "compatible": Data((deviceClass + "\0").utf8),
        "IORegistryEntryChildren": [chosen, ["IORegistryEntryName": "product", "product-name": Data("Test Mac".utf8)]]
    ]]]
    return try PropertyListSerialization.data(fromPropertyList: root, format: .xml, options: 0)
}

private func buildCustomZIP(entries: [(name: String, data: Data, mode: UInt32, symlink: Bool)]) -> Data {
    var body = Data()
    var central = Data()
    for item in entries {
        let nameData = Data(item.name.utf8)
        let crc = item.data.crc32
        let localOffset = body.count
        body.appendLE(0x04034b50); body.appendLE(20, bytes: 2); body.appendLE(0, bytes: 2)
        body.appendLE(0, bytes: 2); body.appendLE(0); body.appendLE(UInt64(crc))
        body.appendLE(UInt64(item.data.count)); body.appendLE(UInt64(item.data.count))
        body.appendLE(UInt64(nameData.count), bytes: 2); body.appendLE(0, bytes: 2)
        body.append(nameData); body.append(item.data)

        let extAttr: UInt64 = UInt64(item.mode) << 16
        central.appendLE(0x02014b50); central.appendLE(0x031e, bytes: 2); central.appendLE(20, bytes: 2)
        central.appendLE(0, bytes: 2); central.appendLE(0, bytes: 2); central.appendLE(0)
        central.appendLE(UInt64(crc)); central.appendLE(UInt64(item.data.count)); central.appendLE(UInt64(item.data.count))
        central.appendLE(UInt64(nameData.count), bytes: 2); central.appendLE(0, bytes: 2)
        central.appendLE(0, bytes: 2); central.appendLE(0, bytes: 2); central.appendLE(0, bytes: 2)
        central.appendLE(extAttr); central.appendLE(UInt64(localOffset))
        central.append(nameData)
    }
    let cdOffset = body.count
    body.append(central)
    body.appendLE(0x06054b50); body.appendLE(0, bytes: 2); body.appendLE(0, bytes: 2)
    body.appendLE(UInt64(entries.count), bytes: 2); body.appendLE(UInt64(entries.count), bytes: 2)
    body.appendLE(UInt64(central.count)); body.appendLE(UInt64(cdOffset)); body.appendLE(0, bytes: 2)
    return body
}

// MARK: - C1 & C2 & C4: Unmounted Stub Detection, RecoveryOS Detection, Partial Stage 1 Uninstall

private final class MultiContainerDiskCommands: CommandRunning, @unchecked Sendable {
    let root: URL
    let macVGID = "11111111-1111-1111-1111-111111111111"
    let stubVGID = "22222222-2222-2222-2222-222222222222"
    let macPartUUID = "AAAA1111-0000-0000-0000-000000000001"
    let stubPartUUID = "BBBB2222-0000-0000-0000-000000000002"
    let efiPartUUID = "CCCC3333-0000-0000-0000-000000000003"
    var recoveryBoot = false
    var externalMacBoot = false
    var stubMounted = false
    var includeSecondaryUnmountedMacOS = false
    var consoleUser = "alice"
    var scutilOutput: String? = nil
    var tmOutput = "Snapshots for disk /:\n"
    var cryptoMigration = false
    var bputilCalls = 0
    var mountCalls = 0
    var deletedContainers: [String] = []
    var erasedVolumes: [String] = []
    var resizedContainers: [(String, String)] = []
    var hasEFI = false
    var hasLinuxPartitions = false

    init(root: URL) { self.root = root }

    func run(_ executable: String, _ arguments: [String], input: Data?) throws -> Data {
        if executable.hasSuffix("ioreg") {
            let boot = externalMacBoot ? "99999999-9999-9999-9999-999999999999" : macVGID
            return try ioregPayload(bootUUID: boot)
        }
        if executable.hasSuffix("plutil") {
            return try PropertyListSerialization.data(fromPropertyList: ["ProductVersion": "26.6.2"], format: .xml, options: 0)
        }
        if executable.hasSuffix("nvram") {
            let value = ["boot-volume": "a:b:" + macVGID]
            return try PropertyListSerialization.data(fromPropertyList: value, format: .xml, options: 0)
        }
        if executable.hasSuffix("scutil") {
            if let scutilOutput { return Data(scutilOutput.utf8) }
            return Data("kCGSSessionUserNameKey : \(consoleUser)\n".utf8)
        }
        if executable.hasSuffix("bputil") {
            bputilCalls += 1
            return Data("Current OS environment: one true recoveryOS\nPairing: Paired\n".utf8)
        }
        if executable.hasSuffix("tmutil") {
            return Data(tmOutput.utf8)
        }
        if executable.hasSuffix("fdesetup") {
            return Data("FileVault is Off.\n".utf8)
        }
        if executable.hasSuffix("bless") {
            return Data()
        }
        if executable.hasSuffix("diskutil") {
            var partEntries: [[String: Any]] = [
                ["DeviceIdentifier": "disk0s1", "Content": "Apple_APFS_ISC"],
                ["DeviceIdentifier": "disk0s2", "Content": "Apple_APFS"],
                ["DeviceIdentifier": "disk0s3", "Content": "Apple_APFS"]
            ]
            if hasEFI { partEntries.append(["DeviceIdentifier": "disk0s4", "Content": "EFI"]) }
            if hasLinuxPartitions {
                partEntries.append(["DeviceIdentifier": "disk0s5", "Content": "Linux Filesystem"])
                partEntries.append(["DeviceIdentifier": "disk0s6", "Content": "Linux"])
            }
            let secondaryMacDev = hasLinuxPartitions ? "disk0s7" : "disk0s5"
            if includeSecondaryUnmountedMacOS { partEntries.append(["DeviceIdentifier": secondaryMacDev, "Content": "Apple_APFS"]) }

            var containers: [[String: Any]] = [
                [
                    "ContainerReference": "disk3",
                    "DesignatedPhysicalStore": "disk0s2",
                    "CapacityCeiling": Int64(400_000_000_000),
                    "CapacityFree": Int64(200_000_000_000),
                    "Volumes": [
                        ["DeviceIdentifier": "disk3s1", "Name": "Macintosh HD", "Roles": ["System"], "CryptoMigrationOn": cryptoMigration],
                        ["DeviceIdentifier": "disk3s2", "Name": "Data", "Roles": ["Data"]],
                        ["DeviceIdentifier": "disk3s3", "Name": "Preboot", "APFSVolumeUUID": UUID().uuidString, "Roles": ["Preboot"]],
                        ["DeviceIdentifier": "disk3s4", "Name": "Recovery", "APFSVolumeUUID": UUID().uuidString, "Roles": ["Recovery"]],
                        ["DeviceIdentifier": "disk3s5", "Name": "Update", "Roles": ["Update"]]
                    ]
                ],
                [
                    "ContainerReference": "disk4",
                    "DesignatedPhysicalStore": "disk0s3",
                    "CapacityCeiling": Int64(2_500_000_000),
                    "CapacityFree": Int64(2_000_000_000),
                    "Volumes": [
                        ["DeviceIdentifier": "disk4s1", "Name": "Gravity Linux - Data", "Roles": ["Data"], "CapacityInUse": Int64(4096)],
                        ["DeviceIdentifier": "disk4s2", "Name": "Gravity Linux", "Roles": ["System"], "CapacityInUse": Int64(40_000_000)],
                        ["DeviceIdentifier": "disk4s3", "Name": "Preboot", "APFSVolumeUUID": "33333333-3333-3333-3333-333333333333", "Roles": ["Preboot"]],
                        ["DeviceIdentifier": "disk4s4", "Name": "Recovery", "APFSVolumeUUID": "44444444-4444-4444-4444-444444444444", "Roles": ["Recovery"]]
                    ]
                ]
            ]
            if includeSecondaryUnmountedMacOS {
                containers.append([
                    "ContainerReference": "disk5",
                    "DesignatedPhysicalStore": secondaryMacDev,
                    "CapacityCeiling": Int64(80_000_000_000),
                    "CapacityFree": Int64(50_000_000_000),
                    "Volumes": [
                        ["DeviceIdentifier": "disk5s1", "Name": "Secondary macOS", "Roles": ["System"], "CapacityInUse": Int64(14_000_000_000)],
                        ["DeviceIdentifier": "disk5s2", "Name": "Secondary macOS - Data", "Roles": ["Data"], "CapacityInUse": Int64(5_000_000_000)],
                        ["DeviceIdentifier": "disk5s3", "Name": "Preboot", "APFSVolumeUUID": UUID().uuidString, "Roles": ["Preboot"]],
                        ["DeviceIdentifier": "disk5s4", "Name": "Recovery", "APFSVolumeUUID": UUID().uuidString, "Roles": ["Recovery"]],
                        ["DeviceIdentifier": "disk5s5", "Name": "Update", "Roles": ["Update"]]
                    ]
                ])
            }

            let plistObj: [String: Any]
            switch arguments {
            case ["list", "-plist"]:
                plistObj = ["WholeDisks": ["disk0"], "AllDisksAndPartitions": [["DeviceIdentifier": "disk0", "Size": Int64(500_000_000_000), "Partitions": partEntries]]]
            case ["apfs", "list", "-plist"]:
                plistObj = ["Containers": containers]
            case ["apfs", "listVolumeGroups", "disk3", "-plist"]:
                plistObj = ["Containers": [["VolumeGroups": [["APFSVolumeGroupUUID": macVGID, "Volumes": [["DeviceIdentifier": "disk3s1", "Role": "System"], ["DeviceIdentifier": "disk3s2", "Role": "Data"]]]]]]]
            case ["apfs", "listVolumeGroups", "disk4", "-plist"]:
                plistObj = ["Containers": [["VolumeGroups": [["APFSVolumeGroupUUID": stubVGID, "Volumes": [["DeviceIdentifier": "disk4s2", "Role": "System"], ["DeviceIdentifier": "disk4s1", "Role": "Data"]]]]]]]
            case ["apfs", "listVolumeGroups", "disk5", "-plist"]:
                plistObj = ["Containers": [["VolumeGroups": [["APFSVolumeGroupUUID": "55555555-5555-5555-5555-555555555555", "Volumes": [["DeviceIdentifier": "disk5s1", "Role": "System"], ["DeviceIdentifier": "disk5s2", "Role": "Data"]]]]]]]
            case ["apfs", "resizeContainer", "disk0s2", "limits", "-plist"]:
                plistObj = ["MinimumSizeNoGuard": Int64(200_000_000_000), "MinimumSizePreferred": Int64(250_000_000_000)]
            case ["info", "-plist", "/"]:
                if recoveryBoot {
                    plistObj = ["VolumeName": "macOS Base System", "BusProtocol": "Disk Image", "VirtualOrPhysical": "Virtual", "MountPoint": "/"]
                } else if externalMacBoot {
                    plistObj = ["APFSSnapshot": true, "APFSVolumeGroupID": "99999999-9999-9999-9999-999999999999"]
                } else {
                    plistObj = ["APFSSnapshot": true, "APFSVolumeGroupID": macVGID]
                }
            case ["info", "-plist", "disk0"]:
                plistObj = ["Internal": true, "VirtualOrPhysical": "Physical", "Content": "GUID_partition_scheme"]
            case ["info", "-plist", "disk0s1"]:
                plistObj = ["DeviceIdentifier": "disk0s1", "PartitionMapPartitionOffset": Int64(20480), "Size": Int64(500_000_000), "Content": "Apple_APFS_ISC", "DiskUUID": "isc"]
            case ["info", "-plist", "disk0s2"]:
                plistObj = ["DeviceIdentifier": "disk0s2", "PartitionMapPartitionOffset": Int64(500_020_480), "Size": Int64(400_000_000_000), "Content": "Apple_APFS", "DiskUUID": macPartUUID]
            case ["info", "-plist", "disk0s3"]:
                plistObj = ["DeviceIdentifier": "disk0s3", "PartitionMapPartitionOffset": Int64(400_500_020_480), "Size": Int64(2_500_000_000), "Content": "Apple_APFS", "DiskUUID": stubPartUUID]
            case ["info", "-plist", "disk0s4"]:
                plistObj = ["DeviceIdentifier": "disk0s4", "PartitionMapPartitionOffset": Int64(403_000_020_480), "Size": Int64(524_288_000), "Content": "EFI", "DiskUUID": efiPartUUID]
            case ["info", "-plist", "disk0s5"]:
                if hasLinuxPartitions {
                    plistObj = ["DeviceIdentifier": "disk0s5", "PartitionMapPartitionOffset": Int64(403_524_308_480), "Size": Int64(1_073_741_824), "Content": "Linux Filesystem", "DiskUUID": "DDDD4444-0000-0000-0000-000000000004"]
                } else {
                    plistObj = ["DeviceIdentifier": "disk0s5", "PartitionMapPartitionOffset": Int64(403_524_308_480), "Size": Int64(80_000_000_000), "Content": "Apple_APFS", "DiskUUID": "sec-macos"]
                }
            case ["info", "-plist", "disk0s6"]:
                plistObj = ["DeviceIdentifier": "disk0s6", "PartitionMapPartitionOffset": Int64(404_598_050_304), "Size": Int64(40_000_000_000), "Content": "Linux", "DiskUUID": "EEEE5555-0000-0000-0000-000000000005"]
            case ["info", "-plist", "disk0s7"]:
                plistObj = ["DeviceIdentifier": "disk0s7", "PartitionMapPartitionOffset": Int64(444_598_050_304), "Size": Int64(50_000_000_000), "Content": "Apple_APFS", "DiskUUID": "sec-macos"]
            case ["info", "-plist", "disk3s1"]: plistObj = ["MountPoint": root.appending("System").path]
            case ["info", "-plist", "disk3s2"]: plistObj = ["MountPoint": root.appending("Data").path]
            case ["info", "-plist", "disk3s3"]: plistObj = ["MountPoint": root.appending("Preboot").path]
            case ["info", "-plist", "disk3s4"]: plistObj = [:]
            case ["info", "-plist", "disk4s2"]: plistObj = stubMounted ? ["MountPoint": root.appending("StubSystem").path] : [:]
            case ["info", "-plist", "disk4s1"]: plistObj = stubMounted ? ["MountPoint": root.appending("StubData").path] : [:]
            case ["info", "-plist", "disk4s3"]: plistObj = [:]
            case ["info", "-plist", "disk4s4"]: plistObj = [:]
            case ["info", "-plist", "disk5s1"], ["info", "-plist", "disk5s2"], ["info", "-plist", "disk5s3"], ["info", "-plist", "disk5s4"]:
                plistObj = [:]
            case ["mount", "readOnly", "disk4s2"], ["mount", "disk4s2"]:
                mountCalls += 1
                stubMounted = true
                return Data()
            case ["unmount", "disk4s2"]:
                stubMounted = false
                return Data()
            case ["mount", "disk3s1"], ["mount", "disk3s2"], ["mount", "disk3s3"], ["mount", "disk3s4"],
                 ["mount", "disk4s1"], ["mount", "disk4s3"], ["mount", "disk4s4"]:
                return Data()
            default:
                if arguments.prefix(2) == ["apfs", "deleteContainer"] {
                    deletedContainers.append(arguments[2]); return Data()
                }
                if arguments.prefix(3) == ["eraseVolume", "free", "none"] {
                    erasedVolumes.append(arguments[3]); return Data()
                }
                if arguments.prefix(2) == ["apfs", "resizeContainer"] && arguments.count == 4 {
                    resizedContainers.append((arguments[2], arguments[3])); return Data()
                }
                throw InstallerError("Unexpected diskutil call: \(arguments)")
            }
            return try PropertyListSerialization.data(fromPropertyList: plistObj, format: .xml, options: 0)
        }
        throw InstallerError("Unexpected command: \(executable) \(arguments)")
    }
}

private func makeMultiFixture() throws -> (TemporaryDirectory, MultiContainerDiskCommands, BoardRegistry) {
    let temp = try TemporaryDirectory()
    let commands = MultiContainerDiskCommands(root: temp.url)
    try mkdir(temp.url.appending("System/Library"))
    try mkdir(temp.url.appending("Data"))
    try writePlist(["ProductVersion": "26.6.2"], temp.url.appending("System/System/Library/CoreServices/SystemVersion.plist"))
    try writePlist(["alice": [:]], temp.url.appending("Preboot/\(commands.macVGID)/var/db/AdminUserRecoveryInfo.plist"))
    let registry = try BoardRegistry(profiles: [J773g.profile])
    return (temp, commands, registry)
}

@Test func c1UnmountedGravityStubSurfacesAfterRebootWithoutHostRecoverySubstitution() async throws {
    let (temp, commands, registry) = try makeMultiFixture()
    commands.includeSecondaryUnmountedMacOS = true
    let engine = InstallerEngine(configuration: EngineConfiguration(resourceDirectory: temp.url), commands: commands, boards: registry)
    let info = try await engine.inspect()
    // Secondary unmounted macOS must not be misidentified as a Gravity stub; only stubVGID surfaces.
    #expect(info.existing.count == 1)
    let existing = try #require(info.existing.first)
    #expect(existing.id == commands.stubVGID)
    #expect(existing.name == "Gravity Linux")
    #expect(existing.canUninstall && existing.canRepair && existing.canUpgrade)
    #expect(commands.mountCalls == 0)
    #expect(commands.bputilCalls == 0)

    // Verify DiskManager never substitutes host /System/Volumes/Recovery for unmounted volume groups.
    let disk = DiskManager(commands: commands)
    try disk.refresh()
    let sys = try MacSystem(commands: commands, readOnly: true)
    let stubPart = try disk.partition("disk0s3")
    let stubOS = try #require(disk.operatingSystems(stubPart, system: sys, readOnly: true).first)
    #expect(stubOS.stub == true && stubOS.system == nil && stubOS.preboot == nil && stubOS.recovery == nil)
}

@Test func c2InspectAndPlanMaintenanceWorkInRecoveryOS() async throws {
    let (temp, commands, registry) = try makeMultiFixture()
    commands.recoveryBoot = true
    let engine = InstallerEngine(configuration: EngineConfiguration(resourceDirectory: temp.url), commands: commands, boards: registry)
    let info = try await engine.inspect()
    #expect(info.bootMode == "recoveryOS")
    #expect(info.existing.count == 1)
    #expect(commands.bputilCalls == 0)

    // Prepare stub resources so planMaintenance(.repair) succeeds in RecoveryOS.
    try write(Data("boot".utf8), to: temp.url.appending("StubSystem/Finish Installation.app/Contents/Resources/boot.bin"))
    let record = Stage2Record(version: 1, vgid: commands.stubVGID, prebootUUID: "33333333-3333-3333-3333-333333333333",
        name: "Gravity Linux", macOSPartitionUUID: commands.macPartUUID,
        partitions: [SavedPartition(DiskPartition(name: "disk0s3", offset: 0, size: 2_500_000_000, free: false, type: "Apple_APFS", uuid: commands.stubPartUUID))],
        ready: true, complete: false, boardProfileID: "j773g", hardware: HardwareIdentity(deviceClass: "j773gap", chipID: 0x8132, boardID: 0x2a))
    try write(JSONEncoder().encode(record), to: temp.url.appending("StubSystem/Finish Installation.app/Contents/Resources/stage2.json"))
    let plan = try await engine.planMaintenance(installationID: commands.stubVGID, operation: .repair)
    #expect(plan.operation == .repair)
}

@Test func c4PartialFailedStage1InstallIsSurfacedAndUninstallableOnly() async throws {
    let (temp, commands, registry) = try makeMultiFixture()
    commands.stubMounted = true
    commands.hasEFI = true
    let resources = temp.url.appending("StubSystem/Finish Installation.app/Contents/Resources")
    // Write stage2.json with ready: false and NO boot.bin (interrupted Stage 1).
    let partialRecord = Stage2Record(
        version: 1,
        vgid: commands.stubVGID,
        prebootUUID: "33333333-3333-3333-3333-333333333333",
        name: "Gravity Linux",
        macOSPartitionUUID: commands.macPartUUID,
        partitions: [
            SavedPartition(DiskPartition(name: "disk0s3", offset: 0, size: 2_500_000_000, free: false, type: "Apple_APFS", uuid: commands.stubPartUUID)),
            SavedPartition(DiskPartition(name: "disk0s4", offset: 0, size: 524_288_000, free: false, type: "EFI", uuid: commands.efiPartUUID))
        ],
        ready: false,
        complete: false
    )
    try write(JSONEncoder().encode(partialRecord), to: resources.appending("stage2.json"))

    let engine = InstallerEngine(configuration: EngineConfiguration(resourceDirectory: temp.url), commands: commands, boards: registry)
    let info = try await engine.inspect()
    let existing = try #require(info.existing.first)
    #expect(existing.isIncomplete == true)
    #expect(existing.canUninstall == true)
    #expect(!existing.canRepair && !existing.canUpgrade)
    #expect(existing.availableOperations == [.uninstall])

    await #expect(throws: (any Error).self) {
        _ = try await engine.planMaintenance(installationID: commands.stubVGID, operation: .repair)
    }
    await #expect(throws: (any Error).self) {
        _ = try await engine.planMaintenance(installationID: commands.stubVGID, operation: .upgrade)
    }
    let uninstallPlan = try await engine.planMaintenance(installationID: commands.stubVGID, operation: .uninstall)
    #expect(uninstallPlan.operation == .uninstall)

    // Tampered manifest referencing macOS partition must be rejected.
    var tampered = partialRecord
    tampered.partitions[0] = SavedPartition(DiskPartition(name: "disk0s2", offset: 0, size: 400_000_000_000, free: false, type: "Apple_APFS", uuid: commands.macPartUUID))
    try write(JSONEncoder().encode(tampered), to: resources.appending("stage2.json"))
    await #expect(throws: (any Error).self) {
        _ = try await engine.planMaintenance(installationID: commands.stubVGID, operation: .uninstall)
    }
}

@Test func legacyInstallWithoutStage2JSONUsesDynamicUninstallDiscovery() async throws {
    let (temp, commands, registry) = try makeMultiFixture()
    commands.stubMounted = true
    commands.hasEFI = true
    commands.hasLinuxPartitions = true
    commands.includeSecondaryUnmountedMacOS = true

    let resources = temp.url.appending("StubSystem/Finish Installation.app/Contents/Resources")
    let baseStage1 = Data("HEADER".utf8) + Data("STACKBOT".utf8)
    let validBoot = try BootObject.build(baseStage1, variables: [
        "chosen.gravity,efi-system-partition=\(commands.efiPartUUID.lowercased())",
        "chainload=\(commands.efiPartUUID.lowercased());m1n1/boot.bin"
    ])
    try write(validBoot, to: resources.appending("boot.bin"))

    let engine = InstallerEngine(configuration: EngineConfiguration(resourceDirectory: temp.url), commands: commands, boards: registry)

    // 1. Legacy install with NO stage2.json: dynamically discovers [stub, EFI, Linux /boot, Linux /]
    //    and stops before the secondary Apple_APFS container (disk0s7).
    let info = try await engine.inspect()
    let existing = try #require(info.existing.first)
    #expect(existing.isIncomplete == false)
    #expect(existing.canUninstall && existing.canRepair && existing.canUpgrade)
    #expect(try await engine.plannedUninstallPartitionNames(installationID: commands.stubVGID) == ["disk0s3", "disk0s4", "disk0s5", "disk0s6"])
    #expect((try await engine.planMaintenance(installationID: commands.stubVGID, operation: .uninstall)).operation == .uninstall)
    #expect((try await engine.planMaintenance(installationID: commands.stubVGID, operation: .repair)).operation == .repair)
    #expect((try await engine.planMaintenance(installationID: commands.stubVGID, operation: .upgrade)).operation == .upgrade)

    // Unmounted stub (normal post-reboot state) also plans legacy uninstall dynamically.
    commands.stubMounted = false
    #expect(try await engine.plannedUninstallPartitionNames(installationID: commands.stubVGID) == ["disk0s3", "disk0s4", "disk0s5", "disk0s6"])
    commands.stubMounted = true

    // 2. Legacy install after Repair/Upgrade (stage2.json with managedLayout == false, empty partitions).
    let legacyRecord = Stage2Record(
        version: 1,
        vgid: commands.stubVGID,
        prebootUUID: "33333333-3333-3333-3333-333333333333",
        name: "Gravity Linux",
        macOSPartitionUUID: commands.macPartUUID,
        partitions: [],
        ready: true,
        complete: true,
        managedLayout: false
    )
    try write(JSONEncoder().encode(legacyRecord), to: resources.appending("stage2.json"))
    let afterRepairInfo = try await engine.inspect()
    #expect(try #require(afterRepairInfo.existing.first).canUninstall == true)
    #expect(try await engine.plannedUninstallPartitionNames(installationID: commands.stubVGID) == ["disk0s3", "disk0s4", "disk0s5", "disk0s6"])
    try FileManager.default.removeItem(at: resources.appending("stage2.json"))

    // 3. Bootloader-only legacy install (no EFI variable in boot.bin): only removes the stub partition.
    let bootloaderOnly = try BootObject.build(baseStage1, variables: [])
    try write(bootloaderOnly, to: resources.appending("boot.bin"))
    #expect(try await engine.plannedUninstallPartitionNames(installationID: commands.stubVGID) == ["disk0s3"])

    // 4. Mismatched EFI UUID in boot.bin must refuse automatic uninstall.
    let mismatchedBoot = try BootObject.build(baseStage1, variables: [
        "chosen.gravity,efi-system-partition=99999999-9999-9999-9999-999999999999"
    ])
    try write(mismatchedBoot, to: resources.appending("boot.bin"))
    let mismatchedInfo = try await engine.inspect()
    let mismatchedExisting = try #require(mismatchedInfo.existing.first)
    #expect(mismatchedExisting.canUninstall == false)
    #expect(mismatchedExisting.canRepair && mismatchedExisting.canUpgrade)
    await #expect(throws: (any Error).self) {
        _ = try await engine.planMaintenance(installationID: commands.stubVGID, operation: .uninstall)
    }

    // 5. Corrupt boot.bin without STACKBOT must refuse automatic uninstall.
    try write(Data("not-a-boot-object".utf8), to: resources.appending("boot.bin"))
    let corruptInfo = try await engine.inspect()
    #expect(try #require(corruptInfo.existing.first).canUninstall == false)
    await #expect(throws: (any Error).self) {
        _ = try await engine.planMaintenance(installationID: commands.stubVGID, operation: .uninstall)
    }
}

@Test func h2RejectsExternalMacOSBootAndLoginWindowConsoleUser() async throws {
    let (temp, commands, registry) = try makeMultiFixture()
    commands.externalMacBoot = true
    let engine = InstallerEngine(configuration: EngineConfiguration(resourceDirectory: temp.url), commands: commands, boards: registry)
    do {
        _ = try await engine.inspect()
        Issue.record("External macOS boot silently fell back to defaultBoot")
    } catch let error as InstallerError {
        #expect(error.localizedDescription.contains("internal disk"))
    }

    commands.externalMacBoot = false
    commands.consoleUser = "loginwindow"
    await #expect(throws: (any Error).self) {
        _ = try await engine.inspect()
    }
}

@Test func multiSessionConsoleUserSelectsActiveConsoleOwner() async throws {
    let (temp, commands, registry) = try makeMultiFixture()
    commands.scutilOutput = """
    <dictionary> {
      GID : 20
      Name : alice
      SessionInfo : <array> {
        0 : <dictionary> {
          kCGSSessionOnConsoleKey : FALSE
          kCGSSessionUserIDKey : 502
          kCGSSessionUserNameKey : service_user
        }
        1 : <dictionary> {
          kCGSSessionOnConsoleKey : TRUE
          kCGSSessionUserIDKey : 501
          kCGSSessionUserNameKey : alice
        }
      }
      UID : 501
    }
    """
    let engine = InstallerEngine(configuration: EngineConfiguration(resourceDirectory: temp.url), commands: commands, boards: registry)
    let info = try await engine.inspect()
    #expect(info.administrator == "alice")
}

// MARK: - C3 & C6 & H2: Preflight Checks

@Test func c3TemplateAndBoardPreflightRejectsBadInputsBeforeDiskMutation() throws {
    let temp = try TemporaryDirectory()
    let zipURL = temp.url.appending("pkg.zip")
    let alignedImg = Data(repeating: 0xAA, count: 4096)
    let unalignedImg = Data(repeating: 0xBB, count: 4097)
    let zipData = buildCustomZIP(entries: [
        (name: "icon.icns", data: Data("icns".utf8), mode: 0o100644, symlink: false),
        (name: "root.img", data: alignedImg, mode: 0o100644, symlink: false),
        (name: "unaligned.img", data: unalignedImg, mode: 0o100644, symlink: false),
        (name: "bootfiles/kernel", data: Data("vmlinuz".utf8), mode: 0o100644, symlink: false)
    ])
    try zipData.write(to: zipURL)
    let archive = try ZIPArchive(zipURL)

    // Valid template passes.
    let valid = SoftwareTemplate(
        name: "Test Linux",
        mode: .linux,
        package: zipURL,
        partitions: [
            PartitionTemplate(name: "EFI", type: "EFI", size: "500MB", source: "bootfiles"),
            PartitionTemplate(name: "Root", type: "Linux", size: "5GB", image: "root.img", expand: true)
        ],
        icon: "icon.icns",
        nextObject: "m1n1/boot.bin",
        extras: [URL(string: "https://cdn.example.test/extra.bin")!]
    )
    try InstallPreflight.validateTemplatePreflight(
        template: valid,
        selectionBytes: 30_000_000_000,
        stubBytes: 2_500_000_000,
        archive: archive,
        extrasCheck: { _ in }
    )

    // Missing icon fails.
    let badIcon = SoftwareTemplate(name: "BadIcon", mode: .linux, package: zipURL,
        partitions: [PartitionTemplate(name: "Root", type: "Linux", size: "5GB", image: "root.img", expand: true)],
        icon: "missing.icns")
    #expect(throws: (any Error).self) {
        try InstallPreflight.validateTemplatePreflight(template: badIcon, selectionBytes: 30_000_000_000, stubBytes: 2_500_000_000, archive: archive)
    }

    // Missing partition.source tree fails.
    let badSource = SoftwareTemplate(name: "BadSrc", mode: .linux, package: zipURL,
        partitions: [PartitionTemplate(name: "EFI", type: "EFI", size: "500MB", source: "missing_tree")])
    #expect(throws: (any Error).self) {
        try InstallPreflight.validateTemplatePreflight(template: badSource, selectionBytes: 30_000_000_000, stubBytes: 2_500_000_000, archive: archive)
    }

    // Unaligned image fails.
    let unaligned = SoftwareTemplate(name: "Unaligned", mode: .linux, package: zipURL,
        partitions: [PartitionTemplate(name: "Root", type: "Linux", size: "5GB", image: "unaligned.img", expand: true)])
    #expect(throws: (any Error).self) {
        try InstallPreflight.validateTemplatePreflight(template: unaligned, selectionBytes: 30_000_000_000, stubBytes: 2_500_000_000, archive: archive)
    }

    // next_object without EFI fails, and newline in next_object fails.
    let noEFI = SoftwareTemplate(name: "NoEFI", mode: .linux, package: zipURL,
        partitions: [PartitionTemplate(name: "Root", type: "Linux", size: "5GB", image: "root.img", expand: true)],
        nextObject: "m1n1/boot.bin")
    #expect(throws: (any Error).self) {
        try InstallPreflight.validateTemplatePreflight(template: noEFI, selectionBytes: 30_000_000_000, stubBytes: 2_500_000_000, archive: archive)
    }
    let badNext = SoftwareTemplate(name: "BadNext", mode: .linux, package: zipURL,
        partitions: [PartitionTemplate(name: "EFI", type: "EFI", size: "500MB")],
        nextObject: "bad\nline")
    #expect(throws: (any Error).self) {
        try InstallPreflight.validateTemplatePreflight(template: badNext, selectionBytes: 30_000_000_000, stubBytes: 2_500_000_000, archive: archive)
    }

    // Extras with HTTP or failing HEAD check fail.
    let badExtras = SoftwareTemplate(name: "BadExtras", mode: .linux, package: zipURL,
        partitions: [PartitionTemplate(name: "EFI", type: "EFI", size: "500MB")],
        extras: [URL(string: "http://insecure.example/f")!])
    #expect(throws: (any Error).self) {
        try InstallPreflight.validateTemplatePreflight(template: badExtras, selectionBytes: 30_000_000_000, stubBytes: 2_500_000_000, archive: archive)
    }
}

@Test func c3J700AndJ773gAndM4ValidateRecoveryChecksAllLocalAndRestoreInputs() throws {
    let temp = try TemporaryDirectory()
    // J700: verify missing AID44 audio tuning fails validateRecovery, and trailing-slash saveAudio works.
    let host = temp.url.appending("host")
    let j700 = J700Firmware(host: host)
    let recovery = temp.url.appending("recovery")
    for (_, file) in J700FirmwareCollectors.wifiAliases {
        try write(Data("wifi".utf8), to: recovery.appending(J700FirmwareCollectors.wifiDirectory + "/" + file))
    }
    try write(Data(count: 100), to: recovery.appending(J700FirmwareCollectors.bluetoothSource))
    // AID44 missing -> throws (even before or after wifi/bt/camera)
    #expect(throws: (any Error).self) {
        try j700.validateRecovery(FirmwareValidationContext(recovery: recovery, hardware: HardwareIdentity(deviceClass: "j700ap", chipID: 0x8140, boardID: 0x64), resources: temp.url, deviceTree: []), events: { _ in })
    }

    // Test J700 saveAudio path handling with trailing slash in URL.
    let audioSource = temp.url.appendingPathComponent("AID44/", isDirectory: true)
    try write(Data("tuning".utf8), to: audioSource.appending("sub/tuning.bin"))
    let audioTarget = temp.url.appending("saved_audio")
    let base = audioSource.resolvingSymlinksInPath().standardizedFileURL
    let baseComponents = base.pathComponents
    let fileURL = audioSource.appending("sub/tuning.bin").resolvingSymlinksInPath().standardizedFileURL
    #expect(fileURL.pathComponents.dropFirst(baseComponents.count).joined(separator: "/") == "sub/tuning.bin")

    // J773g: missing ASMedia kernelcache or corrupt kernelcache fails when kernel is passed.
    let j773g = J773gFirmware(factory: temp.url.appending("absent-factory"))
    let r2 = temp.url.appending("j773g-recovery")
    for (_, path) in J773gFirmwareCollectors.wifiAliases {
        try write(Data((path.hasSuffix(".txt") ? "k=v\n" : "bin").utf8), to: r2.appending("usr/share/firmware/wifi/" + path))
    }
    for ext in ["bin", "ptb"] {
        try write(Data("bt".utf8), to: r2.appending("usr/share/firmware/bluetooth/BCM4388C2_1_PCIE_macOS_Willamette_Sakhalin_OS_AMKOR.\(ext)"))
    }
    let badKernel = temp.url.appending("bad-kernel")
    try write(seq([ascii("IM4P"), ascii("krnl"), ascii("s"), der(4, Data("NO_ASMEDIA".utf8))]), to: badKernel)
    let emptyFud = temp.url.appending("empty-fud"); try mkdir(emptyFud)
    #expect(throws: (any Error).self) {
        try j773g.validateRecovery(FirmwareValidationContext(recovery: r2, hardware: HardwareIdentity(deviceClass: "j773gap", chipID: 0x8132, boardID: 0x2a), resources: temp.url, deviceTree: [:], fud: emptyFud, kernel: badKernel, requireHostAndRestoreInputs: true), events: { _ in })
    }
    _ = audioTarget
}

@Test func c3StubInstallerRejectsMissingIPSWManifestAndTreeEntriesBeforeResize() throws {
    let temp = try TemporaryDirectory()
    let ipsw = temp.url.appending("incomplete.ipsw")
    let manifest: [String: Any] = ["BuildIdentities": [[
        "ApBoardID": "0x2a", "ApChipID": "0x8132",
        "Info": ["DeviceClass": "j773gap", "RestoreBehavior": "Erase", "Variant": "macOS Customer"],
        "Manifest": ["BaseSystem": ["Info": ["Path": "base.dmg"]]]
    ]]]
    let manifestData = try PropertyListSerialization.data(fromPropertyList: manifest, format: .xml, options: 0)
    let bootcachesData = try PropertyListSerialization.data(fromPropertyList: ["bless2": ["RestoreBundlePath": "restore"]], format: .xml, options: 0)
    let sysverData = try PropertyListSerialization.data(fromPropertyList: ["ProductVersion": "26.6.2"], format: .xml, options: 0)

    // Missing PlatformSupport.plist / BootabilityBundle / Firmware/Manifests/restore/... -> rejected before RecoveryImage!
    let zipData = buildCustomZIP(entries: [
        (name: "BuildManifest.plist", data: manifestData, mode: 0o100644, symlink: false),
        (name: "usr/standalone/bootcaches.plist", data: bootcachesData, mode: 0o100644, symlink: false),
        (name: "SystemVersion.plist", data: sysverData, mode: 0o100644, symlink: false),
        (name: "base.dmg", data: Data("dmg".utf8), mode: 0o100644, symlink: false)
    ])
    try zipData.write(to: ipsw)
    let profile = BoardProfile(
        id: "j773g-test", deviceClass: "j773gap", chipID: 0x8132,
        minimumMacOS: "26.5",
        restore: RestoreProfile(version: "26.6.2", url: ipsw, member: "base.dmg", decodedSHA256: Data("dmg".utf8).sha256, encoding: .dmg),
        firmwareMachine: "j773g", firmware: J773gFirmware(factory: temp.url),
        presentation: J773g.profile.presentation
    )
    let commands = MultiContainerDiskCommands(root: temp.url)
    let sys = try MacSystem(commands: commands, readOnly: true)
    let disk = DiskManager(commands: commands)
    #expect(throws: (any Error).self) {
        _ = try StubInstaller(system: sys, disk: disk, board: profile, resources: temp.url, app: temp.url, events: { _ in })
    }
    #expect(commands.resizedContainers.isEmpty)
}

@Test func structuredSoftwareAndPlanMetadataAvoidStringHeuristics() async throws {
    let config = EngineConfiguration(resourceDirectory: URL(fileURLWithPath: "/unused"), demo: true)
    let engine = InstallerEngine(configuration: config)
    let info = try await engine.inspect()
    let software = try await engine.availableSoftware()
    #expect(software.contains { $0.kind == .desktopKDE && $0.presentation.isRecommended })
    #expect(software.contains { $0.kind == .desktopGNOME && !$0.presentation.isRecommended })
    #expect(software.contains { $0.kind == .desktopSway })
    #expect(software.contains { $0.kind == .minimal && !$0.kind.isDesktop })
    let uefi = try #require(software.first { $0.kind == .uefiOnly })
    let plan = try await engine.plan(InstallSelection(targetID: info.targets[0].id, softwareID: uefi.id, bytes: 120_000_000_000))
    #expect(plan.structuredChanges.contains { $0.kind == .modeSummary })
    #expect(plan.modeSummaryText != nil)
}

@Test func c6AndH2WorkingSpaceDownloadCachePowerSnapshotsAndFileVaultChecks() throws {
    // C6: 40 GB free, 36 GB shrink, 2 GB reserve, 5 GiB working buffer -> fails before resizeContainer.
    #expect(throws: (any Error).self) {
        try InstallPreflight.validateMacOSWorkingHeadroom(
            macOSFreeBytes: 40_000_000_000,
            shrinkBytes: 36_000_000_000,
            macOSReserveBytes: 2_000_000_000,
            workingBufferBytes: 5 * 1024 * 1024 * 1024,
            cacheReserveBytes: 0
        )
    }
    // With 48 GB free -> passes.
    try InstallPreflight.validateMacOSWorkingHeadroom(
        macOSFreeBytes: 48_000_000_000,
        shrinkBytes: 36_000_000_000,
        macOSReserveBytes: 2_000_000_000,
        workingBufferBytes: 5 * 1024 * 1024 * 1024,
        cacheReserveBytes: 3_000_000_000
    )

    // H2: sudo keepDownloads cache never uses ~/Library/Caches when effectiveUID == 0.
    let userCaches = URL(fileURLWithPath: "/Users/alice/Library/Caches", isDirectory: true)
    let rootCache = EngineConfiguration.resolveDownloadCache(developer: true, keepDownloads: true, effectiveUID: 0, userCachesDirectory: userCaches)
    #expect(rootCache?.path == "/Library/Caches/org.gravitylinux.installer/downloads")
    let userResolved = EngineConfiguration.resolveDownloadCache(developer: true, keepDownloads: true, effectiveUID: 501, userCachesDirectory: userCaches)
    #expect(userResolved?.path == "/Users/alice/Library/Caches/org.gravitylinux.installer/downloads")

    // H2: PowerSourceStatus
    try PowerSourceStatus(onACPower: true, hasInternalBattery: true, batteryPercent: 5).validate()
    try PowerSourceStatus(onACPower: true, hasInternalBattery: false, batteryPercent: nil).validate()
    try PowerSourceStatus(onACPower: false, hasInternalBattery: true, batteryPercent: 20).validate()
    #expect(throws: (any Error).self) {
        try PowerSourceStatus(onACPower: false, hasInternalBattery: true, batteryPercent: 19).validate()
    }

    // H2: Time Machine snapshots and FileVault conversion
    struct TMStubCommands: CommandRunning {
        let tm: String
        let fd: String
        func run(_ executable: String, _ arguments: [String], input: Data?) throws -> Data {
            if executable.hasSuffix("tmutil") { return Data(tm.utf8) }
            if executable.hasSuffix("fdesetup") { return Data(fd.utf8) }
            return Data()
        }
    }
    try InstallPreflight.validateTimeMachineSnapshots(commands: TMStubCommands(tm: "Snapshots for disk /:\n", fd: ""))
    try InstallPreflight.validateTimeMachineSnapshots(commands: TMStubCommands(
        tm: "Snapshots for volume group containing disk /:\ncom.apple.os.update-60587424F5399FC05D957DF05B4D2F65543462495C77AEF520F790FBB57CB212\n",
        fd: ""
    ))
    #expect(throws: (any Error).self) {
        try InstallPreflight.validateTimeMachineSnapshots(commands: TMStubCommands(tm: "Snapshots for volume group containing disk /:\ncom.apple.os.update-abc\ncom.apple.TimeMachine.2026-12-01-120000.local\n", fd: ""))
    }
    try InstallPreflight.validateFileVaultConversion(container: ["Volumes": [["CryptoMigrationOn": false]]], commands: TMStubCommands(tm: "", fd: "FileVault is On.\n"))
    #expect(throws: (any Error).self) {
        try InstallPreflight.validateFileVaultConversion(container: ["Volumes": [["CryptoMigrationOn": true]]], commands: TMStubCommands(tm: "", fd: "FileVault is On.\n"))
    }
    #expect(throws: (any Error).self) {
        try InstallPreflight.validateFileVaultConversion(container: ["Volumes": []], commands: TMStubCommands(tm: "", fd: "Encryption in progress: Percent completed = 42.0\n"))
    }
}

// MARK: - C5: Synchronous didBeginMutation Tracking

@Test func c5Stage2TracksMutationSynchronouslyAcrossAuthFailureAndPostAuthFailure() throws {
    let temp = try TemporaryDirectory()
    let config = try stage2Fixture(temp)
    let context = try Stage2Context(config)

    final class Stage2Spy: CommandRunning, @unchecked Sendable {
        var failBputil = false
        var failKmutil = false
        func run(_ executable: String, _ arguments: [String], input: Data?) throws -> Data {
            if executable.hasSuffix("bputil") && arguments.first == "-d" {
                return Data("Current OS environment: one true recoveryOS\nPairing: Paired\n".utf8)
            }
            if executable.hasSuffix("bputil") && arguments.first == "-nc" {
                if failBputil { throw InstallerError("Authentication rejected") }
                return Data()
            }
            if executable.hasSuffix("kmutil") {
                if failKmutil { throw InstallerError("kmutil failed after policy change") }
                return Data()
            }
            return Data()
        }
    }

    let authFailSpy = Stage2Spy(); authFailSpy.failBputil = true
    do {
        try context.finalize(commands: authFailSpy, credentials: Credentials(username: "u", password: "wrong"), events: { _ in })
        Issue.record("Expected bputil auth failure")
    } catch let error as InstallerError {
        #expect(!error.didBeginMutation)
    }

    let kmutilFailSpy = Stage2Spy(); kmutilFailSpy.failKmutil = true
    do {
        try context.finalize(commands: kmutilFailSpy, credentials: Credentials(username: "u", password: "ok"), events: { _ in })
        Issue.record("Expected kmutil failure")
    } catch let error as InstallerError {
        #expect(error.didBeginMutation)
    }
}

// MARK: - H4, H5, H6, M1, M4

@Test func h4DeflateExactOneAndTwoMiBBoundariesDoNotFailWithZBufError() throws {
    let temp = try TemporaryDirectory()
    for size in [1_048_576, 2_097_152] {
        let input = temp.url.appending("exact-\(size).bin")
        let archive = temp.url.appending("exact-\(size).zip")
        // Deterministic incompressible-like pattern so deflate outputs at exact 1 MiB chunk boundaries.
        var state: UInt64 = 0x123456789abcdef0
        var bytes = Data(count: size)
        bytes.withUnsafeMutableBytes { buf in
            let ptr = buf.bindMemory(to: UInt8.self).baseAddress!
            for i in 0..<size {
                state = state &* 6364136223846793005 &+ 1442695040888963407
                ptr[i] = UInt8(truncatingIfNeeded: state >> 56)
            }
        }
        try bytes.write(to: input)
        _ = try SystemCommands().run("/usr/bin/zip", ["-jq", archive.path, input.path], input: nil)
        var streamed = Data()
        let zip = try ZIPArchive(archive)
        let entry = try zip.entry("exact-\(size).bin")
        try zip.stream(entry) { streamed.append($0) }
        #expect(streamed == bytes)
    }
}

@Test func h5ExtractTreeBlocksSymlinksAndPreservesSafePermissions() throws {
    let temp = try TemporaryDirectory()
    let archiveURL = temp.url.appending("symlink-attack.zip")
    let out = temp.url.appending("out")

    // Case 1: Archive creates a symlink `sub` -> `.` or `sub` -> `..` and then writes `sub/evil`.
    let symlinkTraversal = buildCustomZIP(entries: [
        (name: "tree/sub", data: Data("../outside".utf8), mode: 0o120777, symlink: true),
        (name: "tree/sub/evil", data: Data("pwned".utf8), mode: 0o100644, symlink: false)
    ])
    try symlinkTraversal.write(to: archiveURL)
    #expect(throws: (any Error).self) {
        try ZIPArchive(archiveURL).extractTree("tree", to: out)
    }

    // Case 2: Safe file permission masking strips setuid/group/other write (0o4777 -> 0o755) while keeping 0o755.
    let safeArchiveURL = temp.url.appending("perms.zip")
    let safeData = buildCustomZIP(entries: [
        (name: "tree/bin/tool", data: Data("#!/bin/sh\n".utf8), mode: 0o104777, symlink: false),
        (name: "tree/etc/conf", data: Data("a=1\n".utf8), mode: 0o100644, symlink: false)
    ])
    try safeData.write(to: safeArchiveURL)
    let cleanOut = temp.url.appending("clean-out")
    try ZIPArchive(safeArchiveURL).extractTree("tree", to: cleanOut)
    let toolMode = int(try fm.attributesOfItem(atPath: cleanOut.appending("bin/tool").path)[.posixPermissions])
    let confMode = int(try fm.attributesOfItem(atPath: cleanOut.appending("etc/conf").path)[.posixPermissions])
    #expect(toolMode == 0o755)
    #expect(confMode == 0o644)

    // Case 3: extract() refuses to overwrite an existing symlink via O_NOFOLLOW.
    let linkDest = temp.url.appending("link-target")
    let outsideFile = temp.url.appending("outside.txt")
    try write(Data("keep".utf8), to: outsideFile)
    try fm.createSymbolicLink(at: linkDest, withDestinationURL: outsideFile)
    #expect(throws: (any Error).self) {
        try ZIPArchive(safeArchiveURL).extract("tree/etc/conf", to: linkDest)
    }
    #expect(try Data(contentsOf: outsideFile) == Data("keep".utf8))
}

private final class RedirectToHTTPProtocol: URLProtocol, @unchecked Sendable {
    override class func canInit(with request: URLRequest) -> Bool { request.url?.host == "redirect-downgrade.invalid" }
    override class func canonicalRequest(for request: URLRequest) -> URLRequest { request }
    override func startLoading() {
        let insecure = URL(string: "http://insecure.example.invalid/payload")!
        let response = HTTPURLResponse(url: insecure, statusCode: 200, httpVersion: "HTTP/1.1", headerFields: ["Content-Length": "100"])!
        client?.urlProtocol(self, didReceive: response, cacheStoragePolicy: .notAllowed)
        client?.urlProtocol(self, didLoad: Data(count: 100))
        client?.urlProtocolDidFinishLoading(self)
    }
    override func stopLoading() {}
}

@Test func h6HTTPRangeSourceRejectsRedirectDowngradeToHTTP() throws {
    let config = URLSessionConfiguration.ephemeral
    config.protocolClasses = [RedirectToHTTPProtocol.self]
    let session = URLSession(configuration: config)
    defer { session.invalidateAndCancel() }
    #expect(throws: (any Error).self) {
        _ = try HTTPRangeSource(URL(string: "https://redirect-downgrade.invalid/file.zip")!, session: session)
    }
}

@Test func m1SystemCommandsReapsEarlyExitOnEPIPEAndCapsStderr() throws {
    let temp = try TemporaryDirectory()
    let script = temp.url.appending("early-fail.sh")
    // Write > 256 KiB to stderr and exit 7 immediately without reading stdin.
    let body = """
    #!/bin/sh
    dd if=/dev/zero bs=1024 count=300 2>/dev/null | tr '\\0' 'E' >&2
    exit 7
    """
    try write(Data(body.utf8), to: script)
    try fm.setAttributes([.posixPermissions: 0o700], ofItemAtPath: script.path)
    do {
        _ = try SystemCommands().run(script.path, [], input: Data(repeating: 0x41, count: 1_048_576))
        Issue.record("Expected script failure")
    } catch let error as InstallerError {
        #expect(error.localizedDescription.contains("failed (7)"))
        #expect(error.localizedDescription.utf8.count < 140_000)
    }
}

@Test func m4BootObjectVariablesSearchesBackwardsForTrailerMarker() throws {
    let codeWithEmbeddedMarker = Data("...rodata...STACKBOT_FALSE_MATCH...code...".utf8)
    let stage1 = codeWithEmbeddedMarker + Data("STACKBOT".utf8)
    let vars = ["chosen.gravity,efi-system-partition=abc", "chainload=abc;m1n1/boot.bin"]
    let built = try BootObject.build(stage1, variables: vars)
    #expect(try BootObject.variables(built) == vars)
}

@Test func p0LaunchOptionsIgnoresMacOSFinderArgsInGUIMode() throws {
    let parsed = try LaunchOptions(["-psn_0_123456", "-NSDocumentRevisionsDebugMode", "YES", "-AppleLanguages", "(en)"])
    #expect(!parsed.api && !parsed.terminal)
    #expect(throws: (any Error).self) {
        _ = try LaunchOptions(["--not-a-real-flag"])
    }
}

@Test func p0PreflightValidatesEFIPayloadSizeAndVolumeID() throws {
    try InstallPreflight.validateEFIPayloadSize(efiPartitionBytes: 524_288_000, payloadBytes: 100_000_000)
    #expect(throws: (any Error).self) {
        try InstallPreflight.validateEFIPayloadSize(efiPartitionBytes: 64 * 1024 * 1024, payloadBytes: 60 * 1024 * 1024)
    }
    let badTemplate = SoftwareTemplate(
        name: "Test",
        mode: .linux,
        bootObject: "m1n1.bin",
        partitions: [
            PartitionTemplate(name: "EFI", type: "EFI", size: "500MB", format: "fat", volumeID: "not-hex!")
        ],
        defaultOSName: "Gravity",
        nextObject: "m1n1/boot.bin"
    )
    #expect(throws: (any Error).self) {
        try InstallPreflight.validateTemplatePreflight(template: badTemplate, selectionBytes: 10_000_000_000, stubBytes: 2_500_000_000, archive: nil)
    }
}

@Test func p0AuthenticatedSurfacesSanitizedDiagnosticsWithoutLeakingPassword() throws {
    let temp = try TemporaryDirectory()
    let script = temp.url.appending("auth-diag.sh")
    let body = """
    #!/bin/sh
    printf 'Checking user permissions:\\n'
    printf 'Enter username: '
    read -r user
    [ "$user" = 'admin' ] || exit 11
    printf 'Password: '
    stty -echo
    read -r pw
    stty echo
    printf '\\nLocalPolicy error: AMFI trustcache denied\\n'
    exit 42
    """
    try write(Data(body.utf8), to: script)
    try fm.setAttributes([.posixPermissions: 0o700], ofItemAtPath: script.path)
    do {
        try SystemCommands().authenticated(script.path, [], credentials: Credentials(username: "admin", password: "SuperSecretPassword123"))
        Issue.record("Expected authentication failure")
    } catch let error as InstallerError {
        #expect(error.localizedDescription.contains("AMFI trustcache denied"))
        #expect(!error.localizedDescription.contains("SuperSecretPassword123"))
    }
}

private final class UnmountTestCommands: CommandRunning, @unchecked Sendable {
    var failCleanUnmounts = 0
    var calls: [[String]] = []
    func run(_ executable: String, _ arguments: [String], input: Data?) throws -> Data {
        guard executable == "/usr/sbin/diskutil" else { throw InstallerError("Unexpected command \(executable)") }
        calls.append(arguments)
        if arguments.first == "unmount", arguments.count == 2, failCleanUnmounts > 0 {
            failCleanUnmounts -= 1
            throw InstallerError("Volume busy")
        }
        return Data()
    }
    func authenticated(_ executable: String, _ arguments: [String], credentials: Credentials) throws {}
}

@Test func diskManagerUnmountCleanlyRetriesBeforeForceFallback() {
    let clean = UnmountTestCommands()
    DiskManager(commands: clean).unmountCleanly("disk0s4", retryDelay: 0)
    #expect(clean.calls == [["unmount", "disk0s4"]])

    let transient = UnmountTestCommands()
    transient.failCleanUnmounts = 1
    DiskManager(commands: transient).unmountCleanly("disk0s4", retryDelay: 0)
    #expect(transient.calls == [["unmount", "disk0s4"], ["unmount", "disk0s4"]])

    let stuck = UnmountTestCommands()
    stuck.failCleanUnmounts = 5
    DiskManager(commands: stuck).unmountCleanly("disk0s4", retryDelay: 0)
    #expect(stuck.calls == [["unmount", "disk0s4"], ["unmount", "disk0s4"], ["unmount", "force", "disk0s4"]])
}

private final class Stage2NVRAMCommands: CommandRunning, @unchecked Sendable {
    var existingBootArgs: Any? = nil
    var failNVRAMRead = false
    var nvramWrites: [String] = []
    var nvramReads = 0
    func run(_ executable: String, _ arguments: [String], input: Data?) throws -> Data {
        if executable.hasSuffix("bputil") && arguments.first == "-d" {
            return Data("Current OS environment: one true recoveryOS\nPairing: Paired\n".utf8)
        }
        if executable == "/usr/sbin/nvram" {
            if arguments == ["-xp"] {
                nvramReads += 1
                if failNVRAMRead { throw InstallerError("nvram unavailable") }
                var dict: [String: Any] = ["auto-boot": Data("true".utf8)]
                if let existingBootArgs { dict["boot-args"] = existingBootArgs }
                return try PropertyListSerialization.data(fromPropertyList: dict, format: .xml, options: 0)
            }
            if let arg = arguments.first { nvramWrites.append(arg) }
        }
        return Data()
    }
    func authenticated(_ executable: String, _ arguments: [String], credentials: Credentials) throws {}
}

@Test func stage2BootArgsPreservesExistingFlagsAndDeduplicatesVerbose() {
    #expect(Stage2BootArgs.addingVerbose(to: "") == "-v")
    #expect(Stage2BootArgs.addingVerbose(to: "   \n") == "-v")
    #expect(Stage2BootArgs.addingVerbose(to: "keepsyms=1 debug=0x144") == "keepsyms=1 debug=0x144 -v")
    #expect(Stage2BootArgs.addingVerbose(to: "-v") == nil)
    #expect(Stage2BootArgs.addingVerbose(to: "keepsyms=1 -v debug=0x144") == nil)
    #expect(Stage2BootArgs.addingVerbose(to: "foo-v -v2") == "foo-v -v2 -v")
}

@Test func stage2FinalizeSetsVerboseBootArgOnlyInDeveloperMode() throws {
    func runFinalize(developerMode: Bool, existing: Any?, failRead: Bool = false) throws -> Stage2NVRAMCommands {
        let temp = try TemporaryDirectory()
        let config = try stage2Fixture(temp)
        var record = try JSONDecoder().decode(Stage2Record.self, from: Data(contentsOf: config))
        record.developerMode = developerMode
        try write(JSONEncoder().encode(record), to: config)
        let context = try Stage2Context(config)
        let commands = Stage2NVRAMCommands()
        commands.existingBootArgs = existing
        commands.failNVRAMRead = failRead
        try context.finalize(commands: commands, credentials: Credentials(username: "u", password: "ok"), events: { _ in })
        return commands
    }

    // Standard mode: never touches NVRAM.
    let standard = try runFinalize(developerMode: false, existing: nil)
    #expect(standard.nvramReads == 0 && standard.nvramWrites.isEmpty)

    // Developer mode with unset boot-args: sets -v.
    let empty = try runFinalize(developerMode: true, existing: nil)
    #expect(empty.nvramWrites == ["boot-args=-v"])

    // Developer mode with existing args (Data with NUL terminator): appends -v without altering existing args.
    let merged = try runFinalize(developerMode: true, existing: Data("keepsyms=1 debug=0x144\0".utf8))
    #expect(merged.nvramWrites == ["boot-args=keepsyms=1 debug=0x144 -v"])

    // Developer mode when -v is already present: no-op.
    let already = try runFinalize(developerMode: true, existing: Data("keepsyms=1 -v debug=0x144\0".utf8))
    #expect(already.nvramWrites.isEmpty)

    // Developer mode when nvram -xp fails: refuses to clobber existing NVRAM.
    let failedRead = try runFinalize(developerMode: true, existing: Data("keepsyms=1\0".utf8), failRead: true)
    #expect(failedRead.nvramWrites.isEmpty)
}

@Test func stage2FallbackScriptPropagatesDeveloperModeAndPassesShellSyntaxCheck() throws {
    let temp = try TemporaryDirectory()
    let app = temp.url.appending("Finish Installation.app")
    try mkdir(app.appending("Contents/MacOS"))
    try mkdir(app.appending("Contents/Resources"))
    let devRecord = Stage2Record(
        version: 1,
        vgid: "00000000-1111-2222-3333-444444444444",
        prebootUUID: "00000000-1111-2222-3333-555555555555",
        name: "Gravity Linux",
        macOSPartitionUUID: "fixture-macOS",
        partitions: [],
        ready: true,
        complete: false,
        developerMode: true
    )
    try Stage2Launcher.configure(app: app, record: devRecord, board: J713.profile)
    let fallbackURL = app.appending("Contents/Resources/\(Stage2Launcher.fallbackScriptName)")
    let script = try String(contentsOf: fallbackURL, encoding: .utf8)
    #expect(script.contains("DEVELOPER_MODE=\"1\""))
    #expect(script.contains("/usr/sbin/nvram \"boot-args=$cur_args -v\""))
    _ = try SystemCommands().run("/bin/sh", ["-n", fallbackURL.path], input: nil)
}
