// SPDX-License-Identifier: GPL-2.0-only
import Foundation
import Testing
import GravityCore
@testable import GravityInstaller

@Test func launchOptionsFixesFlagOrderURLValidationAndRootAPIPreferences() throws {
    // Removed default/logging flags are rejected cleanly; --api --developer keeps allowUnsupportedMacs false unless explicitly requested.
    for removed in ["--no-experimental-boards", "--verify-image-checks", "--verbose-logging", "--quiet-logging"] {
        #expect(throws: (any Error).self) { _ = try LaunchOptions([removed], preferences: DeveloperPreferences()) }
    }
    let apiDev = try LaunchOptions(["--api", "--developer"], preferences: DeveloperPreferences()).resolvedConfiguration()
    #expect(apiDev.developer && !apiDev.developerOptions.allowUnsupportedMacs)
    let apiDevBoards = try LaunchOptions(["--api", "--developer", "--allow-experimental-boards"], preferences: DeveloperPreferences()).resolvedConfiguration()
    #expect(apiDevBoards.developer && apiDevBoards.developerOptions.allowUnsupportedMacs)

    // M7: malformed URLs fail cleanly during option parsing.
    #expect(throws: (any Error).self) { try LaunchOptions(["--installer-base", "not a url"]) }
    #expect(throws: (any Error).self) { try LaunchOptions(["--latest-url", "ftp://invalid.example/latest"]) }
    #expect(throws: (any Error).self) { try LaunchOptions(["--catalog", "http://public-insecure.example/data.json"]) }

    // M7: root --api worker skips DeveloperPreferences.load() when preferences are nil.
    let apiRoot = try LaunchOptions(["--api", "--no-developer"], preferences: nil, effectiveUID: 0).resolvedConfiguration()
    #expect(!apiRoot.developer)
}

@Test func storageAllocationHandlesSubGBAndIntegerGBWithoutDrift() throws {
    let subGBMax: Int64 = 572 * 1_048_576
    let subGB = StorageTarget(id: "sub", name: "Small Free", kind: "free", totalBytes: 600_000_000, freeBytes: 600_000_000, maximumBytes: subGBMax)
    let totalGB = Double(subGB.diagramTotalBytes) / 1e9
    let mid = StorageAllocation.allocationBytes(forBoundaryGB: totalGB / 2, target: subGB, snapToDisplayStep: true)
    #expect(mid > 0 && mid < subGB.maximumBytes)
    let zero = StorageAllocation.allocationBytes(forBoundaryGB: totalGB, target: subGB, snapToDisplayStep: true)
    #expect(zero == 0)
    let full = StorageAllocation.allocationBytes(forBoundaryGB: 0, target: subGB, snapToDisplayStep: true)
    #expect(full == subGB.maximumBytes)

    // Non-integer GB resize target (e.g., 494.384 GB) reaches 0 and steps cleanly without drift.
    let oddMax: Int64 = 188_828 * 1_048_576
    var odd = StorageTarget(id: "mac", name: "Macintosh HD", kind: "resize", totalBytes: 494_384_795_648, freeBytes: 200_000_000_000, maximumBytes: oddMax)
    odd.existingFreeBytes = 0
    let oddTotalGB = Double(odd.diagramTotalBytes) / 1e9
    #expect(StorageAllocation.allocationBytes(forBoundaryGB: oddTotalGB - 0.1, target: odd, snapToDisplayStep: true) == 0)
    let at120 = StorageAllocation.allocationBytes(forBoundaryGB: oddTotalGB - 120.2, target: odd, snapToDisplayStep: true)
    #expect(at120 == StorageAllocation.clampedAllocationBytes(120_000_000_000, for: odd))
    let stepped = StorageAllocation.steppedAllocationBytes(currentBytes: at120, increase: true, target: odd)
    #expect(stepped == StorageAllocation.clampedAllocationBytes(121_000_000_000, for: odd))
}

@MainActor
@Test func installerModelPropagatesStage2DeveloperModeAndHandlesErrorDistinctions() async throws {
    let root = FileManager.default.temporaryDirectory.appendingPathComponent("gravity-model-test-\(UUID().uuidString)")
    defer { try? FileManager.default.removeItem(at: root) }
    let resources = root.appendingPathComponent("Gravity Linux/Finish Installation.app/Contents/Resources")
    let stage2URL = resources.appendingPathComponent("stage2.json")
    let record: [String: Any] = [
        "version": 1,
        "vgid": "00000000-1111-2222-3333-444444444444",
        "prebootUUID": "00000000-1111-2222-3333-555555555555",
        "name": "Gravity Linux",
        "macOSPartitionUUID": "macos-uuid",
        "partitions": [],
        "ready": true,
        "complete": false,
        "boardProfileID": "j773g",
        "developerMode": true
    ]
    let jsonData = try JSONSerialization.data(withJSONObject: record)
    try FileManager.default.createDirectory(at: resources, withIntermediateDirectories: true)
    try jsonData.write(to: stage2URL)
    try Data("boot".utf8).write(to: resources.appendingPathComponent("boot.bin"))

    let launch = try LaunchOptions(["--stage2", stage2URL.path], preferences: DeveloperPreferences(), resourceDirectory: resources)
    let model = InstallerModel(launch: launch)
    #expect(!model.developer)
    await model.load()
    // H3: Stage 2 developerMode must update model.developer AND recreate engine configuration!
    #expect(model.developer && model.developerOptions.allowUnsupportedMacs)
    let sessionConfig = await model.engine.configuration
    #expect(sessionConfig.developer)
    #expect(sessionConfig.boardDeveloper)

    // M5: CDN load failure sets softwareLoadError distinctly from empty catalog.
    let cdnModel = InstallerModel(launch: try LaunchOptions(["--demo"], preferences: DeveloperPreferences()))
    cdnModel.inspection = try await cdnModel.engine.inspect()
    var failingConfig = EngineConfiguration(resourceDirectory: resources, catalogURL: root.appendingPathComponent("missing-catalog.json"))
    failingConfig.demo = false
    cdnModel.engine = InstallerSession(configuration: failingConfig)
    await cdnModel.chooseSoftware()
    #expect(cdnModel.softwareLoadError != nil)

    // Empty catalog clears softwareLoadError.
    let demoModel = InstallerModel(launch: try LaunchOptions(["--demo"], preferences: DeveloperPreferences()))
    await demoModel.chooseSoftware()
    #expect(demoModel.softwareLoadError == nil)

    // H7: busy guard blocks re-entrant review() and reviewMaintenance().
    demoModel.busy = true
    demoModel.screen = .software
    await demoModel.review()
    #expect(demoModel.screen == .software)
    await demoModel.reviewMaintenance(.repair)
    #expect(demoModel.screen == .software)
    demoModel.busy = false

    // C5: Pre-mutation failure returns to .review/.finalize with changesMayHaveStarted == false;
    // post-mutation failure transitions synchronously to .failure with changesMayHaveStarted == true.
    demoModel.handleExecutionError(InstallerError("Auth rejected", didBeginMutation: false))
    #expect(!demoModel.changesMayHaveStarted && demoModel.screen == .review)
    demoModel.handleExecutionError(InstallerError("Disk resize failed", didBeginMutation: true))
    #expect(demoModel.changesMayHaveStarted && demoModel.screen == .failure)
    model.handleExecutionError(InstallerError("bputil auth rejected", didBeginMutation: false))
    #expect(!model.changesMayHaveStarted && model.screen == .finalize)
    model.handleExecutionError(InstallerError("kmutil failed", didBeginMutation: true))
    #expect(model.changesMayHaveStarted && model.screen == .failure)
}

@Test func gravityInstallerDoesNotDependOnCInstallerSupport() throws {
    let root = URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()
    let pkg = try String(contentsOf: root.appendingPathComponent("Package.swift"))
    let installerLine = try #require(pkg.components(separatedBy: "\n").first { $0.contains("name: \"GravityInstaller\"") })
    #expect(!installerLine.contains("CInstallerSupport"))
    let sources = root.appendingPathComponent("Sources/GravityInstaller")
    let files = try FileManager.default.contentsOfDirectory(at: sources, includingPropertiesForKeys: nil)
    for file in files where file.pathExtension == "swift" {
        let text = try String(contentsOf: file)
        #expect(!text.contains("import CInstallerSupport"))
        #expect(!text.contains("geteuid("))
    }
}

@Test func terminalClientRetriesOnWrongCredentialsWithoutExiting() async throws {
    let attempts = [
        Credentials(username: "wronguser", password: "bad"),
        Credentials(username: "user", password: "wrongpass"),
        Credentials(username: "user", password: "goodpass"),
    ]
    var promptIndex = 0
    var retries: [String] = []
    var accepted: Credentials?

    try await TerminalClient.runAuthenticated(
        defaultAdministrator: "user",
        demo: false,
        promptCredentials: { defaultAdmin in
            #expect(defaultAdmin == "user")
            let next = attempts[promptIndex]
            promptIndex += 1
            return next
        },
        onRetry: { retries.append($0) },
        operation: { auth in
            if auth.username != "user" {
                throw InstallerError("Use the administrator account currently logged in to macOS: user.")
            }
            if auth.password != "goodpass" {
                throw InstallerError("Incorrect macOS administrator password for user. Check your password and try again.")
            }
            accepted = auth
        }
    )

    #expect(promptIndex == 3)
    #expect(retries.count == 2)
    #expect(accepted?.username == "user" && accepted?.password == "goodpass")

    // Must not retry non-credential failures or post-mutation failures.
    #expect(!TerminalClient.isRetryableCredentialError(InstallerError("Disk resize failed", didBeginMutation: false)))
    #expect(!TerminalClient.isRetryableCredentialError(InstallerError("Incorrect macOS administrator password for user.", didBeginMutation: true)))
}

@Test func terminalStyleProgressBarAndHelpSectionsWork() throws {
    // Color detection respects TTY, TERM=dumb, NO_COLOR, and FORCE_COLOR.
    #expect(TerminalStyle.detect(environment: ["TERM": "xterm-256color"], isTTY: true).colorEnabled)
    #expect(!TerminalStyle.detect(environment: ["TERM": "xterm-256color"], isTTY: false).colorEnabled)
    #expect(!TerminalStyle.detect(environment: ["TERM": "dumb"], isTTY: true).colorEnabled)
    #expect(!TerminalStyle.detect(environment: ["TERM": "xterm-256color", "NO_COLOR": "1"], isTTY: true).colorEnabled)
    #expect(TerminalStyle.detect(environment: ["FORCE_COLOR": "1"], isTTY: false).colorEnabled)

    // Progress bar formatting in both plain and color modes.
    let plain = TerminalStyle(colorEnabled: false)
    let mid = TerminalOutput.formatProgressBar(fraction: 0.5, detail: "2.0 GB / 4.0 GB", width: 10, style: plain)
    #expect(mid == "  [█████░░░░░]  50% · 2.0 GB / 4.0 GB")
    let done = TerminalOutput.formatProgressBar(fraction: 1.0, width: 10, style: plain)
    #expect(done == "  [██████████] 100% ✓")
    let colored = TerminalOutput.formatProgressBar(fraction: 0.5, width: 10, style: TerminalStyle(colorEnabled: true))
    #expect(colored.contains("\u{1B}["))

    // Help output lists Developer options in a dedicated section below Standard options.
    let stdIdx = try #require(TerminalClient.usage.range(of: "Standard options:")?.lowerBound)
    let devIdx = try #require(TerminalClient.usage.range(of: "Developer options:")?.lowerBound)
    #expect(devIdx > stdIdx)
    for flag in ["--developer", "--image-channel", "--allow-experimental-boards", "--bypass-image-checks", "--catalog", "--repository"] {
        #expect(TerminalClient.usage.contains(flag))
    }

    // Bootloader step title does not expose m1n1.bin.
    #expect(InstallStep.stage1.title == "Downloading the startup bootloader")
    #expect(!InstallStep.stage1.title.contains("m1n1.bin"))
}

@Test @MainActor func startupChecksForUpdatesBeforeDeviceInspection() async throws {
    let model = InstallerModel(launch: try LaunchOptions(["--demo"], preferences: DeveloperPreferences()))
    var checkCount = 0
    var observedScreen: Screen?
    var observedTitle: String?
    model.autoUpdateHandler = { current in
        checkCount += 1
        observedScreen = current.screen
        observedTitle = current.updateStatusTitle
        return false
    }
    await model.load()
    #expect(checkCount == 1)
    #expect(observedScreen == .checkingUpdates)
    #expect(observedTitle == "Checking for Updates")
    #expect(model.screen == .welcome)

    // Subsequent reloads (e.g. toggling Developer Options) do not re-check for updates.
    await model.load()
    #expect(checkCount == 1)

    // When an update is being applied and relaunched, load() stops before device inspection.
    let updatingModel = InstallerModel(launch: try LaunchOptions(["--demo"], preferences: DeveloperPreferences()))
    updatingModel.autoUpdateHandler = { current in
        current.updateStatusTitle = "Updating Installer"
        return true
    }
    await updatingModel.load()
    #expect(updatingModel.screen == .checkingUpdates)
    #expect(updatingModel.updateStatusTitle == "Updating Installer")
    #expect(updatingModel.inspection == nil)
}

@MainActor
@Test func stage2ModelPrefillsSavedMachineOwnerAndFiltersNonOwners() async throws {
    let root = FileManager.default.temporaryDirectory.appendingPathComponent("gravity-stage2-mok-\(UUID().uuidString)")
    defer { try? FileManager.default.removeItem(at: root) }
    let resources = root.appendingPathComponent("Gravity Linux/Finish Installation.app/Contents/Resources")
    let stage2URL = resources.appendingPathComponent("stage2.json")
    let record: [String: Any] = [
        "version": 1,
        "vgid": "00000000-1111-2222-3333-444444444444",
        "prebootUUID": "00000000-1111-2222-3333-555555555555",
        "name": "Gravity Linux",
        "macOSPartitionUUID": "macos-uuid",
        "partitions": [],
        "ready": true,
        "complete": false,
        "boardProfileID": "j773g",
        "administrator": "alice",
        "administrators": [
            ["username": "alice", "realName": "Alice Example", "uid": "AAAA", "volumeOwner": true],
            ["username": "bob", "realName": "Bob Admin", "uid": "BBBB", "volumeOwner": false]
        ]
    ]
    try FileManager.default.createDirectory(at: resources, withIntermediateDirectories: true)
    try JSONSerialization.data(withJSONObject: record).write(to: stage2URL)
    try Data("boot".utf8).write(to: resources.appendingPathComponent("boot.bin"))

    let launch = try LaunchOptions(["--stage2", stage2URL.path], preferences: DeveloperPreferences(), resourceDirectory: resources)
    let model = InstallerModel(launch: launch)
    await model.load()
    #expect(model.username == "alice")
    #expect(model.validOwnerAccounts.map(\.username) == ["alice"])

    // TUI retry recognition covers all new MOK / credential mistakes.
    #expect(TerminalClient.isRetryableCredentialError(InstallerError("Use your macOS short username ‘alice’ instead of your full name ‘Alice Example’.")))
    #expect(TerminalClient.isRetryableCredentialError(InstallerError("‘bob’ is a macOS administrator, but it is not a Mac owner (Volume Owner).")))
    #expect(TerminalClient.isRetryableCredentialError(InstallerError("Incorrect password for Mac owner account ‘alice’.")))

    // Stage2Status populates manualCommands and InstallerModel logs command events without clobbering progress title.
    #expect(model.stage2?.manualCommands.contains("/usr/bin/bputil -nc -v 00000000-1111-2222-3333-444444444444") == true)
    #expect(model.stage2?.manualCommands.contains { $0.hasPrefix("/usr/bin/kmutil configure-boot ") } == true)
    #expect(model.stage2?.manualCommands.last == "/sbin/reboot")
    let formattedManual = TerminalClient.formatManualCommands(model.stage2?.manualCommands ?? [], style: TerminalStyle(colorEnabled: false))
    #expect(formattedManual.contains("Manual commands:"))
    #expect(formattedManual.contains("  /usr/bin/bputil -nc -v 00000000-1111-2222-3333-444444444444"))
    #expect(formattedManual.contains("  /sbin/reboot"))
    model.receive(InstallEvent(.securityPolicy))
    model.receive(InstallEvent(.securityPolicy, command: "/usr/bin/bputil -nc -v 00000000-1111-2222-3333-444444444444"))
    #expect(model.progress.step == .securityPolicy)
    #expect(model.progress.title == InstallStep.securityPolicy.title)
    #expect(model.details.last == "$ /usr/bin/bputil -nc -v 00000000-1111-2222-3333-444444444444")
    // Post-mutation Stage 2 failure keeps manualCommands available for the failure screen fallback.
    model.failureOperation = .stage2
    model.handleExecutionError(InstallerError("kmutil failed", didBeginMutation: true))
    #expect(model.screen == .failure)
    #expect(model.stage2?.manualCommands.isEmpty == false)
}
