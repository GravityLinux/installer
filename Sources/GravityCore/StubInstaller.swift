// SPDX-License-Identifier: GPL-2.0-only
import Foundation
import CInstallerSupport

final class StubInstaller {
    let board: BoardProfile
    let system: MacSystem, disk: DiskManager, archive: ZIPArchive, recoveryImage: RecoveryImage
    let resources: URL, app: URL, events: EventSink, temporary: TemporaryDirectory
    let identity: [String: Any], bootcaches: [String: Any], systemVersion: [String: Any]
    let fudDirectory: URL
    let preflightKernel: URL?
    let cachedALSTree: Any?
    var manifest: [String: Any], installed: InstalledOS?
    var installerData: [(URL, String)] = [], stubInfo: [String: Any] = [:]
    let restorePath: String

    static func hostPrebootRestore(
        for system: MacSystem,
        prebootRoot: URL = URL(fileURLWithPath: "/System/Volumes/Preboot")
    ) -> URL? {
        guard !system.bootVGID.isEmpty,
              !system.bootVGID.contains("/"),
              system.bootVGID != ".", system.bootVGID != ".." else { return nil }
        let restore = prebootRoot.appending("\(system.bootVGID)/restore")
        var isDirectory: ObjCBool = false
        guard fm.fileExists(atPath: restore.path, isDirectory: &isDirectory), isDirectory.boolValue else { return nil }
        return restore
    }

    static func extractManifestFirmwareInputs(
        archive: ZIPArchive,
        identity: [String: Any],
        firmwareMachine: String,
        fudDirectory: URL,
        kernelDestination: URL
    ) throws -> URL? {
        try mkdir(fudDirectory)
        var copied = Set<String>()
        var kernel: URL?
        for (key, value) in dict(identity["Manifest"]).sorted(by: { $0.key < $1.key }) {
            let info = dict(dict(value)["Info"]), path = string(info["Path"])
            if ["BaseSystem", "OS", "Ap,SystemVolumeCanonicalMetadata", "StaticTrustCache", "SystemVolume"].contains(key) { continue }
            if path.hasPrefix("kernelcache.") && kernel == nil {
                try archive.extract(path, to: kernelDestination)
                kernel = kernelDestination
            }
            let isFUD = info["IsFUDFirmware"] as? Bool == true && path.hasSuffix(".im4p")
            let isFTAB = info["IsFTAB"] as? Bool == true && path.hasSuffix(".bin")
            guard (isFUD || isFTAB),
                  info["IsLoadedByiBoot"] as? Bool != true,
                  info["IsLoadedByiBootStage1"] as? Bool != true else { continue }
            try require(!path.hasPrefix("/") && !path.split(separator: "/").contains(".."), "Invalid restore firmware path")
            if copied.insert(path).inserted { try archive.extract(path, to: fudDirectory.appending(path)) }
            if isFUD {
                let machine = fudDirectory.appending(firmwareMachine); try mkdir(machine)
                let link = machine.appending(key + ".im4p")
                if !fm.fileExists(atPath: link.path) {
                    try fm.createSymbolicLink(atPath: link.path, withDestinationPath: "../" + path)
                }
            }
        }
        return kernel
    }

    init(system: MacSystem, disk: DiskManager, board: BoardProfile, resources: URL, app: URL, events: @escaping EventSink, downloadCache: URL? = nil) throws {
        self.board = board; self.system = system; self.disk = disk; self.resources = resources; self.app = app; self.events = events
        temporary = try TemporaryDirectory(prefix: "gravity-install")
        // Validate host-local firmware inputs before downloading/decrypting the 2 GB IPSW.
        try AudioTunings.validate(deviceTree: system.tree)
        let preflightALSTree = ALSCalibration.queryHostTree(commands: disk.commands)
        if let preflightALSTree {
            _ = try ALSCalibration.calibrationData(in: preflightALSTree)
        }
        self.cachedALSTree = preflightALSTree

        events(InstallEvent(.ipsw)); archive = try ZIPArchive(board.restore.url, cacheDirectory: downloadCache)
        manifest = try plist(archive.data("BuildManifest.plist")); bootcaches = try plist(archive.data("usr/standalone/bootcaches.plist"))
        systemVersion = try plist(archive.data("SystemVersion.plist"))
        let identity = try board.restore.selectIdentity(in: manifest, hardware: system.hardware)
        restorePath = try board.restore.restoreBundlePath(bootcaches: bootcaches)
        self.identity = identity; manifest["BuildIdentities"] = [identity]

        // Verify all required IPSW members and restore firmware entries before touching the disk.
        for requiredEntry in ["PlatformSupport.plist", "RestoreVersion.plist", "BootabilityBundle/Restore/Firmware/Bootability.dmg.trustcache"] {
            _ = try archive.entry(requiredEntry)
        }
        try archive.validateTree("BootabilityBundle/Restore/Bootability")
        try archive.validateTree("Firmware/Manifests/restore/\(board.restore.variant)/")
        for (key, value) in dict(identity["Manifest"]).sorted(by: { $0.key < $1.key }) {
            if ["BaseSystem", "OS", "Ap,SystemVolumeCanonicalMetadata", "RestoreRamDisk", "RestoreTrustCache"].contains(key) || key.hasPrefix("Cryptex") { continue }
            let path = string(dict(dict(value)["Info"])["Path"])
            try require(!path.isEmpty && !path.hasPrefix("/") && !path.split(separator: "/").contains(".."), "Missing or invalid restore firmware path")
            _ = try archive.entry(path)
        }

        let fud = temporary.url.appending("fud_firmware")
        self.fudDirectory = fud
        let kernel = try Self.extractManifestFirmwareInputs(
            archive: archive,
            identity: identity,
            firmwareMachine: board.firmwareMachine,
            fudDirectory: fud,
            kernelDestination: temporary.url.appending("kernelcache.preflight")
        )
        self.preflightKernel = kernel

        let base = string(dict(dict(dict(identity["Manifest"])["BaseSystem"])["Info"])["Path"])
        recoveryImage = try RecoveryImage(archive: archive, member: base, profile: board.restore, commands: disk.commands, validateFirmware: {
            try AudioTunings.validate(deviceTree: system.tree)
            try board.firmware.validateRecovery(
                FirmwareValidationContext(
                    recovery: $0,
                    hardware: system.hardware,
                    resources: resources,
                    deviceTree: system.tree,
                    fud: fud,
                    kernel: kernel,
                    hostPrebootRestore: Self.hostPrebootRestore(for: system),
                    requireHostAndRestoreInputs: true,
                    commands: disk.commands
                ),
                events: events
            )
        }, events: events)
    }
    func extract(_ name: String, _ destination: URL) throws { try archive.extract(name, to: destination) }
    func extractPath(_ name: String, _ root: URL) throws { try extract(name, root.appending(name)) }
    func install(into part: DiskPartition, authenticatingWith current: InstalledOS, initialRecord: Stage2Record? = nil) throws -> InstalledOS {
        events(InstallEvent(.volumes)); let part = try disk.prepareVolumes(part)
        let found = try disk.operatingSystems(part, system: system); try require(found.count == 1, "Startup container must have exactly one volume group")
        let os = found[0]; installed = os
        guard let systemVolume = os.system, let prebootVolume = os.preboot, let recoveryVolume = os.recovery, let dataVolume = os.data else {
            throw InstallerError("Could not mount the new startup volumes")
        }
        let preboot = prebootVolume.appending(os.vgid), restore = preboot.appending(restorePath), cs = systemVolume.appending("System/Library/CoreServices")
        let stage2App = systemVolume.appending("Finish Installation.app")
        events(InstallEvent(.stage2App)); try copy(app, stage2App)
        let bootstrapRecord = Stage2Record(
            version: 1,
            vgid: os.vgid,
            prebootUUID: os.prebootUUID,
            name: initialRecord?.name ?? os.label,
            macOSPartitionUUID: current.partition.uuid,
            partitions: [SavedPartition(part)],
            ready: false,
            complete: false,
            boardProfileID: initialRecord?.boardProfileID ?? board.id,
            hardware: initialRecord?.hardware ?? system.hardware,
            developerMode: initialRecord?.developerMode
        )
        try write(JSONEncoder().encode(bootstrapRecord), to: stage2App.appending("Contents/Resources/stage2.json"))
        try Stage2Launcher.configure(app: stage2App, record: bootstrapRecord, board: board)
        var sysver = systemVersion; sysver["ProductUserVisibleVersion"] = string(sysver["ProductUserVisibleVersion"]) + " (stub)"
        stubInfo = ["board_profile": board.id, "vgid": os.vgid, "system_version": sysver, "manifest_info": ["build_number": dict(identity["Info"])["BuildNumber"] ?? "", "variant": board.restore.variant, "device_class": system.device, "board_id": identity["ApBoardID"] ?? "", "chip_id": identity["ApChipID"] ?? ""]]
        events(InstallEvent(.systemVolume)); try extractPath("usr/standalone/bootcaches.plist", systemVolume)
        try copy(resources.appending("logo.icns"), systemVolume.appending(".VolumeIcon.icns")); try mkdir(cs)
        try extract("PlatformSupport.plist", cs.appending("PlatformSupport.plist"))
        _ = try? disk.commands.run("/usr/bin/xattr", ["-wx", "com.apple.FinderInfo", "0000000000000000040000000000000000000000000000000000000000000000", systemVolume.path], input: nil)
        try require(systemVolume.path.withCString { gravity_bootable($0, 1) } == 1, "Failed to mark the new APFS system volume bootable")
        events(InstallEvent(.dataVolume)); try mkdir(dataVolume.appending("private/var/db/dslocal"))
        events(InstallEvent(.preboot)); try mkdir(restore)
        try writePlist(manifest, restore.appending("BuildManifest.plist")); installerData.append((restore.appending("BuildManifest.plist"), "BuildManifest.plist"))
        for name in ["SystemVersion.plist", "RestoreVersion.plist", "usr/standalone/bootcaches.plist"] { try extractPath(name, restore) }
        installerData.append((restore.appending("RestoreVersion.plist"), "RestoreVersion.plist"))
        events(InstallEvent(.bootability))
        try archive.extractTree("BootabilityBundle/Restore/Bootability", to: restore.appending("Bootability"))
        try extract("BootabilityBundle/Restore/Firmware/Bootability.dmg.trustcache", restore.appending("Bootability/Bootability.trustcache"))
        try archive.extractTree("Firmware/Manifests/restore/\(board.restore.variant)/", to: restore)
        events(InstallEvent(.restoreFirmware)); var copied = Set<String>()
        for (key, value) in dict(identity["Manifest"]).sorted(by: { $0.key < $1.key }) {
            if ["BaseSystem", "OS", "Ap,SystemVolumeCanonicalMetadata", "RestoreRamDisk", "RestoreTrustCache"].contains(key) || key.hasPrefix("Cryptex") { continue }
            let path = string(dict(dict(value)["Info"])["Path"])
            try require(!path.isEmpty, "Missing restore firmware path")
            if copied.insert(path).inserted { try extractPath(path, restore) }
            if path.hasPrefix("kernelcache.") { installerData.append((restore.appending(path), URL(fileURLWithPath: path).lastPathComponent)) }
        }
        try copyAdministrators(from: current, to: os)
        let restoreLink = systemVolume.appending(restorePath)
        if fm.fileExists(atPath: restoreLink.path) { try fm.removeItem(at: restoreLink) }
        try fm.createSymbolicLink(at: restoreLink, withDestinationURL: restore)
        events(InstallEvent(.recoveryVolume))
        let base = recoveryVolume.appending("\(os.vgid)/usr/standalone/firmware/arm64eBaseSystem.dmg")
        try APFSCompression.compress(source: recoveryImage.url, destination: base, crc: recoveryImage.crc, events: events)
        try writePlist(sysver, cs.appending("SystemVersion.plist")); installerData.append((cs.appending("SystemVersion.plist"), "SystemVersion.plist"))
        // App selection automatically enters stage2 whenever this record is present.
        // Match the stub's SystemVersion so macOS Recovery's minimum OS version check passes.
        try writePlist(Stage2Launcher.physicalMediaPlist(systemVersion: sysver), systemVolume.appending(".IAPhysicalMedia"))
        return os
    }
    func copyAdministrators(from current: InstalledOS, to target: InstalledOS) throws {
        events(InstallEvent(.administrators))
        guard let currentPreboot = current.preboot, let targetPreboot = target.preboot else {
            throw InstallerError("Preboot volume is not mounted for administrator authentication")
        }
        let source = currentPreboot.appending("\(current.vgid)/var/db/AdminUserRecoveryInfo.plist")
        let dest = targetPreboot.appending("\(target.vgid)/var/db/AdminUserRecoveryInfo.plist")
        if fm.fileExists(atPath: dest.path) { _ = try disk.commands.run("/usr/bin/chflags", ["noschg", dest.path], input: nil) }
        try copy(source, dest); _ = try disk.commands.run("/usr/bin/chflags", ["schg", dest.path], input: nil)
        installerData.append((dest, "AdminUserRecoveryInfo.plist"))
        let users = try plist(dest); var admins: [String: Any] = [:]
        for (name, info) in users { admins[name] = ["uid": dict(info)["GeneratedUID"] ?? "", "real_name": dict(info)["RealName"] ?? ""] }
        stubInfo["admin_users"] = admins
    }
    func collectFirmware(_ os: InstalledOS) throws -> URL {
        let root = temporary.url.appending("vendorfw"), raw = try TemporaryDirectory(prefix: "gravity-raw-firmware")
        guard let prebootVolume = os.preboot, let recoveryVolume = os.recovery else {
            throw InstallerError("Startup volumes are not mounted for firmware collection")
        }
        var kernel: URL?
        let restore = prebootVolume.appending("\(os.vgid)/\(restorePath)")
        for (_, value) in dict(identity["Manifest"]).sorted(by: { $0.key < $1.key }) {
            let info = dict(dict(value)["Info"]), path = string(info["Path"])
            if path.hasPrefix("kernelcache.") && kernel == nil { kernel = restore.appending(path) }
        }
        let recoverySource = fm.fileExists(atPath: recoveryImage.url.path)
            ? recoveryImage.url
            : recoveryVolume.appending("\(os.vgid)/usr/standalone/firmware/arm64eBaseSystem.dmg")
        let mount = try MountedRecovery(image: recoverySource, commands: disk.commands)
        let archive = temporary.url.appending("all_firmware.tar.gz")
        let context = FirmwareCollectionContext(recovery: mount.url, fud: fudDirectory, kernel: kernel, raw: raw.url, deviceTree: system.tree, hardware: system.hardware,
            resources: resources, restore: restore, restoreIdentity: identity,
            hostPrebootRestore: Self.hostPrebootRestore(for: system), commands: disk.commands)
        let alsTree = cachedALSTree ?? ALSCalibration.queryHostTree(commands: disk.commands)
        try FirmwarePipeline.collect(board: board, hardware: system.hardware, context: context, destination: root, archive: archive, commands: disk.commands, events: events, alsTree: alsTree)
        try mount.detach(); installerData.append((archive, "all_firmware.tar.gz")); return root
    }
    func collectInstallerData(_ target: URL) throws {
        events(InstallEvent(.installerData)); try mkdir(target)
        for (source, name) in installerData { try copy(source, target.appending(name)) }
        try write(jsonData(stubInfo), to: target.appending("stub_info.json"))
    }
}
