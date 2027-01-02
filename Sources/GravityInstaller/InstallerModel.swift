// SPDX-License-Identifier: GPL-2.0-only
import SwiftUI
import AppKit
import GravityCore

enum Screen: Int { case checkingUpdates = -2, checking = -1, welcome, storage, software, review, installing, restart, finalize, complete, existing, failure, removed, unsupported }
enum FailureOperation: Sendable { case inspect, install, repair, upgrade, uninstall, stage2, autoUpdate }

@MainActor final class InstallerModel: ObservableObject {
    @Published var screen: Screen = .checking
    @Published var updateStatusTitle = "Checking for Updates"
    @Published var inspection: Inspection?
    @Published var plan: InstallPlan?
    @Published var maintenance: MaintenancePlan?
    @Published var progress = InstallEvent(.inspecting)
    @Published var details: [String] = []
    @Published var error: String?
    @Published var softwareLoadError: String?
    @Published var supportIssue: BoardSupportError?
    @Published var failureTitle = "Couldn’t check this Mac"
    @Published var failureOperation: FailureOperation = .inspect
    @Published var changesMayHaveStarted = false
    @Published var safety = false
    @Published var developerSheet = false
    @Published var credentialsSheet = false
    @Published var busy = false
    @Published var showDetails = false
    @Published var showManualCommands = false
    @Published var targetID = ""
    @Published var softwareID = ""
    @Published var volumeName = "Gravity Linux"
    @Published var allocationBytes: Int64 = 120_000_000_000
    @Published var username = ""
    @Published var password = ""
    @Published var developer = false
    @Published var developerOptions = DeveloperOptions()
    var renderingPreview = false
    @Published var stage2: Stage2Status?
    @Published var selectedExisting = ""
    let launch: LaunchOptions
    var engine: InstallerSession!
    var lastStep: InstallStep?
    var lastOperationTitle: String?
    var lastOperationDetail: String?
    private var initialConfigurationError: String?
    private var hasCheckedForUpdates = false
    var autoUpdateHandler: (@MainActor (InstallerModel) async -> Bool)?

    init(launch: LaunchOptions? = nil) {
        if let resolved = launch ?? Launcher.initialLaunchOptions {
            self.launch = resolved
        } else {
            do {
                self.launch = try LaunchOptions()
            } catch {
                self.launch = try! LaunchOptions(["--demo"])
                self.initialConfigurationError = error.localizedDescription
            }
        }
        developer = self.launch.configuration.developer
        developerOptions = self.launch.configuration.developerOptions
        if InstallerUpdater.shouldAutoUpdate(options: self.launch) {
            screen = .checkingUpdates
        }
        createEngine()
    }

    func createEngine() {
        do {
            let configuration = try launch.resolvedConfiguration(developer: developer, options: developerOptions)
            engine = InstallerSession(configuration: configuration) { [weak self] event in
                Task { @MainActor in self?.receive(event) }
            }
        } catch {
            self.error = error.localizedDescription
            if engine == nil {
                engine = InstallerSession(configuration: launch.configuration) { [weak self] event in
                    Task { @MainActor in self?.receive(event) }
                }
            }
        }
    }

    func applyDeveloperOptions(enabled: Bool, options: DeveloperOptions) async {
        let previous = screen, oldTarget = targetID, oldSoftware = softwareID, oldBytes = allocationBytes
        if !launch.configuration.demo { DeveloperPreferences(enabled: enabled, options: options).save() }
        developer = enabled; developerOptions = options; developerSheet = false; createEngine(); await load()
        if inspection != nil && [.welcome, .storage, .software].contains(previous) {
            if inspection?.targets.contains(where: { $0.id == oldTarget && $0.unavailableReason == nil }) == true {
                targetID = oldTarget; allocationBytes = oldBytes
            }
            if inspection?.software.contains(where: { $0.id == oldSoftware }) == true { softwareID = oldSoftware }
            clampSize(); screen = previous
            if previous == .software { await chooseSoftware() }
        }
    }

    func receive(_ event: InstallEvent) {
        if let command = event.command {
            details.append("$ " + command)
            if details.count > 300 { details.removeFirst() }
            return
        }
        progress = event
        if lastStep != event.step || lastOperationTitle != event.title || lastOperationDetail != event.detail {
            details.append(event.title + (event.detail.map { ": " + $0 } ?? ""))
            lastStep = event.step; lastOperationTitle = event.title; lastOperationDetail = event.detail
            if details.count > 300 { details.removeFirst() }
        }
    }

    var allowsUsernameEditing: Bool { launch.configuration.allowsUsernameEditing }
    var validOwnerAccounts: [AdministratorAccount] {
        let source = stage2?.administrators ?? inspection?.administratorAccounts ?? []
        return source.filter(\.volumeOwner)
    }
    var target: StorageTarget? { inspection?.targets.first { $0.id == targetID } }
    var software: Software? { inspection?.software.first { $0.id == softwareID } }
    var board: BoardPresentation? { inspection?.board ?? stage2?.board }
    var selectedInstallation: ExistingInstallation? { inspection?.existing.first { $0.id == selectedExisting } }
    var partitionLayout: PartitionLayout? { target.map { PartitionLayout(target: $0, requestedBytes: allocationBytes) } }
    var storageMinimumBytes: Int64 { inspection?.minimumInstallBytes ?? 30_000_000_000 }
    var requiredInstallBytes: Int64 { software?.minimumBytes ?? storageMinimumBytes }
    var maximumGB: Double { Double(target?.maximumBytes ?? 0) / 1e9 }
    var sizeGB: Double {
        get { Double(allocationBytes) / 1e9 }
        set { allocationBytes = StorageAllocation.clampedAllocationBytes(Int64((newValue * 1e9).rounded()), for: target, minimumBytes: storageMinimumBytes) }
    }
    var partitionTotalGB: Double { Double(target?.diagramTotalBytes ?? 0) / 1e9 }
    var partitionBoundaryGB: Double { partitionTotalGB - Double(allocationBytes) / 1e9 }
    var macOSGB: Double { partitionLayout?.macOSGB ?? 0 }
    var insufficientCapacity: Bool { StorageAllocation.hasInsufficientCapacity(on: target, requiredBytes: storageMinimumBytes) }
    var validStorageAllocation: Bool { StorageAllocation.isValidAllocation(allocationBytes, on: target, requiredBytes: storageMinimumBytes) }
    var validAllocation: Bool { StorageAllocation.isValidAllocation(allocationBytes, on: target, requiredBytes: requiredInstallBytes) }

    func canSelectSoftware(_ item: Software) -> Bool {
        StorageAllocation.isValidAllocation(allocationBytes, on: target, requiredBytes: item.minimumBytes)
    }

    func setPartitionBoundaryGB(_ value: Double, snap: Bool = false) {
        guard let target else { return }
        allocationBytes = StorageAllocation.allocationBytes(forBoundaryGB: value, target: target, snapToDisplayStep: snap, minimumBytes: storageMinimumBytes)
    }

    func stepAllocation(increase: Bool) {
        guard let target else { return }
        allocationBytes = StorageAllocation.steppedAllocationBytes(currentBytes: allocationBytes, increase: increase, target: target, minimumBytes: storageMinimumBytes)
    }

    var active: Int {
        switch screen {
        case .storage: return 1
        case .software: return 2
        case .review: return 3
        case .installing: return stage2 == nil ? 4 : 6
        case .restart: return 5
        case .finalize: return stage2?.in1TR == true && stage2?.paired == true ? 6 : 5
        case .failure: return failureOperation == .stage2 ? 6 : 0
        case .complete: return -1
        default: return 0
        }
    }

    func load() async {
        guard !busy else { return }
        if let initialConfigurationError {
            self.error = initialConfigurationError; screen = .failure; return
        }
        busy = true; error = nil; softwareLoadError = nil; supportIssue = nil
        inspection = nil; stage2 = nil; plan = nil; maintenance = nil
        failureTitle = "Couldn’t check this Mac"; failureOperation = .inspect; changesMayHaveStarted = false
        defer { busy = false }
        if !hasCheckedForUpdates && (autoUpdateHandler != nil || InstallerUpdater.shouldAutoUpdate(options: launch)) {
            hasCheckedForUpdates = true
            screen = .checkingUpdates
            updateStatusTitle = "Checking for Updates"
            let updating: Bool
            if let handler = autoUpdateHandler {
                updating = await handler(self)
            } else {
                updating = await performAutomaticUpdate()
            }
            if updating { return }
        }
        screen = .checking
        do {
            _ = try await engine.checkBoardSupport()
            if launch.configuration.stage2URL != nil {
                let status = try await engine.stage2Status(); stage2 = status; volumeName = status.name
                let owners = status.administrators.filter(\.volumeOwner)
                if !status.administrator.isEmpty && (owners.isEmpty || owners.contains(where: { $0.username == status.administrator })) {
                    username = status.administrator
                } else if let firstOwner = owners.first {
                    username = firstOwner.username
                } else if !status.administrator.isEmpty {
                    username = status.administrator
                }
                if status.developerMode && (!developer || !developerOptions.allowUnsupportedMacs) {
                    developer = true; developerOptions.allowUnsupportedMacs = true; createEngine()
                }
                screen = status.complete ? .complete : .finalize
            } else {
                let info = try await engine.inspect(); inspection = info
                softwareID = info.software.first?.id ?? ""
                let defaultTarget = StorageAllocation.defaultTarget(in: info, minimumBytes: storageMinimumBytes)
                targetID = defaultTarget?.id ?? ""
                allocationBytes = StorageAllocation.initialAllocationBytes(for: defaultTarget, minimumBytes: storageMinimumBytes)
                username = info.administrator; selectedExisting = info.existing.first?.id ?? ""
                clampSize(); screen = info.existing.isEmpty ? .welcome : .existing
            }
        } catch let issue as BoardSupportError {
            supportIssue = issue; screen = .unsupported
        } catch {
            self.error = error.localizedDescription; screen = .failure
        }
    }

    func clampSize() {
        allocationBytes = StorageAllocation.clampedAllocationBytes(allocationBytes, for: target, minimumBytes: storageMinimumBytes)
    }

    func chooseSoftware() async {
        guard !busy else { return }
        screen = .software; busy = true; error = nil; softwareLoadError = nil
        defer { busy = false }
        do {
            let choices = try await engine.availableSoftware()
            inspection?.software = choices
            let fitting = choices.filter { canSelectSoftware($0) }
            if !fitting.contains(where: { $0.id == softwareID }) {
                softwareID = fitting.first?.id ?? ""
            }
            clampSize()
        } catch {
            softwareLoadError = error.localizedDescription
        }
    }

    func review() async {
        guard !busy else { return }
        busy = true; defer { busy = false }
        do {
            maintenance = nil
            plan = try await engine.plan(InstallSelection(targetID: targetID, softwareID: softwareID, bytes: allocationBytes, name: volumeName))
            screen = .review
        } catch {
            self.error = error.localizedDescription
        }
    }

    func reviewMaintenance(_ operation: MaintenanceOperation) async {
        guard !busy else { return }
        busy = true; defer { busy = false }
        do {
            maintenance = try await engine.planMaintenance(installationID: selectedExisting, operation: operation)
            plan = nil; screen = .review
        } catch {
            self.error = error.localizedDescription
        }
    }

    func install() async {
        guard !busy else { return }
        let auth = Credentials(username: username, password: password)
        password = ""; credentialsSheet = false; screen = .installing; busy = true; details = []; lastStep = nil; lastOperationTitle = nil; lastOperationDetail = nil
        changesMayHaveStarted = false
        if stage2 != nil {
            showDetails = true
            failureTitle = "Couldn’t finish installation"
            failureOperation = .stage2
        } else if let op = maintenance?.operation {
            failureTitle = "\(op.actionTitle) stopped"
            switch op {
            case .repair: failureOperation = .repair
            case .upgrade: failureOperation = .upgrade
            case .uninstall: failureOperation = .uninstall
            }
        } else {
            failureTitle = "Installation stopped"
            failureOperation = .install
        }
        progress = InstallEvent(.inspecting, help: "Authorizing this operation with the administrator login you provided.", title: "Authorizing installation")
        defer { busy = false }
        do {
            if stage2 != nil { try await engine.finalize(credentials: auth); screen = .complete }
            else if let maintenance {
                try await engine.maintain(planID: maintenance.id, credentials: auth)
                screen = maintenance.operation == .uninstall ? .removed : .restart
            } else if let plan { try await engine.install(planID: plan.id, credentials: auth); screen = .restart }
            else { throw InstallerError("Review an installation plan first") }
        } catch {
            handleExecutionError(error)
        }
    }

    func handleExecutionError(_ error: Error) {
        let mutated = (error as? InstallerError)?.didBeginMutation ?? false
        changesMayHaveStarted = mutated
        self.error = error.localizedDescription
        if mutated { screen = .failure }
        else { screen = stage2 != nil ? .finalize : .review }
    }

    func power(restart: Bool) async {
        do {
            try await engine.powerOff(restart: restart)
            if launch.configuration.demo { error = "Demo: a real installation would \(restart ? "restart" : "shut down") now." }
        } catch {
            self.error = error.localizedDescription
        }
    }

    func retryLoad() async {
        if failureOperation == .autoUpdate {
            hasCheckedForUpdates = false
        }
        error = nil
        await load()
    }

    private func performAutomaticUpdate() async -> Bool {
        guard let distribution = InstallerUpdater.installedDistribution() else {
            return false
        }
        let checkResult: InstallerUpdateCheck
        do {
            checkResult = try await InstallerUpdater.check(distribution: distribution)
        } catch {
            FileHandle.standardError.write(Data(("Update check skipped: \(error.localizedDescription)\n").utf8))
            return false
        }
        guard case let .available(manifest) = checkResult else { return false }

        let currentBuild = InstallerBuildInfo.current
        let targetLabel = manifest.version ?? manifest.release
        let destination = URL(fileURLWithPath: distribution.installationPath)
        do {
            if let issue = InstallerUpdater.inPlaceUpdateIssue(destination: destination) {
                throw InstallerError(issue)
            }
            updateStatusTitle = "Updating Installer"
            let prepared = try await InstallerUpdater.prepareUpdate(manifest: manifest, distribution: distribution)
            let userArgs = InstallerUpdater.relaunchArgumentsPreservingUserFlags(Array(CommandLine.arguments.dropFirst()))
            try InstallerUpdater.launchDetachedGUIUpdate(prepared: prepared, relaunchArguments: userArgs)
            Launcher.releaseApplicationLock()
            exit(0)
        } catch {
            let reason = error.localizedDescription
            FileHandle.standardError.write(Data(("Auto-update failed (installed \(currentBuild.version), latest \(targetLabel)): \(reason)\n").utf8))
            failureTitle = "Auto-update failed"
            failureOperation = .autoUpdate
            changesMayHaveStarted = false
            self.error = "Gravity Installer \(targetLabel) is available, but updating from \(currentBuild.version) failed: \(reason)"
            details = [
                "Installed version: \(currentBuild.description)",
                "Available version: \(targetLabel) (\(manifest.release))",
                "App location: \(distribution.installationPath)",
                "Error: \(reason)",
                "Manual update command: curl -sL https://cdn.gravitylinux.org/index.sh | sh",
            ]
            screen = .failure
            return true
        }
    }
}
