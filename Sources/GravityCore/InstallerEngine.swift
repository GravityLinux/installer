// SPDX-License-Identifier: GPL-2.0-only
import Foundation

/// The client-independent API. All disk work is serialized on this actor's
/// dedicated worker queue so blocking processes/polls never stall Swift's
/// cooperative thread pool.
public actor InstallerEngine {
    public let configuration: EngineConfiguration
    private let state: EngineState
    private let workerQueue = DispatchQueue(label: "org.gravitylinux.installer.engine")

    public init(
        configuration: EngineConfiguration,
        commands: CommandRunning = SystemCommands(),
        boards: BoardRegistry = .builtIn,
        events: @escaping EventSink = { _ in },
        powerStatus: @escaping @Sendable () throws -> PowerSourceStatus = { PowerSourceStatus.current() }
    ) {
        self.configuration = configuration
        self.state = EngineState(configuration: configuration, commands: commands, boards: boards, events: events, powerStatus: powerStatus)
    }

    private func perform<T: Sendable>(_ work: @escaping @Sendable (EngineState) throws -> T) async throws -> T {
        let state = self.state
        return try await withCheckedThrowingContinuation { continuation in
            workerQueue.async {
                do { continuation.resume(returning: try work(state)) }
                catch { continuation.resume(throwing: error) }
            }
        }
    }

    public func checkBoardSupport() async throws -> BoardPresentation { try await perform { try $0.checkBoardSupport() } }
    public func inspect() async throws -> Inspection { try await perform { try $0.inspect() } }
    public func availableSoftware() async throws -> [Software] { try await perform { try $0.availableSoftware() } }
    public func plan(_ selection: InstallSelection) async throws -> InstallPlan { try await perform { try $0.plan(selection) } }
    public func install(planID: String, credentials: Credentials) async throws { try await perform { try $0.install(planID: planID, credentials: credentials) } }
    public func stage2Status() async throws -> Stage2Status { try await perform { try $0.stage2Status() } }
    public func finalize(credentials: Credentials) async throws { try await perform { try $0.finalize(credentials: credentials) } }
    public func powerOff(restart: Bool) async throws { try await perform { try $0.powerOff(restart: restart) } }
    public func installReviewed(_ reviewed: InstallPlan, credentials: Credentials) async throws { try await perform { try $0.installReviewed(reviewed, credentials: credentials) } }
    public func maintainReviewed(_ reviewed: MaintenancePlan, credentials: Credentials) async throws { try await perform { try $0.maintainReviewed(reviewed, credentials: credentials) } }
    public func planMaintenance(installationID: String, operation: MaintenanceOperation) async throws -> MaintenancePlan {
        try await perform { try $0.planMaintenance(installationID: installationID, operation: operation) }
    }
    public func planMaintenance(installationID: String, operation: String) async throws -> MaintenancePlan {
        guard let op = MaintenanceOperation(rawValue: operation) else { throw InstallerError("Unknown maintenance operation") }
        return try await planMaintenance(installationID: installationID, operation: op)
    }
    public func maintain(planID: String, credentials: Credentials) async throws { try await perform { try $0.maintain(planID: planID, credentials: credentials) } }
    internal func plannedUninstallPartitionNames(installationID: String) async throws -> [String] {
        try await perform { try $0.plannedUninstallPartitionNames(installationID: installationID) }
    }
    public func collectHandoffBundle(destination: URL, ipsw: URL? = nil) async throws { try await perform { try $0.collectHandoffBundle(destination: destination, ipsw: ipsw) } }
    public func rebuildFirmware(source: URL, destination: URL, boardID: String? = nil) async throws {
        try await perform { try $0.rebuildFirmware(source: source, destination: destination, boardID: boardID) }
    }
}

private final class EngineState: @unchecked Sendable {
    let configuration: EngineConfiguration
    private let boards: BoardRegistry
    private let commands: CommandRunning
    private let events: EventSink
    private let powerStatus: @Sendable () throws -> PowerSourceStatus
    private let log: DiagnosticLog
    private var templates: [String: SoftwareTemplate] = [:]
    private var inspectedBoard: BoardProfile?
    private var plans: [String: (InstallPlan, String)] = [:]
    private var maintenancePlans: [String: MaintenancePlan] = [:]

    init(
        configuration: EngineConfiguration,
        commands: CommandRunning,
        boards: BoardRegistry,
        events: @escaping EventSink,
        powerStatus: @escaping @Sendable () throws -> PowerSourceStatus
    ) {
        self.configuration = configuration
        self.commands = commands
        self.boards = boards
        self.powerStatus = powerStatus
        let log = DiagnosticLog(destination: DiagnosticLog.destination(for: configuration))
        self.log = log
        self.events = { event in log.event(event); events(event) }
        log.record(.session(build: .current, configuration: configuration))
    }

    private func root() throws {
        try require(configuration.demo || geteuid() == 0, "Administrator authorization is required. Run this client with sudo, or authorize in the graphical app.")
    }

    func checkBoardSupport() throws -> BoardPresentation {
        if configuration.demo { return try demoBoard().presentation }
        if let url = configuration.stage2URL { return try Stage2Context(url, boards: boards, developer: configuration.boardDeveloper).board.presentation }
        let tree = try MacSystem.deviceTree(commands.run("/usr/sbin/ioreg", ["-alp", "IODeviceTree"], input: nil))
        return try boards.resolve(MacSystem.hardware(in: tree), developer: configuration.boardDeveloper).presentation
    }

    private struct Scan {
        let board: BoardProfile
        let system: MacSystem, disk: DiskManager, name: String, partitions: [DiskPartition], systems: [InstalledOS], current: InstalledOS
        var fingerprint: String {
            Data(([board.id, system.hardware.deviceClass, String(system.hardware.chipID), String(system.hardware.boardID)] + partitions.map { "\($0.name):\($0.offset):\($0.size):\($0.type):\($0.uuid)" }).joined(separator: "\n").utf8).sha256
        }
    }

    private func scan(readOnly: Bool = false) throws -> Scan {
        if !readOnly { try root() }
        events(InstallEvent(.inspecting))
        let system = try MacSystem(commands: commands, readOnly: readOnly)
        let board = try boards.resolve(system.hardware, developer: configuration.boardDeveloper)
        try system.validate(board: board, commands: commands)
        let disk = DiskManager(commands: commands)
        try disk.refresh()
        let name = try disk.systemDisk()
        let parts = try disk.partitions(name)
        try require(string(disk.disks[name]?["Content"]) == "GUID_partition_scheme", "The internal disk must use a GUID partition map")
        let systems = try parts.flatMap { try disk.operatingSystems($0, system: system, readOnly: readOnly) }
        let macOS = systems.filter { !$0.stub && !$0.version.isEmpty }
        let rootGroup = system.bootMode == "macOS" ? string(try disk.get(["info", "-plist", "/"])["APFSVolumeGroupID"]) : ""
        let matched = macOS.first { $0.vgid == system.bootUUID || $0.vgid == system.bootVGID || (!rootGroup.isEmpty && $0.vgid == rootGroup) }
        let current: InstalledOS?
        if system.bootMode == "macOS" {
            current = matched
        } else {
            current = matched ?? macOS.first { $0.vgid == system.defaultBoot } ?? (macOS.count == 1 ? macOS.first : nil)
        }
        guard let current else {
            let message = system.bootMode == "macOS"
                ? "Gravity Linux must be installed from a macOS installation on the internal disk, not an external drive."
                : "Could not identify the macOS installation used for machine-owner authentication. Start from your primary macOS installation or its paired recovery."
            throw InstallerError(message)
        }
        try MachineOwner.validateSessionOwners(
            accounts: current.administratorAccounts,
            volumeOwnerUUIDs: current.volumeOwnerUUIDs,
            loginUser: system.loginUser,
            bootMode: system.bootMode
        )
        let result = Scan(board: board, system: system, disk: disk, name: name, partitions: parts, systems: systems, current: current)
        log.recordOnce("hardware") { .hardware(system, board: board) }
        log.record(.disk(name: name, partitions: parts, systems: systems, current: current, fingerprint: result.fingerprint), deduplicate: true)
        return result
    }

    private func loadReleases(for board: BoardProfile) throws {
        templates = [:]
        events(InstallEvent(.metadata))
        templates = try ReleaseCatalog.candidates(
            ReleaseCatalog.fetch(configuration.catalogURL),
            board: board,
            developer: configuration.developer,
            repository: configuration.repositoryURL,
            experimental: configuration.experimentalImages,
            source: configuration.catalogURL
        )
        if configuration.developer && board.installationModes.contains(.bootloader) {
            templates[board.id + ":local:bootloader"] = .bootloaderOnly(bootObject: board.boot.stage1)
        }
        log.record(.catalog(source: configuration.catalogURL, softwareIDs: templates, storage: board.storage), deduplicate: true)
    }

    private func upfrontWorkingBufferBytes(for board: BoardProfile) -> Int64 {
        let cache = configuration.downloadCache != nil ? InstallPreflight.estimatedDownloadCacheBufferBytes : 0
        return board.restore.temporaryWorkingSpaceBytes + cache
    }

    private func targets(_ scan: Scan, workingBufferBytes: Int64) throws -> [StorageTarget] {
        var result: [StorageTarget] = []
        var includedFree: String?
        for (index, part) in scan.partitions.enumerated() where part.uuid == scan.current.partition.uuid {
            let adjacent = scan.partitions.indices.contains(index + 1) && scan.partitions[index + 1].free ? scan.partitions[index + 1] : nil
            let existing = adjacent.map { alignDown($0.size) } ?? 0
            includedFree = adjacent?.id
            let maximum = existing + (try scan.disk.maximumResize(part, reserveBytes: scan.board.storage.macOSReserveBytes, workingBufferBytes: workingBufferBytes))
            let free = int(part.container["CapacityFree"])
            var target = StorageTarget(id: part.id, name: scan.current.label, kind: "resize", totalBytes: part.size, freeBytes: free, maximumBytes: maximum)
            target.existingFreeBytes = existing
            let minInstallBytes = configuration.developer && scan.board.installationModes.contains(.bootloader) ? scan.board.storage.stubBytes : scan.board.storage.minimumLinuxBytes
            if maximum < minInstallBytes {
                let requiredFree = scan.board.storage.macOSReserveBytes + workingBufferBytes
                if free < requiredFree {
                    target.unavailableReason = "macOS has \(sizeText(free)) free. At least \(sizeText(requiredFree)) must remain free to keep macOS running and stage recovery files. Free space in macOS to enable this option."
                } else if scan.system.bootMode == "macOS",
                          let snapshots = try? InstallPreflight.timeMachineLocalSnapshots(commands: commands),
                          !snapshots.isEmpty {
                    target.unavailableReason = InstallPreflight.timeMachineSnapshotMessage(count: snapshots.count)
                } else if maximum < scan.board.storage.stubBytes {
                    target.unavailableReason = "APFS cannot currently shrink this volume enough for an installation. Free space or review local snapshots, then check again."
                }
            } else if scan.system.bootMode == "macOS", existing < minInstallBytes {
                if (try? InstallPreflight.validateFileVaultConversion(container: part.container, commands: commands)) == nil {
                    target.unavailableReason = "FileVault encryption or decryption is currently in progress on \(scan.current.label). Wait for conversion to finish before resizing macOS, then check again."
                }
            }
            result.append(target)
        }
        for part in scan.partitions where part.free && part.id != includedFree && part.size >= scan.board.storage.stubBytes {
            result.append(StorageTarget(id: part.id, name: "Available space after \(part.name)", kind: "free", totalBytes: part.size, freeBytes: part.size, maximumBytes: alignDown(part.size)))
        }
        return result
    }

    private func isAdjacentStub(_ os: InstalledOS, scan: Scan) -> Bool {
        let ordered = scan.partitions.filter { !$0.free }
        guard let macIndex = ordered.firstIndex(where: { $0.uuid == scan.current.partition.uuid }),
              let start = ordered.firstIndex(where: { $0.uuid == os.partition.uuid }) else { return false }
        return start == macIndex + 1
    }

    private func existingInstallations(in scan: Scan) -> [ExistingInstallation] {
        scan.systems.compactMap { os in
            guard os.stub else { return nil }
            if let resources = os.resources {
                let hasBoot = fm.fileExists(atPath: resources.appending("boot.bin").path)
                let recordURL = resources.appending("stage2.json")
                let record = try? JSONDecoder().decode(Stage2Record.self, from: Data(contentsOf: recordURL))
                guard hasBoot || record != nil else { return nil }
                let isIncomplete = record.map { !$0.ready } ?? false
                let canUninstall: Bool
                if let record, record.managedLayout {
                    canUninstall = (record.vgid == os.vgid) && !record.partitions.isEmpty && isAdjacentStub(os, scan: scan)
                } else {
                    let validLegacyRecord = record.map { $0.version == 1 && $0.vgid == os.vgid } ?? true
                    canUninstall = !isIncomplete && hasBoot && validLegacyRecord && isAdjacentStub(os, scan: scan) &&
                        ((try? dynamicUninstallPartitions(os, resources: resources, scan: scan)) != nil)
                }
                let canRepair = !isIncomplete && hasBoot
                let canUpgrade = !isIncomplete && hasBoot
                let needsFinalization = !isIncomplete && (record.map { !$0.complete } ?? !os.registered)
                return ExistingInstallation(
                    id: os.vgid,
                    name: os.label,
                    needsFinalization: needsFinalization,
                    canUninstall: canUninstall,
                    canRepair: canRepair,
                    canUpgrade: canUpgrade,
                    isIncomplete: isIncomplete
                )
            } else {
                // C1: After reboot, stub APFS volumes are normally unmounted. Surface
                // them from APFS metadata so Repair/Upgrade/Uninstall remain reachable.
                return ExistingInstallation(
                    id: os.vgid,
                    name: os.label,
                    needsFinalization: !os.registered,
                    canUninstall: isAdjacentStub(os, scan: scan),
                    canRepair: true,
                    canUpgrade: true,
                    isIncomplete: false
                )
            }
        }
    }

    func inspect() throws -> Inspection {
        if configuration.demo { var info = try demoInspection(); info.software = []; return info }
        let scan = try scan(readOnly: true)
        inspectedBoard = scan.board
        let existing = existingInstallations(in: scan)
        templates = [:]
        let filteredAdmins = scan.current.administrators.filter { $0 != "_mbsetupuser" }
        let orderedAdmins = filteredAdmins.isEmpty ? scan.current.administrators : filteredAdmins
        let defaultAdmin: String
        if geteuid() != 0 && orderedAdmins.contains(NSUserName()) {
            defaultAdmin = NSUserName()
        } else if !scan.system.loginUser.isEmpty && orderedAdmins.contains(scan.system.loginUser) {
            defaultAdmin = scan.system.loginUser
        } else {
            defaultAdmin = orderedAdmins[0]
        }
        let storageTargets = try targets(scan, workingBufferBytes: upfrontWorkingBufferBytes(for: scan.board) + InstallPreflight.backgroundWriteMarginBytes)
        log.record(.targets(storageTargets), deduplicate: true)
        return Inspection(
            model: scan.board.id,
            bootMode: scan.system.bootMode,
            administrator: defaultAdmin,
            administrators: orderedAdmins,
            administratorAccounts: scan.current.administratorAccounts,
            targets: storageTargets,
            software: [],
            existing: existing,
            board: scan.board.presentation,
            boardProfileID: scan.board.id,
            macOSReserveBytes: scan.board.storage.macOSReserveBytes,
            minimumInstallBytes: configuration.developer && scan.board.installationModes.contains(.bootloader) ? scan.board.storage.stubBytes : scan.board.storage.minimumLinuxBytes
        )
    }

    func availableSoftware() throws -> [Software] {
        if configuration.demo { return try demoInspection().software }
        if inspectedBoard == nil { _ = try inspect() }
        guard let board = inspectedBoard else { throw InstallerError("Inspect this Mac before choosing software.") }
        try loadReleases(for: board)
        return try templates.sorted { $0.key < $1.key }.map { try $0.value.software(id: $0.key, storage: board.storage) }
    }

    func plan(_ selection: InstallSelection) throws -> InstallPlan {
        if configuration.demo {
            let info = try demoInspection()
            guard let target = info.targets.first(where: { $0.id == selection.targetID }), let software = info.software.first(where: { $0.id == selection.softwareID }) else { throw InstallerError("Invalid demo selection") }
            let plan = try makePlan(selection, target: target, software: software, expandable: true)
            plans[plan.id] = (plan, "demo"); return plan
        }
        let scan = try scan(readOnly: true)
        guard let target = try targets(scan, workingBufferBytes: upfrontWorkingBufferBytes(for: scan.board)).first(where: { $0.id == selection.targetID }), let template = templates[selection.softwareID], selection.softwareID.hasPrefix(scan.board.id + ":") else {
            throw InstallerError("Your selection changed; check this Mac again")
        }
        var plan = try makePlan(selection, target: target, software: template.software(id: selection.softwareID, storage: scan.board.storage), expandable: template.expandable, layoutBytes: scan.board.storage.stubBytes + template.minimum)
        try powerStatus().validate()
        try InstallPreflight.validateTemporaryFreeSpace(requiredBytes: scan.board.restore.temporaryWorkingSpaceBytes)
        if scan.system.bootMode == "macOS" && target.shrinkBytes(for: plan.selection.bytes) > 0 {
            if let part = scan.partitions.first(where: { $0.id == target.id }) {
                try InstallPreflight.validateFileVaultConversion(container: part.container, commands: commands)
            }
        }
        plan.fingerprint = scan.fingerprint; plan.policyFingerprint = configuration.policyFingerprint
        log.record(.plan(plan, title: "plan"))
        plans.removeAll(); plans[plan.id] = (plan, scan.fingerprint); return plan
    }

    private func makePlan(_ selection: InstallSelection, target: StorageTarget, software: Software, expandable: Bool, layoutBytes: Int64? = nil) throws -> InstallPlan {
        var selection = selection; selection.bytes = alignDown(selection.bytes)
        selection.name = selection.name.trimmingCharacters(in: .whitespacesAndNewlines)
        try require(!selection.name.isEmpty && selection.name.utf8.count <= 64 && !selection.name.contains("/") && !selection.name.unicodeScalars.contains { $0.value < 32 }, "Choose a volume name of at most 64 bytes without slashes or control characters")
        let minimum = alignDown(software.minimumBytes)
        try require(target.canAllocate(selection.bytes, minimumBytes: software.minimumBytes), "Choose an installation size between \(sizeText(minimum)) and \(sizeText(target.maximumBytes))")
        let resize = target.shrinkBytes(for: selection.bytes), after = target.resizedMacOSBytes(for: selection.bytes)
        var structured: [PlanChange] = []
        let storageText = after.map { "Shrink \(target.name) from \(sizeText(target.totalBytes)) to \(sizeText($0))" } ?? "Use existing unallocated space"
        structured.append(PlanChange(kind: .storage, summary: storageText))
        if resize > 0 && target.unallocatedBytes > 0 {
            structured.append(PlanChange(kind: .existingSpace, summary: "Include all \(sizeText(target.unallocatedBytes)) of existing adjacent unallocated space"))
        }
        let unused = target.unusedBytes(for: selection.bytes)
        if unused > 0 {
            structured.append(PlanChange(kind: .unallocatedGap, summary: "Leave \(sizeText(unused)) unallocated before \(selection.name)"))
        }
        if software.mode == .linux {
            structured.append(PlanChange(kind: .partitions, summary: "Create the startup and Linux partitions for \(software.name)"))
            let fixed = layoutBytes ?? software.minimumBytes
            if !expandable && selection.bytes > fixed {
                structured.append(PlanChange(kind: .modeSummary, summary: "Leave \(sizeText(selection.bytes - fixed)) unallocated"))
            }
        } else {
            let modeLead = software.mode == .uefi ? "Create only the startup stub and EFI System Partition" : "Create only the startup stub"
            structured.append(PlanChange(kind: .modeSummary, summary: modeLead))
            structured.append(PlanChange(kind: .modeSummary, summary: "Leave \(sizeText(selection.bytes - software.minimumBytes)) unallocated for a future operating system"))
        }
        structured.append(PlanChange(kind: .bootSelection, summary: "Prepare paired recovery and select \(selection.name) in startup options"))
        return InstallPlan(id: UUID().uuidString, selection: selection, target: target, software: software, macOSAfterBytes: after, changes: structured.map(\.summary), structuredChanges: structured)
    }

    private func validate(_ credentials: Credentials, _ current: InstalledOS) throws {
        let validOwners = current.administratorAccounts.filter(\.volumeOwner).count
        let apfsAvailable = current.volumeOwnerUUIDs != nil
        log.note("stage1-auth-preflight", [("records", "\(current.administratorAccounts.count)"), ("owners", "\(validOwners)"), ("apfsListUsers", "\(apfsAvailable)")])
        try MachineOwner.validateCredentials(credentials, accounts: current.administratorAccounts, stage2: false)
        if !current.stub {
            do {
                try commands.authenticated("/usr/bin/dscl", ["/Local/Default", "-authonly", credentials.username], credentials: credentials)
                log.note("stage1-auth-password", [("result", "ok")])
            } catch {
                log.note("stage1-auth-password", [("result", "rejected")])
                throw InstallerError("Incorrect password for Mac owner account ‘\(credentials.username)’. Check your password (including Caps Lock and keyboard layout) and try again.")
            }
        }
    }

    private func describeFailure(_ error: Error) -> String {
        let context = log.lastContext
        let message: String
        if let installerError = error as? InstallerError {
            message = installerError.message
        } else {
            let ns = error as NSError
            let detail = ns.localizedFailureReason ?? ns.localizedDescription
            message = "\(detail) (\(ns.domain) code \(ns.code))"
        }
        let full = context.map { "Failed during \($0): \(message)" } ?? message
        log.failure(full)
        return full
    }

    func install(planID: String, credentials: Credentials) throws {
        guard let (plan, fingerprint) = plans[planID] else { throw InstallerError("This plan expired or was already used; review a new plan") }
        if configuration.demo {
            plans.removeValue(forKey: planID)
            for step in InstallStep.allCases.filter({ ![.complete, .check1TR, .externalPreboot, .securityPolicy, .registerBoot, .finish, .repair, .uninstall].contains($0) }) {
                events(InstallEvent(step, fraction: 0)); Thread.sleep(forTimeInterval: 0.08); events(InstallEvent(step, fraction: 1))
            }; return
        }
        try root()
        let lock = try MutationLock(); defer { withExtendedLifetime(lock) {} }
        let power = try PowerAssertion(); defer { withExtendedLifetime(power) {} }
        try powerStatus().validate()
        guard let template = templates[plan.selection.softwareID], let app = configuration.appBundle else { throw InstallerError("Install from the packaged app") }
        try require(fm.fileExists(atPath: app.appending("Contents/MacOS/gravity-installer").path), "The offline recovery app is missing")
        let first = try scan(); try require(first.fingerprint == fingerprint, "Disk layout changed after review; review a new plan")
        try require(first.system.bootMode == "macOS", "Begin a new installation from macOS. Use --stage2 in paired recovery to finish.")
        guard let firstPreboot = first.current.preboot else { throw InstallerError("macOS Preboot volume is not mounted") }
        try require(fm.isReadableFile(atPath: firstPreboot.appending("\(first.current.vgid)/var/db/AdminUserRecoveryInfo.plist").path), "macOS administrator recovery information is unreadable")
        try validate(credentials, first.current)

        guard let selectedFirst = first.partitions.first(where: { $0.id == plan.selection.targetID }),
              let targetFirst = try targets(first, workingBufferBytes: upfrontWorkingBufferBytes(for: first.board)).first(where: { $0.id == selectedFirst.id }) else {
            throw InstallerError("Selected space no longer exists")
        }
        try require(plan.selection.bytes <= targetFirst.maximumBytes, "Available space changed; review a smaller installation")
        try InstallPreflight.validateTemporaryFreeSpace(requiredBytes: first.board.restore.temporaryWorkingSpaceBytes)
        let plannedShrink = targetFirst.shrinkBytes(for: plan.selection.bytes)
        if plannedShrink > 0 {
            try InstallPreflight.validateFileVaultConversion(container: selectedFirst.container, commands: commands)
            let estimatedCache = configuration.downloadCache != nil ? InstallPreflight.estimatedDownloadCacheBufferBytes : 0
            try InstallPreflight.validateMacOSWorkingHeadroom(
                macOSFreeBytes: targetFirst.freeBytes,
                shrinkBytes: plannedShrink,
                macOSReserveBytes: first.board.storage.macOSReserveBytes,
                workingBufferBytes: first.board.restore.temporaryWorkingSpaceBytes,
                cacheReserveBytes: estimatedCache
            )
        }

        let stage1 = try Stage1Download.load(boot: first.board.boot, name: template.boot_object, repository: configuration.repositoryURL, events: events)
        events(InstallEvent(.package))
        let packageURL = try template.package.map { try resolvePackage($0) }
        let archive = try packageURL.map { try ZIPArchive($0, verifyCRC: !configuration.bypassImageChecks, cacheDirectory: configuration.downloadCache) }
        _ = try Data(contentsOf: configuration.resourceDirectory.appending("logo.icns"))
        try InstallPreflight.validateTemplatePreflight(
            template: template,
            selectionBytes: plan.selection.bytes,
            stubBytes: first.board.storage.stubBytes,
            archive: archive
        )

        let stub = try StubInstaller(system: first.system, disk: first.disk, board: first.board, resources: configuration.resourceDirectory, app: app, events: events, downloadCache: configuration.downloadCache)

        // Pre-download extras before mutating the disk and verify total EFI payload fits.
        var stagedExtras: [(URL, String)] = []
        var totalExtrasBytes: Int64 = 0
        if let extras = template.extras, !extras.isEmpty, template.mode != .bootloader {
            let stagingDir = stub.temporary.url.appending("extras")
            try mkdir(stagingDir)
            for value in extras {
                events(InstallEvent(.extras, detail: URL(string: value)?.lastPathComponent))
                guard let url = URL(string: value), url.scheme == "https" else { throw InstallerError("Extras require HTTPS") }
                let source = try HTTPRangeSource(url); let output = stagingDir.appending(url.lastPathComponent)
                fm.createFile(atPath: output.path, contents: nil); let handle = try FileHandle(forWritingTo: output); defer { try? handle.close() }
                var offset: Int64 = 0
                while offset < source.size {
                    let chunk = try source.read(offset: offset, count: Int(min(1_048_576, source.size - offset)))
                    try handle.write(contentsOf: chunk); offset += Int64(chunk.count)
                    events(InstallEvent(.extras, fraction: Double(offset) / Double(source.size)))
                }
                stagedExtras.append((output, url.lastPathComponent))
                totalExtrasBytes += source.size
            }
        }
        if let efiTemplate = template.layout.first(where: { $0.type.uppercased() == "EFI" }) {
            var estimatedEFIBytes = totalExtrasBytes
            if let source = efiTemplate.source, let archive {
                let prefix = source.hasSuffix("/") ? source : source + "/"
                for entry in archive.entries where entry.name.hasPrefix(prefix) {
                    estimatedEFIBytes += entry.size
                }
            }
            if efiTemplate.copy_firmware == true { estimatedEFIBytes += 32 * 1024 * 1024 }
            if efiTemplate.copy_installer_data == true { estimatedEFIBytes += 32 * 1024 * 1024 }
            try InstallPreflight.validateEFIPayloadSize(efiPartitionBytes: try efiTemplate.bytes, payloadBytes: estimatedEFIBytes)
        }
        let fresh = try scan(); try require(fresh.fingerprint == fingerprint, "Disk layout changed during downloads; review a new plan")
        let pendingCache = try InstallPreflight.pendingRemotePackageCacheBytes(
            template: template,
            archive: archive,
            packageURL: packageURL,
            hasCache: configuration.downloadCache != nil
        )
        guard let selected = fresh.partitions.first(where: { $0.id == plan.selection.targetID }),
              let target = try targets(fresh, workingBufferBytes: InstallPreflight.minimumRetainedWorkingSpaceBytes + pendingCache).first(where: { $0.id == selected.id }) else {
            throw InstallerError("Selected space no longer exists")
        }
        try require(plan.selection.bytes <= target.maximumBytes, "Available space changed; review a smaller installation")
        let shrinkFromFresh = target.shrinkBytes(for: plan.selection.bytes)
        if shrinkFromFresh > 0 {
            try InstallPreflight.validateFileVaultConversion(container: selected.container, commands: commands)
            try InstallPreflight.validateMacOSWorkingHeadroom(
                macOSFreeBytes: target.freeBytes,
                shrinkBytes: shrinkFromFresh,
                macOSReserveBytes: fresh.board.storage.macOSReserveBytes,
                workingBufferBytes: InstallPreflight.minimumRetainedWorkingSpaceBytes,
                cacheReserveBytes: pendingCache
            )
        }

        var didBeginMutation = false
        var effectiveSelectionBytes = plan.selection.bytes
        do {
            plans.removeValue(forKey: planID)
            var after = selected.name
            if let macOSBytes = target.resizedMacOSBytes(for: plan.selection.bytes) {
                didBeginMutation = true
                events(InstallEvent(.resize))
                do {
                    try fresh.disk.resizeContainer(selected.name, to: macOSBytes)
                } catch {
                    if let snapshots = try? InstallPreflight.timeMachineLocalSnapshots(commands: commands), !snapshots.isEmpty {
                        throw InstallerError("\(error.localizedDescription). \(InstallPreflight.timeMachineSnapshotMessage(count: snapshots.count))")
                    }
                    throw error
                }
                try fresh.disk.refresh()
                guard let free = try fresh.disk.partitions(fresh.name).first(where: { $0.free && $0.name == selected.name }) else { throw InstallerError("Resize completed but no adjacent free space was found; check the disk before continuing") }
                let alignmentTolerance: Int64 = 16 * 1024 * 1024
                try require(free.size + alignmentTolerance >= plan.selection.bytes, "The freed space is smaller than the reviewed installation")
                if free.size < plan.selection.bytes {
                    effectiveSelectionBytes = alignDown(free.size)
                }
                after = free.name
            } else if target.isResizable {
                try require(fresh.partitions.contains { $0.free && $0.name == selected.name && $0.size >= plan.selection.bytes }, "Adjacent unallocated space changed; review the installation again")
            }

            didBeginMutation = true
            events(InstallEvent(.createStub))
            let startup = try fresh.disk.addPartition(after: after, type: "apfs", label: plan.selection.name, size: fresh.board.storage.stubBytes, disk: fresh.name, leavingFreeBefore: target.unusedBytes(for: effectiveSelectionBytes))
            let initialRecord = Stage2Record(version: 1, vgid: "", prebootUUID: "", name: plan.selection.name, macOSPartitionUUID: fresh.current.partition.uuid, partitions: [SavedPartition(startup)], ready: false, complete: false, boardProfileID: fresh.board.id, hardware: fresh.system.hardware, developerMode: configuration.developer, administrator: credentials.username, administrators: fresh.current.administratorAccounts)
            let os: InstalledOS
            do {
                os = try stub.install(into: startup, authenticatingWith: fresh.current, initialRecord: initialRecord)
            } catch {
                // Best-effort cleanup of an orphaned stub APFS partition if stub.install failed before stage2.json was written.
                if let resources = stub.installed?.resources, !fm.fileExists(atPath: resources.appending("stage2.json").path) {
                    _ = try? fresh.disk.action(["apfs", "deleteContainer", startup.name])
                } else if stub.installed == nil {
                    _ = try? fresh.disk.action(["apfs", "deleteContainer", startup.name])
                }
                throw error
            }
            guard let systemVolume = os.system, let resources = os.resources else {
                throw InstallerError("Startup system volume is not mounted")
            }
            var record = Stage2Record(version: 1, vgid: os.vgid, prebootUUID: os.prebootUUID, name: plan.selection.name, macOSPartitionUUID: fresh.current.partition.uuid, partitions: [SavedPartition(startup)], ready: false, complete: false)
            record.developerMode = configuration.developer; record.boardProfileID = fresh.board.id; record.hardware = fresh.system.hardware
            record.administrator = credentials.username; record.administrators = fresh.current.administratorAccounts
            let stage2 = resources.appending("stage2.json")
            try write(JSONEncoder().encode(record), to: stage2)
            var parts: [DiskPartition] = [], previous = startup.name
            let expansion = template.expandable ? max(0, effectiveSelectionBytes - fresh.board.storage.stubBytes - (try template.minimum)) : 0
            for partition in template.layout {
                events(InstallEvent(.partition, detail: partition.name))
                let size = try partition.bytes + (partition.expand == true ? expansion : 0)
                let part = try fresh.disk.addPartition(after: previous, type: "%\(partition.type)%", label: "%noformat%", size: size, disk: fresh.name)
                parts.append(part); previous = part.name; record.partitions.append(SavedPartition(part))
                try write(JSONEncoder().encode(record), to: stage2)
                if partition.format == "fat" {
                    events(InstallEvent(.format))
                    fresh.disk.unmountForce(part.name)
                    let invalid = CharacterSet(charactersIn: "*?/\\|,;:+=<>[]\".")
                    let label = (partition.name + " - " + plan.selection.name).components(separatedBy: invalid).joined().folding(options: .diacriticInsensitive, locale: Locale(identifier: "en_US_POSIX")).filter { $0.isASCII }
                    var args = ["-F", "32", "-v", String(label.prefix(11))]
                    if let id = partition.volume_id { args += ["-I", id] }; args.append("/dev/r" + part.name)
                    _ = try commands.run("/sbin/newfs_msdos", args, input: nil)
                }
            }
            try fresh.disk.refresh()
            let currentParts = try fresh.disk.partitions(fresh.name)
            parts = try parts.map { saved in
                let matches = currentParts.filter { !$0.free && $0.uuid == saved.uuid && $0.type == saved.type && $0.size == saved.size }
                try require(matches.count == 1, "A new installation partition changed before writing its image")
                return matches[0]
            }
            let firmware = try template.layout.contains { $0.copy_firmware == true } ? stub.collectFirmware(os) : nil
            var idata: [URL] = []
            var mountedPartitions: [String] = []
            func mountPartition(_ name: String) throws -> URL {
                let url = try fresh.disk.mount(name)
                if !mountedPartitions.contains(name) { mountedPartitions.append(name) }
                return url
            }
            if let icon = template.icon { try archive?.extract(icon, to: systemVolume.appending(".VolumeIcon.icns")) }
            for (partition, part) in zip(template.layout, parts) {
                if let image = partition.image, let archive {
                    let help = configuration.bypassImageChecks ? "Writing the selected Linux image. Image checksum verification was disabled in Developer Options." : nil
                    events(InstallEvent(.systemImage, detail: partition.name, help: help)); let entry = try archive.entry(image)
                    try require(entry.size <= part.size && entry.size % 4096 == 0, "Linux image exceeds its partition or is not aligned to 4 KiB")
                    fresh.disk.unmountForce(part.name)
                    let writer = try AlignedDeviceWriter(path: "/dev/r" + part.name, label: partition.name)
                    try archive.stream(entry, progress: { self.events(InstallEvent(.systemImage, fraction: $0, detail: partition.name, help: help)) }) { try writer.write($0) }
                    try writer.finish()
                }
                if let source = partition.source, let archive {
                    events(InstallEvent(.systemFiles, detail: partition.name)); try archive.extractTree(source, to: mountPartition(part.name))
                }
                if partition.copy_firmware == true, let firmware { try copy(firmware, mountPartition(part.name).appending("vendorfw")) }
                if partition.copy_installer_data == true { let dest = try mountPartition(part.name).appending("gravity"); try mkdir(dest); idata.append(dest) }
            }
            let efi = parts.first { $0.type == "EFI" }
            if !stagedExtras.isEmpty, template.mode != .bootloader {
                guard let efi else { throw InstallerError("Additional files require an EFI partition") }
                let dest = try mountPartition(efi.name).appending("gravity/extras"); try mkdir(dest)
                for (stagedURL, filename) in stagedExtras {
                    events(InstallEvent(.extras, detail: filename))
                    try copy(stagedURL, dest.appending(filename))
                }
            }
            events(InstallEvent(.bootObject)); var variables: [String] = []
            if let efi { variables.append("chosen.gravity,efi-system-partition=\(efi.uuid.lowercased())") }
            if let next = template.next_object, template.mode != .bootloader {
                guard let efi else { throw InstallerError("Chainloading requires an EFI partition") }
                variables.append("chainload=\(efi.uuid.lowercased());\(next)")
            }
            try write(BootObject.build(stage1, variables: variables, alignment: fresh.board.boot.registration.alignment), to: resources.appending("boot.bin"))
            var finishedRecord = record; finishedRecord.ready = true
            for dest in idata {
                try stub.collectInstallerData(dest)
                try write(JSONEncoder().encode(finishedRecord), to: dest.appending("installation.json"))
            }
            record = finishedRecord; try write(JSONEncoder().encode(record), to: stage2)
            try prepareBoot(os, credentials: credentials, recovery: false)
            for dest in idata { if let url = log.url { try? copy(url, dest.appending("installer.log")) } }
            // Flush all dirty buffers and cleanly unmount newly written partitions
            // (notably the FAT32 EFI partition) so even a forced power-off into 1TR
            // cannot leave graviton/boot.bin or FAT metadata unflushed.
            sync()
            for partName in mountedPartitions {
                fresh.disk.unmountCleanly(partName)
            }
            sync()
            events(InstallEvent(.restart, fraction: 1))
        } catch {
            throw InstallerError(describeFailure(error), didBeginMutation: didBeginMutation)
        }
    }

    private func resolvePackage(_ name: String) throws -> URL {
        try ReleaseCatalog.packageURL(name, repository: configuration.repositoryURL)
    }

    private func prepareBoot(_ os: InstalledOS, credentials: Credentials, recovery: Bool) throws {
        guard let systemVolume = os.system else { throw InstallerError("Startup system volume is not mounted") }
        _ = try StartupVolume(system: systemVolume, group: os.vgid, name: os.label)
            .prepareRecovery(credentials: credentials, recovery: recovery, commands: commands, events: events) { selected in
                let observed = UUID(uuidString: selected.selectedGroup)?.uuidString ?? "unavailable"
                let matches = selected.targetGroup.caseInsensitiveCompare(selected.selectedGroup) == .orderedSame
                log.note("startup-selection", [("target", selected.targetGroup), ("selected", observed), ("system", selected.device), ("matches", "\(matches)")])
            }
    }

    func stage2Status() throws -> Stage2Status {
        if configuration.demo {
            let demoAdmin = AdministratorAccount(username: "demo", realName: "Demo User", uid: "DEMO-UID", volumeOwner: true)
            let demoCommands = [
                "/usr/bin/bputil -nc -v 00000000-0000-0000-0000-000000000000",
                "/usr/bin/kmutil configure-boot -c '/Volumes/Gravity Linux/Finish Installation.app/Contents/Resources/boot.bin' -v '/Volumes/Gravity Linux'",
                "/sbin/mount -u -w '/Volumes/Gravity Linux'",
                "/bin/mv -f '/Volumes/Gravity Linux/System/Library/CoreServices/SystemVersion-disabled.plist' '/Volumes/Gravity Linux/System/Library/CoreServices/SystemVersion.plist'",
                "/bin/mv '/Volumes/Gravity Linux/.IAPhysicalMedia' '/Volumes/Gravity Linux/IAPhysicalMedia-disabled.plist'",
                "/sbin/reboot",
            ]
            return Stage2Status(name: "Gravity Linux", ready: true, in1TR: true, paired: true, complete: false, board: try demoBoard().presentation, boardProfileID: try demoBoard().id, administrator: "demo", administrators: [demoAdmin], manualCommands: demoCommands)
        }
        guard let url = configuration.stage2URL else { throw InstallerError("Pass --stage2 with the installed stage2.json path") }
        let context = try Stage2Context(url, boards: boards, developer: configuration.boardDeveloper)
        let (accounts, ownerSource) = context.ownerAccountsWithSource(commands: commands)
        let defaultAdmin = context.defaultAdministrator(accounts: accounts)
        let validOwners = accounts.filter(\.volumeOwner).count
        let manualCommands = context.manualCommands()
        if geteuid() != 0 {
            log.note("stage2-status", [("ready", "\(context.record.ready)"), ("in1TR", "false"), ("paired", "false"), ("complete", "\(context.record.complete)"), ("ownerSource", ownerSource), ("owners", "\(validOwners)"), ("hasDefaultAdmin", "\(!defaultAdmin.isEmpty)")])
            return Stage2Status(name: context.record.name, ready: context.record.ready, in1TR: false, paired: false, complete: context.record.complete, board: context.board.presentation, boardProfileID: context.board.id, developerMode: context.record.developerMode == true, administrator: defaultAdmin, administrators: accounts, manualCommands: manualCommands)
        }
        log.command(ShellCommand.format("/usr/bin/bputil", ["-d", "-v", context.record.vgid]))
        let policy = try context.status(commands: commands)
        let in1TR = MacSystem.environment(policy) == "one true recoveryOS"
        let paired = policy.contains(": Paired")
        log.note("stage2-status", [("ready", "\(context.record.ready)"), ("in1TR", "\(in1TR)"), ("paired", "\(paired)"), ("complete", "\(context.record.complete)"), ("ownerSource", ownerSource), ("owners", "\(validOwners)"), ("hasDefaultAdmin", "\(!defaultAdmin.isEmpty)")])
        return Stage2Status(name: context.record.name, ready: context.record.ready, in1TR: in1TR, paired: paired, complete: context.record.complete, board: context.board.presentation, boardProfileID: context.board.id, developerMode: context.record.developerMode == true, administrator: defaultAdmin, administrators: accounts, manualCommands: manualCommands)
    }

    func finalize(credentials: Credentials) throws {
        if configuration.demo {
            let demoSteps: [(InstallStep, String?)] = [
                (.check1TR, "/usr/bin/bputil -d -v 00000000-0000-0000-0000-000000000000"),
                (.securityPolicy, "/usr/bin/bputil -nc -v 00000000-0000-0000-0000-000000000000"),
                (.registerBoot, "/usr/bin/kmutil configure-boot -c '/Volumes/Gravity Linux/Finish Installation.app/Contents/Resources/boot.bin' -v '/Volumes/Gravity Linux'"),
                (.finish, "/sbin/mount -u -w '/Volumes/Gravity Linux'"),
                (.complete, nil),
            ]
            for (step, cmd) in demoSteps {
                events(InstallEvent(step))
                if let cmd { events(InstallEvent(step, command: cmd)) }
                Thread.sleep(forTimeInterval: 0.2)
            }
            return
        }
        try root(); guard let url = configuration.stage2URL else { throw InstallerError("No stage2 configuration") }
        let lock = try MutationLock(); defer { withExtendedLifetime(lock) {} }
        let power = try PowerAssertion(); defer { withExtendedLifetime(power) {} }
        try powerStatus().validate()
        do {
            try Stage2Context(url, boards: boards, developer: configuration.boardDeveloper).finalize(commands: commands, credentials: credentials, events: events) { category, fields in
                self.log.note(category, fields)
            }
        } catch {
            let mutated = (error as? InstallerError)?.didBeginMutation ?? false
            throw InstallerError(describeFailure(error), didBeginMutation: mutated)
        }
    }

    func powerOff(restart: Bool) throws {
        if configuration.demo { return }; try root()
        let lock = try MutationLock(); defer { withExtendedLifetime(lock) {} }
        _ = try commands.run("/sbin/shutdown", [restart ? "-r" : "-h", "now"], input: nil)
    }

    private func demoBoard() throws -> BoardProfile {
        if let board = boards.availableProfiles(developer: configuration.boardDeveloper).first { return board }
        guard let board = boards.profiles.first else { throw InstallerError("No boards are registered") }
        return try boards.profile(id: board.id, developer: configuration.boardDeveloper)
    }

    private func demoInspection() throws -> Inspection {
        let board = try demoBoard()
        var software = ["KDE Plasma", "GNOME", "Sway", "Minimal", "UEFI only"].enumerated().map {
            Software(id: "demo-\($0.offset)", name: $0.element, minimumBytes: $0.offset == 4 ? board.storage.stubBytes + alignUp(500_000_000) : board.storage.minimumLinuxBytes,
                     recommendedBytes: board.storage.minimumLinuxBytes, developer: false, mode: $0.offset == 4 ? .uefi : .linux)
        }.filter { board.installationModes.contains($0.mode) }
        if configuration.developer { software.append(try SoftwareTemplate.bootloaderOnly.software(id: "demo-bootloader", storage: board.storage)) }
        let demoWorking = upfrontWorkingBufferBytes(for: board) + InstallPreflight.backgroundWriteMarginBytes
        return Inspection(model: board.presentation.productNumber, bootMode: "macOS", administrator: "demo", administrators: ["demo"],
            administratorAccounts: [AdministratorAccount(username: "demo", realName: "Demo User", uid: "DEMO-UID", volumeOwner: true)],
            targets: [StorageTarget(id: "demo-storage", name: "Macintosh HD", kind: "resize", totalBytes: 494_000_000_000, freeBytes: 352_000_000_000, maximumBytes: alignDown(352_000_000_000 - board.storage.macOSReserveBytes - demoWorking))],
            software: software, existing: [], board: board.presentation, boardProfileID: board.id, macOSReserveBytes: board.storage.macOSReserveBytes,
            minimumInstallBytes: configuration.developer ? board.storage.stubBytes : board.storage.minimumLinuxBytes)
    }

    func installReviewed(_ reviewed: InstallPlan, credentials: Credentials) throws {
        let fresh = try loggingFailure {
            try root()
            log.record(.plan(reviewed, title: "reviewed plan (from client)"))
            _ = try inspect(); _ = try availableSoftware()
            let fresh = try plan(reviewed.selection)
            try requireSameReview(reviewed.reviewDifferences(from: fresh), "The installation plan changed after review", next: "Review it again before installing.")
            return fresh
        }
        try install(planID: fresh.id, credentials: credentials)
    }

    func maintainReviewed(_ reviewed: MaintenancePlan, credentials: Credentials) throws {
        let fresh = try loggingFailure {
            try root()
            let fresh = try planMaintenance(installationID: reviewed.installationID, operation: reviewed.operation)
            try requireSameReview(reviewed.reviewDifferences(from: fresh), "The maintenance plan changed after review", next: "Review it again before continuing.")
            return fresh
        }
        try maintain(planID: fresh.id, credentials: credentials)
    }

    /// Logs errors from steps that run before `install`/`maintain` take over their own failure reporting.
    private func loggingFailure<T>(_ work: () throws -> T) throws -> T {
        do { return try work() } catch { log.failure(error.localizedDescription); throw error }
    }

    private func requireSameReview(_ differences: [ReviewDifference], _ problem: String, next: String) throws {
        guard !differences.isEmpty else { return }
        log.record(.reviewMismatch(differences))
        throw InstallerError("\(problem) (\(differences.fieldSummary)). \(next)")
    }

    private func expandableStubSize(for os: InstalledOS, in scan: Scan) -> Int64? {
        let targetSize = scan.board.storage.stubBytes
        guard os.partition.size < targetSize else { return nil }
        guard let idx = scan.partitions.firstIndex(where: { !$0.free && $0.uuid == os.partition.uuid }),
              scan.partitions.indices.contains(idx + 1),
              scan.partitions[idx + 1].free else { return nil }
        let available = alignDown(os.partition.size + scan.partitions[idx + 1].size)
        let expanded = min(targetSize, available)
        return expanded > os.partition.size ? expanded : nil
    }

    func planMaintenance(installationID: String, operation: MaintenanceOperation) throws -> MaintenancePlan {
        try require(!configuration.demo, "Maintenance is unavailable in demo mode")
        let scan = try scan(readOnly: true)
        guard let os = scan.systems.first(where: { $0.vgid == installationID && $0.stub }) else { throw InstallerError("Installation not found") }
        var temporaryMount = false
        var resources = os.resources
        if resources == nil, let mounted = try? scan.disk.mountReadOnly(os.systemDevice) {
            temporaryMount = true
            resources = mounted.appending("Finish Installation.app/Contents/Resources")
        }
        defer {
            if temporaryMount { _ = try? scan.disk.action(["unmount", os.systemDevice]) }
        }
        if let resources {
            let record = try? JSONDecoder().decode(Stage2Record.self, from: Data(contentsOf: resources.appending("stage2.json")))
            if operation == .uninstall {
                _ = try uninstallPartitions(os, resources: resources, scan: scan)
            } else {
                try require(record?.ready != false, "This incomplete installation cannot be repaired or upgraded; uninstall it first.")
                try require(fm.fileExists(atPath: resources.appending("boot.bin").path), "The installed boot object is missing; uninstall this installation first.")
            }
        } else if operation == .uninstall {
            try require(isAdjacentStub(os, scan: scan), "Only an adjacent, unchanged installation can be removed automatically")
        }
        let changes: [String]
        switch operation {
        case .uninstall:
            changes = ["Permanently delete \(os.label), including its Linux files and settings", "Restore macOS as the default startup volume", "Return adjacent free space to \(scan.current.label)"]
        case .upgrade, .repair:
            var upgradeChanges = ["Refresh machine-owner authentication for \(os.label)"]
            if let expanded = expandableStubSize(for: os, in: scan) {
                upgradeChanges.append("Expand startup container from \(sizeText(os.partition.size)) to \(sizeText(expanded))")
            }
            upgradeChanges.append("Replace Graviton stage 1 from the release server, preserving its boot variables")
            upgradeChanges.append("Select \(os.label) for startup and finish in paired recovery")
            changes = upgradeChanges
        }
        let plan = MaintenancePlan(id: UUID().uuidString, installationID: installationID, operation: operation, changes: changes, fingerprint: scan.fingerprint)
        maintenancePlans.removeAll(); maintenancePlans[plan.id] = plan; return plan
    }

    func plannedUninstallPartitionNames(installationID: String) throws -> [String] {
        let scan = try scan(readOnly: true)
        guard let os = scan.systems.first(where: { $0.vgid == installationID && $0.stub }) else { throw InstallerError("Installation not found") }
        var temporaryMount = false
        var resources = os.resources
        if resources == nil, let mounted = try? scan.disk.mountReadOnly(os.systemDevice) {
            temporaryMount = true
            resources = mounted.appending("Finish Installation.app/Contents/Resources")
        }
        defer {
            if temporaryMount { _ = try? scan.disk.action(["unmount", os.systemDevice]) }
        }
        return try uninstallPartitions(os, resources: resources, scan: scan).map(\.name)
    }

    private func bootEFIUUID(in bootData: Data) throws -> String? {
        let vars = try BootObject.variables(bootData)
        for entry in vars {
            for prefix in ["chosen.gravity,efi-system-partition=", "chosen.asahi,efi-system-partition="] {
                if entry.hasPrefix(prefix) {
                    let value = String(entry.dropFirst(prefix.count)).trimmingCharacters(in: .whitespacesAndNewlines)
                    if UUID(uuidString: value) != nil { return value }
                }
            }
        }
        for entry in vars where entry.hasPrefix("chainload=") {
            let value = String(entry.dropFirst("chainload=".count)).split(separator: ";", maxSplits: 1).first.map(String.init) ?? ""
            if UUID(uuidString: value) != nil { return value }
        }
        return nil
    }

    /// Verify that the Stage 2 image on the EFI partition supports nosptm Mach-O / CTXR-D
    /// before replacing Stage 1 with a Mach-O boot object.
    private func validateStage2ForMachOUpgrade(variables: [String], scan: Scan) throws {
        guard let target = BootObject.chainloadTarget(in: variables) else { return }
        guard let efiPart = scan.partitions.first(where: { !$0.free && $0.uuid.caseInsensitiveCompare(target.uuid) == .orderedSame }) else {
            throw InstallerError("Could not find the EFI partition (\(target.uuid)) to verify Linux Stage 2 bootloader compatibility. Boot into Gravity Linux and run 'sudo dnf upgrade' before upgrading startup firmware.")
        }
        var mountedViaDiskutil = false
        var tempMountURL: URL?
        let mountURL: URL
        if let info = try? scan.disk.get(["info", "-plist", efiPart.name]),
           case let existingPath = string(info["MountPoint"]),
           !existingPath.isEmpty {
            mountURL = URL(fileURLWithPath: existingPath)
        } else if let url = try? scan.disk.mountReadOnly(efiPart.name) {
            mountURL = url
            mountedViaDiskutil = true
        } else {
            let tmpDir = fm.temporaryDirectory.appendingPathComponent("gravity-efi-\(UUID().uuidString)", isDirectory: true)
            if (try? fm.createDirectory(at: tmpDir, withIntermediateDirectories: true)) != nil,
               (try? commands.run("/sbin/mount_msdos", ["-o", "rdonly", "/dev/" + efiPart.name, tmpDir.path], input: nil)) != nil {
                mountURL = tmpDir
                tempMountURL = tmpDir
            } else {
                try? fm.removeItem(at: tmpDir)
                do {
                    mountURL = try scan.disk.mount(efiPart.name)
                    mountedViaDiskutil = true
                } catch {
                    throw InstallerError("Could not mount the EFI partition (\(efiPart.name)) to verify Linux Stage 2 bootloader compatibility: \(describeFailure(error)).")
                }
            }
        }
        defer {
            if let tmpDir = tempMountURL {
                _ = try? commands.run("/sbin/umount", [tmpDir.path], input: nil)
                try? fm.removeItem(at: tmpDir)
            } else if mountedViaDiskutil {
                scan.disk.unmountCleanly(efiPart.name)
            }
        }

        var candidates = [target.path]
        for fallback in ["graviton/boot.bin", "m1n1/boot.bin"] where !candidates.contains(fallback) {
            candidates.append(fallback)
        }
        var matched: (path: String, url: URL)?
        for relative in candidates {
            let url = mountURL.appending(relative)
            var isDir: ObjCBool = false
            if fm.fileExists(atPath: url.path, isDirectory: &isDir), !isDir.boolValue {
                matched = (relative, url)
                break
            }
        }
        guard let found = matched else {
            throw InstallerError("Could not find the Linux Stage 2 bootloader (\(target.path)) on the EFI partition (\(efiPart.name)); refusing to upgrade startup firmware.")
        }
        let stage2Data = try Data(contentsOf: found.url)
        try require(
            BootObject.stage2SupportsMachO(stage2Data),
            "The Linux Stage 2 bootloader (\(found.path)) on this installation is too old for the updated Mach-O stage 1 firmware. Boot into Gravity Linux and run 'sudo dnf upgrade' first, then run Repair or upgrade firmware again from macOS."
        )
    }

    /// Dynamically discovers partitions for legacy installations (created before
    /// `stage2.json` existed, or repaired with `managedLayout == false`) by
    /// verifying adjacency to macOS and matching `boot.bin`'s EFI UUID.
    private func dynamicUninstallPartitions(_ os: InstalledOS, resources: URL, scan: Scan) throws -> [DiskPartition] {
        let ordered = scan.partitions.filter { !$0.free }
        guard let macIndex = ordered.firstIndex(where: { $0.uuid == scan.current.partition.uuid }),
              let start = ordered.firstIndex(where: { $0.uuid == os.partition.uuid }),
              start == macIndex + 1 else {
            throw InstallerError("Only an adjacent, unchanged installation can be removed automatically")
        }
        let bootURL = resources.appending("boot.bin")
        guard fm.fileExists(atPath: bootURL.path) else {
            throw InstallerError("Uninstall could not verify the legacy installation boot object")
        }
        let efiUUID = try bootEFIUUID(in: try Data(contentsOf: bootURL))
        var selected: [DiskPartition] = [ordered[start]]
        if let efiUUID {
            let efiIndex = start + 1
            guard ordered.indices.contains(efiIndex),
                  ordered[efiIndex].type == "EFI",
                  ordered[efiIndex].uuid.caseInsensitiveCompare(efiUUID) == .orderedSame else {
                throw InstallerError("The EFI partition adjacent to \(os.label) does not match its boot configuration; automatic uninstall cannot continue")
            }
            selected.append(ordered[efiIndex])
            var cursor = efiIndex + 1
            while ordered.indices.contains(cursor), ["Linux Filesystem", "Linux"].contains(ordered[cursor].type) {
                selected.append(ordered[cursor])
                cursor += 1
            }
        }
        try require(
            selected.allSatisfy { !$0.uuid.isEmpty && $0.uuid != scan.current.partition.uuid && $0.type != "Apple_APFS_ISC" },
            "Invalid dynamically discovered installation partitions"
        )
        return selected
    }

    private func uninstallPartitions(_ os: InstalledOS, resources: URL?, scan: Scan) throws -> [DiskPartition] {
        guard let resources else { throw InstallerError("Startup system volume is not mounted") }
        let recordURL = resources.appending("stage2.json")
        guard fm.fileExists(atPath: recordURL.path) else {
            return try dynamicUninstallPartitions(os, resources: resources, scan: scan)
        }
        let record = try JSONDecoder().decode(Stage2Record.self, from: Data(contentsOf: recordURL))
        if !record.managedLayout {
            try require(record.version == 1 && record.vgid == os.vgid, "Invalid installation record")
            return try dynamicUninstallPartitions(os, resources: resources, scan: scan)
        }
        try require(
            record.version == 1 && record.managedLayout && record.vgid == os.vgid &&
            record.macOSPartitionUUID == scan.current.partition.uuid && !record.partitions.isEmpty,
            "Uninstall requires a complete partition manifest from this Swift installer"
        )
        var selected: [DiskPartition] = []
        for saved in record.partitions {
            try require(!saved.uuid.isEmpty && saved.uuid != scan.current.partition.uuid, "Invalid installation partition manifest")
            let matches = scan.partitions.filter { !$0.free && $0.uuid == saved.uuid && $0.type == saved.type && $0.size == saved.bytes }
            try require(matches.count == 1, "An installation partition changed; automatic uninstall cannot continue")
            try require(matches[0].type != "Apple_APFS_ISC", "Invalid installation partition manifest")
            selected.append(matches[0])
        }
        try require(selected[0].uuid == os.partition.uuid && Set(selected.map(\.uuid)).count == selected.count, "Invalid installation partition manifest")
        let ordered = scan.partitions.filter { !$0.free }
        guard let macIndex = ordered.firstIndex(where: { $0.uuid == scan.current.partition.uuid }),
              let start = ordered.firstIndex(where: { $0.uuid == os.partition.uuid }) else {
            throw InstallerError("Invalid disk order")
        }
        try require(start == macIndex + 1 && start + selected.count <= ordered.count && Array(ordered[start..<(start + selected.count)]).map(\.uuid) == selected.map(\.uuid),
            "Only an adjacent, unchanged installation can be removed automatically")
        try require(selected.dropFirst().allSatisfy { ["EFI", "Linux Filesystem", "Linux"].contains($0.type) }, "Unrecognized installation partition type")
        return selected
    }

    func maintain(planID: String, credentials: Credentials) throws {
        guard let plan = maintenancePlans[planID] else { throw InstallerError("Review a new maintenance plan") }
        try root()
        let lock = try MutationLock(); defer { withExtendedLifetime(lock) {} }
        let power = try PowerAssertion(); defer { withExtendedLifetime(power) {} }
        try powerStatus().validate()
        let scan = try scan(); try require(scan.fingerprint == plan.fingerprint, "Disk layout changed; review the operation again")
        guard let os = scan.systems.first(where: { $0.vgid == plan.installationID && $0.stub }) else { throw InstallerError("Installation not found") }
        try validate(credentials, scan.current)

        if plan.operation == .uninstall {
            let parts = try uninstallPartitions(os, resources: os.resources, scan: scan)
            try require(scan.system.bootMode == "macOS", "Uninstall must be run from macOS")
            if let macPart = scan.partitions.first(where: { $0.uuid == scan.current.partition.uuid }) {
                try InstallPreflight.validateFileVaultConversion(container: macPart.container, commands: commands)
            }
            maintenancePlans.removeValue(forKey: planID)
            events(InstallEvent(.defaultBoot, title: "Restoring macOS as startup disk"))
            _ = try commands.run("/usr/sbin/bless", ["--setBoot", "--device", "/dev/" + scan.current.systemDevice, "--user", credentials.username, "--stdinpass"], input: Data(credentials.password.utf8))
            do {
                for part in parts.reversed() {
                    try scan.disk.refresh()
                    let matches = try scan.disk.partitions(scan.name).filter { !$0.free && $0.uuid == part.uuid && $0.type == part.type && $0.size == part.size }
                    try require(matches.count == 1, "Partition identity changed during uninstall")
                    var target = matches[0]
                    events(InstallEvent(.uninstall, detail: target.name))
                    if target.type == "Apple_APFS" {
                        _ = try scan.disk.action(["apfs", "deleteContainer", target.name])
                        try scan.disk.refresh()
                        let afterDelete = try scan.disk.partitions(scan.name)
                        let converted = afterDelete.filter { !$0.free && $0.offset == target.offset && $0.size == target.size }
                        if converted.count == 1 {
                            target = converted[0]
                        } else if converted.isEmpty && afterDelete.contains(where: { $0.free && $0.offset <= target.offset && ($0.offset + $0.size) >= (target.offset + target.size) }) {
                            // Modern macOS `apfs deleteContainer` removes the partition directly to free space.
                            continue
                        } else {
                            throw InstallerError("Could not verify removal of the deleted APFS container")
                        }
                    }
                    _ = try scan.disk.action(["eraseVolume", "free", "none", target.name])
                }
                try scan.disk.refresh()
                guard let macOS = try scan.disk.partitions(scan.name).first(where: { $0.uuid == scan.current.partition.uuid }) else {
                    throw InstallerError("Could not identify macOS after removing Linux")
                }
                _ = try scan.disk.action(["apfs", "resizeContainer", macOS.name, "0"])
                return
            } catch {
                throw InstallerError(describeFailure(error), didBeginMutation: true)
            }
        }

        guard let systemVolume = os.system, let prebootVolume = os.preboot, let resources = os.resources else {
            throw InstallerError("Startup volumes are not mounted")
        }
        guard let currentPreboot = scan.current.preboot else {
            throw InstallerError("macOS Preboot volume is not mounted")
        }
        let boot = resources.appending("boot.bin")
        let existingBoot = try Data(contentsOf: boot)
        let vars = try BootObject.variables(existingBoot)
        let stage1 = try Stage1Download.load(boot: scan.board.boot, name: scan.board.boot.stage1, repository: configuration.repositoryURL, events: events)
        if BootObject.isMachO(stage1) || !scan.board.boot.registration.raw {
            try validateStage2ForMachOUpgrade(variables: vars, scan: scan)
        }
        let upgradedBoot = try BootObject.build(stage1, variables: vars, alignment: scan.board.boot.registration.alignment)
        let recordURL = resources.appending("stage2.json")
        var record: Stage2Record
        if let saved = try? JSONDecoder().decode(Stage2Record.self, from: Data(contentsOf: recordURL)) {
            try require(saved.ready, "This incomplete installation cannot be repaired or upgraded; uninstall it first.")
            _ = try boards.savedProfile(id: saved.boardProfileID, hardware: saved.hardware, developer: configuration.boardDeveloper)
            try require(saved.boardProfileID == nil ? boards.savedProfile(id: nil, developer: configuration.boardDeveloper).id == scan.board.id : saved.boardProfileID == scan.board.id, "Installed board profile does not match this Mac")
            record = saved
        } else {
            guard let app = configuration.appBundle else { throw InstallerError("Repair requires the packaged native app") }
            record = Stage2Record(version: 1, vgid: os.vgid, prebootUUID: os.prebootUUID, name: os.label, macOSPartitionUUID: scan.current.partition.uuid, partitions: [], ready: true, complete: false)
            record.managedLayout = false
            _ = app
        }

        let expandedStubSize = expandableStubSize(for: os, in: scan)
        maintenancePlans.removeValue(forKey: planID)
        do {
            events(InstallEvent(.repair))
            if let expandedStubSize {
                try scan.disk.resizeContainer(os.partition.name, to: expandedStubSize)
                try scan.disk.refresh()
                if let resized = try scan.disk.partitions(scan.name).first(where: { !$0.free && $0.uuid == os.partition.uuid }),
                   let partIndex = record.partitions.firstIndex(where: { $0.uuid == os.partition.uuid }) {
                    record.partitions[partIndex] = SavedPartition(resized)
                }
            }
            InstallPreflight.pruneInactiveBootObjects(prebootVolume: prebootVolume, vgid: os.vgid)
            let source = currentPreboot.appending("\(scan.current.vgid)/var/db/AdminUserRecoveryInfo.plist")
            let dest = prebootVolume.appending("\(os.vgid)/var/db/AdminUserRecoveryInfo.plist")
            if fm.fileExists(atPath: dest.path) { _ = try commands.run("/usr/bin/chflags", ["noschg", dest.path], input: nil) }
            try copy(source, dest); _ = try commands.run("/usr/bin/chflags", ["schg", dest.path], input: nil)
            _ = try commands.run("/sbin/mount", ["-u", "-w", systemVolume.path], input: nil)
            let stage2App = systemVolume.appending("Finish Installation.app")
            if let app = configuration.appBundle,
               app.standardizedFileURL != stage2App.standardizedFileURL {
                try copy(app, stage2App)
            }
            try write(upgradedBoot, to: boot)
            record.complete = false
            record.developerMode = configuration.developer; record.boardProfileID = scan.board.id; record.hardware = scan.system.hardware
            record.administrator = credentials.username; record.administrators = scan.current.administratorAccounts
            try write(JSONEncoder().encode(record), to: recordURL)
            if fm.fileExists(atPath: stage2App.appending("Contents/Info.plist").path) {
                try Stage2Launcher.configure(app: stage2App, record: record, board: scan.board)
            }
            try Stage2Launcher.refreshPhysicalMedia(systemVolume: systemVolume)
            try prepareBoot(os, credentials: credentials, recovery: scan.system.bootMode.contains("recoveryOS"))
            events(InstallEvent(.restart))
        } catch {
            throw InstallerError(describeFailure(error), didBeginMutation: true)
        }
    }

    func collectHandoffBundle(destination: URL, ipsw: URL? = nil) throws {
        try require(!configuration.demo, "Firmware collection requires real hardware")
        try HandoffBundle.collect(destination: destination, ipsw: ipsw,
            resources: configuration.resourceDirectory, boards: boards, developer: configuration.boardDeveloper, commands: commands, events: events)
    }

    func rebuildFirmware(source: URL, destination: URL, boardID: String? = nil) throws {
        try FirmwarePipeline.rebuild(source: source, destination: destination, resources: configuration.resourceDirectory, boardID: boardID, registry: boards, developer: configuration.boardDeveloper, commands: commands, events: events)
    }
}

public struct Stage2Status: Codable, Sendable {
    public let name: String, ready: Bool, in1TR: Bool, paired: Bool, complete: Bool
    public var board: BoardPresentation? = nil
    public var boardProfileID: String? = nil
    public var developerMode: Bool = false
    public var administrator: String = ""
    public var administrators: [AdministratorAccount] = []
    public var manualCommands: [String] = []

    public init(
        name: String,
        ready: Bool,
        in1TR: Bool,
        paired: Bool,
        complete: Bool,
        board: BoardPresentation? = nil,
        boardProfileID: String? = nil,
        developerMode: Bool = false,
        administrator: String = "",
        administrators: [AdministratorAccount] = [],
        manualCommands: [String] = []
    ) {
        self.name = name
        self.ready = ready
        self.in1TR = in1TR
        self.paired = paired
        self.complete = complete
        self.board = board
        self.boardProfileID = boardProfileID
        self.developerMode = developerMode
        self.administrator = administrator
        self.administrators = administrators
        self.manualCommands = manualCommands
    }

    enum CodingKeys: String, CodingKey {
        case name, ready, in1TR, paired, complete, board, boardProfileID, developerMode, administrator, administrators, manualCommands
    }

    public init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        name = try c.decode(String.self, forKey: .name)
        ready = try c.decode(Bool.self, forKey: .ready)
        in1TR = try c.decode(Bool.self, forKey: .in1TR)
        paired = try c.decode(Bool.self, forKey: .paired)
        complete = try c.decode(Bool.self, forKey: .complete)
        board = try c.decodeIfPresent(BoardPresentation.self, forKey: .board)
        boardProfileID = try c.decodeIfPresent(String.self, forKey: .boardProfileID)
        developerMode = try c.decodeIfPresent(Bool.self, forKey: .developerMode) ?? false
        administrator = try c.decodeIfPresent(String.self, forKey: .administrator) ?? ""
        administrators = try c.decodeIfPresent([AdministratorAccount].self, forKey: .administrators) ?? []
        manualCommands = try c.decodeIfPresent([String].self, forKey: .manualCommands) ?? []
    }
}

public struct MaintenancePlan: Codable, Identifiable, Sendable {
    public let id: String
    public let installationID: String
    public let operation: MaintenanceOperation
    public let changes: [String]
    let fingerprint: String

    public init(id: String, installationID: String, operation: MaintenanceOperation, changes: [String], fingerprint: String) {
        self.id = id; self.installationID = installationID; self.operation = operation; self.changes = changes; self.fingerprint = fingerprint
    }
}
