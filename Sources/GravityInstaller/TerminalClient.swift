// SPDX-License-Identifier: GPL-2.0-only
import Foundation
import GravityCore

struct TerminalStyle: Sendable, Equatable {
    let colorEnabled: Bool

    static func detect(
        environment: [String: String] = ProcessInfo.processInfo.environment,
        isTTY: Bool = isatty(STDOUT_FILENO) != 0
    ) -> TerminalStyle {
        if let noColor = environment["NO_COLOR"], !noColor.isEmpty {
            return TerminalStyle(colorEnabled: false)
        }
        if let force = environment["CLICOLOR_FORCE"] ?? environment["FORCE_COLOR"], !force.isEmpty, force != "0" {
            return TerminalStyle(colorEnabled: true)
        }
        if environment["CLICOLOR"] == "0" {
            return TerminalStyle(colorEnabled: false)
        }
        guard isTTY else { return TerminalStyle(colorEnabled: false) }
        guard let term = environment["TERM"], !term.isEmpty, term.lowercased() != "dumb" else {
            return TerminalStyle(colorEnabled: false)
        }
        return TerminalStyle(colorEnabled: true)
    }

    private func wrap(_ code: String, _ text: String) -> String {
        colorEnabled ? "\u{1B}[\(code)m\(text)\u{1B}[0m" : text
    }

    func bold(_ text: String) -> String { wrap("1", text) }
    func dim(_ text: String) -> String { wrap("2", text) }
    func accent(_ text: String) -> String { wrap("1;36", text) }
    func cyan(_ text: String) -> String { wrap("36", text) }
    func success(_ text: String) -> String { wrap("1;32", text) }
    func green(_ text: String) -> String { wrap("32", text) }
    func warning(_ text: String) -> String { wrap("33", text) }
    func error(_ text: String) -> String { wrap("1;31", text) }
}

final class TerminalOutput: @unchecked Sendable {
    let lock = NSLock()
    let api: Bool
    let isTTY: Bool
    let style: TerminalStyle
    private var activeStep: InstallStep?
    private var activeTitle: String?
    private var lastDetail: String?
    private var inlineBarActive = false
    private var lastPrintedNonTTYBucket: Int?

    init(
        api: Bool,
        isTTY: Bool = isatty(STDOUT_FILENO) != 0,
        style: TerminalStyle = .detect()
    ) {
        self.api = api
        self.isTTY = isTTY
        self.style = style
    }

    func printJSON(_ object: Any) {
        lock.lock(); defer { lock.unlock() }
        if let data = try? JSONSerialization.data(withJSONObject: object, options: [.sortedKeys]) {
            try? FileHandle.standardOutput.write(contentsOf: data + Data([10]))
        }
    }

    func value<T: Encodable>(_ value: T) throws -> Any { try InstallerAPIServer.encodeValue(value) }

    func finishActiveLine() {
        lock.lock(); defer { lock.unlock() }
        if inlineBarActive {
            print("")
            fflush(stdout)
            inlineBarActive = false
        }
    }

    static func formatProgressBar(
        fraction: Double,
        detail: String? = nil,
        width: Int = 28,
        style: TerminalStyle
    ) -> String {
        let clamped = min(max(fraction, 0), 1)
        let filledCount = Int((clamped * Double(width)).rounded())
        let emptyCount = max(0, width - filledCount)
        let filled = String(repeating: "█", count: filledCount)
        let empty = String(repeating: "░", count: emptyCount)
        let percent = String(format: "%3.0f%%", clamped * 100)
        let isComplete = clamped >= 1.0
        let bar = isComplete
            ? style.green(filled)
            : style.cyan(filled) + style.dim(empty)
        let suffix = isComplete
            ? " \(style.success("✓"))"
            : (detail.map { " \(style.dim("· \($0)"))" } ?? "")
        let pct = isComplete ? style.success(percent) : style.bold(percent)
        return "  [\(bar)] \(pct)\(suffix)"
    }

    func event(_ event: InstallEvent) {
        if api {
            printJSON(InstallerAPIServer.encodeEvent(event))
            return
        }
        lock.lock(); defer { lock.unlock() }
        if let command = event.command {
            if inlineBarActive {
                print("")
                inlineBarActive = false
            }
            print("  \(style.dim("$ \(command)"))")
            fflush(stdout)
            return
        }
        let isNewStep = activeStep != event.step || activeTitle != event.title
        if isNewStep {
            if inlineBarActive {
                print("")
                inlineBarActive = false
            }
            activeStep = event.step
            activeTitle = event.title
            lastDetail = event.detail
            lastPrintedNonTTYBucket = nil
            let marker = (event.fraction ?? 0) >= 1.0 ? style.success("✓") : style.accent("→")
            let detailSuffix = (event.fraction == nil ? event.detail : nil).map { " \(style.dim("· \($0)"))" } ?? ""
            print("\n\(marker) \(style.bold(event.title))\(detailSuffix)")
            print("  \(style.dim(event.help))")
            fflush(stdout)
        } else if event.fraction == nil, let detail = event.detail, detail != lastDetail {
            if inlineBarActive {
                print("")
                inlineBarActive = false
            }
            lastDetail = detail
            print("  \(style.dim("· \(detail)"))")
            fflush(stdout)
        }

        guard let fraction = event.fraction else { return }
        let clamped = min(max(fraction, 0), 1)
        let line = Self.formatProgressBar(fraction: clamped, detail: event.detail, style: style)
        if isTTY {
            if clamped >= 1.0 {
                print("\r\(line)\u{1B}[K")
                inlineBarActive = false
            } else {
                print("\r\(line)\u{1B}[K", terminator: "")
                inlineBarActive = true
            }
            fflush(stdout)
        } else {
            let bucket = Int((clamped * 10).rounded(.down))
            if clamped >= 1.0 || lastPrintedNonTTYBucket == nil || bucket != lastPrintedNonTTYBucket {
                lastPrintedNonTTYBucket = bucket
                print(line)
                fflush(stdout)
            }
        }
    }
}

enum TerminalClient {
    static let usage = """
    Gravity Linux Installer

    Usage:
      gravity-installer                         Open the SwiftUI installer
      gravity-installer --tui                   Interactive terminal installer
      gravity-installer --version               Show installer version and build
      gravity-installer --help, -h              Show this help message

    Standard options:
      --tui                                     Run the interactive terminal installer
      --gui                                     Open the graphical SwiftUI installer
      --api                                     JSON Lines API on stdin/stdout
      --inspect                                 Print machine inspection as JSON
      --demo                                    Preview the installer with no disk changes
      --no-auto-update                          Skip automatic installer update check on launch
      --stage2 PATH                             Finalize installation in paired recovery (1TR)
      --version                                 Show installer version and build
      --help, -h                                Show this help message

    Developer options:
      --developer, --no-developer               Enable or disable developer mode
      --image-channel stable|experimental       Select the OS image channel (with --developer)
      --allow-experimental-boards               Allow installing on experimental boards
      --bypass-image-checks                     Skip OS image signature/checksum checks
      --catalog URL_OR_PATH                     Override the OS catalog JSON URL or path
      --repository URL_OR_PATH                  Override the OS/boot repository base URL or path
      --keep-downloads, --discard-downloads     Keep or remove downloaded temporary files
      --resources PATH                          Override the bundled Resources directory
      --handoff-bundle DEST [--ipsw URL_OR_PATH] Collect a board handoff bundle
      --fwextract SOURCE DEST [--board ID]      Rebuild saved firmware archive

    Stage2 finalization starts automatically from the installed recovery app.
    """

    static func formattedUsage(style: TerminalStyle = .detect()) -> String {
        guard style.colorEnabled else { return usage }
        return usage
            .split(separator: "\n", omittingEmptySubsequences: false)
            .map { rawLine -> String in
                let line = String(rawLine)
                if line == "Gravity Linux Installer" {
                    return style.accent(line)
                }
                if line.hasSuffix(":") && !line.hasPrefix(" ") {
                    return style.bold(line)
                }
                if line.hasPrefix("  --") || line.hasPrefix("  gravity-installer") {
                    if let split = line.range(of: "  ", range: line.index(line.startIndex, offsetBy: 2)..<line.endIndex) {
                        let left = String(line[..<split.lowerBound])
                        let right = String(line[split.lowerBound...])
                        return style.cyan(left) + right
                    }
                    return style.cyan(line)
                }
                if line.hasPrefix("Stage2 ") {
                    return style.dim(line)
                }
                return line
            }
            .joined(separator: "\n")
    }

    static func prompt(_ text: String, default fallback: String? = nil, style: TerminalStyle = .detect()) throws -> String {
        let defaultTag = fallback.map { " \(style.dim("[\($0)]"))" } ?? ""
        print("\(style.bold(text))\(defaultTag): ", terminator: ""); fflush(stdout)
        guard let line = readLine() else { throw InstallerError("Input closed") }; return line.isEmpty ? (fallback ?? "") : line
    }

    static func choose<T>(_ items: [T], style: TerminalStyle = .detect(), name: (T) -> String) throws -> T {
        guard !items.isEmpty else { throw InstallerError("There are no available choices") }
        for (i, item) in items.enumerated() {
            print("  \(style.accent("\(i + 1).")) \(name(item))")
        }
        while true {
            if let n = Int(try prompt("Choose", default: "1", style: style)), items.indices.contains(n - 1) { return items[n - 1] }
            print(style.warning("Enter a number from 1 to \(items.count)."))
        }
    }

    static func credentials(_ administrator: String, style: TerminalStyle = .detect()) throws -> Credentials {
        let user = try prompt("macOS administrator username", default: administrator, style: style)
        guard isatty(STDIN_FILENO) != 0 else {
            throw InstallerError("Password entry requires a terminal. For automation, pass credentials through --api stdin.")
        }
        guard let password = getpass("\(style.bold("macOS administrator password")): ") else { throw InstallerError("Password entry cancelled") }
        let result = String(cString: password); memset(password, 0, strlen(password))
        return Credentials(username: user, password: result)
    }

    static func isRetryableCredentialError(_ error: Error) -> Bool {
        guard let installerError = error as? InstallerError, !installerError.didBeginMutation else {
            return false
        }
        let message = installerError.message.lowercased()
        let retryableSubstrings = [
            "incorrect macos administrator password",
            "incorrect password for mac owner account",
            "enter your macos administrator password",
            "enter your macos short username",
            "enter a valid macos machine-owner administrator login",
            "enter a valid macos mac owner",
            "is not a mac owner",
            "use your macos short username",
            "macos usernames are case-sensitive",
            "not your apple id email",
            "remove extra spaces around the username",
            "does not allow a blank password",
            "use the administrator account currently logged in to macos",
            "does not have administrator (sudo) privileges",
            "invalid administrator credentials",
            "apple rejected",
            "apple could not authorize",
            "apple authentication failed",
            "apple authentication timed out",
            "timed out waiting for a response",
            "macos authorization timed out",
            "authentication or boot registration failed",
        ]
        return retryableSubstrings.contains(where: { message.contains($0) })
    }

    static func runAuthenticated(
        defaultAdministrator: String,
        demo: Bool,
        style: TerminalStyle = .detect(),
        promptCredentials: ((String) throws -> Credentials)? = nil,
        onRetry: ((String) -> Void)? = nil,
        operation: (Credentials) async throws -> Void
    ) async throws {
        if demo {
            try await operation(Credentials(username: "demo", password: "demo"))
            return
        }
        let ask = promptCredentials ?? { admin in try credentials(admin, style: style) }
        let notifyRetry = onRetry ?? { message in
            print("\n\(style.error("✗")) \(style.error(message))\n\(style.dim("Try again, or press Ctrl-C to cancel."))\n")
        }
        while true {
            let auth = try ask(defaultAdministrator)
            do {
                try await operation(auth)
                return
            } catch {
                guard isRetryableCredentialError(error) else { throw error }
                notifyRetry(error.localizedDescription)
            }
        }
    }

    static func run(_ options: LaunchOptions) async throws {
        ProcessSignalSupport.installCleanupHandlers()
        let isAPI = options.api || options.inspect || options.handoff != nil
        let style = isAPI ? TerminalStyle(colorEnabled: false) : TerminalStyle.detect()
        let output = TerminalOutput(api: isAPI, style: style)
        let session = InstallerSession(configuration: try options.resolvedConfiguration(), events: { if !options.inspect { output.event($0) } })
        if options.api {
            await InstallerAPIServer.serve(session: session, writeLine: { output.printJSON($0) })
            return
        }
        if let destination = options.handoff {
            try await session.collectHandoffBundle(destination: destination, ipsw: options.handoffIPSW)
            output.printJSON(["status": "complete", "handoff": destination.path, "diskChanges": false])
            return
        }
        if let (source, dest) = options.firmware {
            try await session.rebuildFirmware(source: source, destination: dest, boardID: options.firmwareBoardID)
            output.finishActiveLine()
            return
        }
        if options.configuration.stage2URL != nil {
            let status = try await session.stage2Status()
            if options.inspect { output.printJSON(try output.value(status)); return }
            print("\n\(style.accent("Finish installing \(status.name)"))")
            print("\(style.dim(InstallStep.check1TR.help))\n")
            if status.complete { print(style.success("✓ Installation is already complete.")) }
            else {
                guard status.in1TR && status.paired && status.ready else {
                    print(restartGuide(status.name, style: style))
                    throw InstallerError("Start the paired recovery in 1TR before finalizing")
                }
                guard try prompt("Type FINALIZE to continue", style: style) == "FINALIZE" else { return }
                let validOwners = status.administrators.filter(\.volumeOwner)
                if !validOwners.isEmpty {
                    print(style.dim("Mac owner (Volume Owner) account(s): \(MachineOwner.formatList(validOwners))"))
                }
                do {
                    try await runAuthenticated(defaultAdministrator: status.administrator, demo: options.configuration.demo, style: style) { auth in
                        try await session.finalize(credentials: auth)
                    }
                } catch {
                    output.finishActiveLine()
                    if !status.manualCommands.isEmpty {
                        print("\n\(formatManualCommands(status.manualCommands, style: style))\n")
                    }
                    throw error
                }
                output.finishActiveLine()
            }
            if try prompt("Restart now? y/N", style: style).lowercased() == "y" { try await session.powerOff(restart: true) }
            return
        }
        if options.terminal && InstallerUpdater.shouldAutoUpdate(options: options),
           let distribution = InstallerUpdater.installedDistribution() {
            print("\(style.accent("→")) \(style.bold("Checking for updates..."))")
            fflush(stdout)
            let checkResult: InstallerUpdateCheck?
            do {
                checkResult = try await InstallerUpdater.check(distribution: distribution)
            } catch {
                FileHandle.standardError.write(Data(("Update check skipped: \(error.localizedDescription)\n").utf8))
                checkResult = nil
            }
            if case let .available(manifest) = checkResult {
                let currentVersion = InstallerBuildInfo.current.version
                let targetLabel = manifest.version ?? manifest.release
                let dest = URL(fileURLWithPath: distribution.installationPath)
                do {
                    if let issue = InstallerUpdater.inPlaceUpdateIssue(destination: dest) {
                        throw InstallerError(issue)
                    }
                    print("\(style.accent("→")) \(style.bold("Updating Gravity Installer to \(targetLabel)..."))")
                    fflush(stdout)
                    let prepared = try await InstallerUpdater.prepareUpdate(manifest: manifest, distribution: distribution)
                    Launcher.releaseApplicationLock()
                    try InstallerUpdater.applySynchronously(prepared: prepared)
                    let executable = URL(fileURLWithPath: distribution.installationPath)
                        .appendingPathComponent("Contents/MacOS/gravity-installer").path
                    let relaunchArgs = [executable, "--no-auto-update"] +
                        InstallerUpdater.relaunchArgumentsPreservingUserFlags(Array(CommandLine.arguments.dropFirst()))
                    var cArgs = relaunchArgs.map { strdup($0) }
                    cArgs.append(nil)
                    execv(executable, &cArgs)
                    for ptr in cArgs { free(ptr) }
                    throw InstallerError("Updated Gravity Installer, but failed to relaunch (\(errno))")
                } catch {
                    Launcher.reacquireApplicationLock()
                    let message = "Auto-update failed: Gravity Installer \(targetLabel) is available, but updating from \(currentVersion) failed: \(error.localizedDescription)\nUpdate manually by running: curl -sL https://cdn.gravitylinux.org/index.sh | sh"
                    FileHandle.standardError.write(Data((message + "\n").utf8))
                    throw InstallerError(message)
                }
            }
        }
        let info = try await session.inspect()
        output.finishActiveLine()
        if options.inspect { output.printJSON(try output.value(info)); return }
        let boardLabel = info.board?.displayTitle ?? info.boardProfileID ?? info.model
        print("\n\(style.accent("Install Gravity Linux")) \(style.dim("· \(boardLabel)"))\n")
        if let board = info.board {
            let notesSuffix = board.notes.isEmpty ? "" : " \(style.dim("· \(board.notes)"))"
            print("\(style.warning(board.status))\(notesSuffix)\n")
        }
        if !info.existing.isEmpty {
            let os = try choose(info.existing, style: style, name: { $0.name })
            enum ExistingChoice { case operation(MaintenanceOperation), quit }
            let choices = os.availableOperations.map(ExistingChoice.operation) + [.quit]
            let picked = try choose(choices, style: style, name: {
                switch $0 {
                case .operation(let op): return op.rawValue
                case .quit: return "quit"
                }
            })
            guard case .operation(let action) = picked else { return }
            let plan = try await session.planMaintenance(installationID: os.id, operation: action)
            for change in plan.changes { print("  \(style.cyan("•")) \(change)") }
            guard try prompt("Type \(action.confirmationWord) to continue", style: style) == action.confirmationWord else { return }
            try await runAuthenticated(defaultAdministrator: info.administrator, demo: options.configuration.demo, style: style) { auth in
                try await session.maintain(planID: plan.id, credentials: auth)
            }
            output.finishActiveLine()
            if action == .uninstall { print(style.success("✓ Gravity Linux was removed.")); return }
            print("\n\(restartGuide(os.name, style: style))")
        } else {
            print(style.dim("Gravity Linux runs alongside macOS. Keep your Mac connected to power and the internet."))
            for target in info.targets where target.unavailableReason != nil {
                print("\(style.warning(target.name)): \(target.unavailableReason!)")
            }
            let availableTargets = info.targets.filter { $0.unavailableReason == nil }
            let target = try choose(availableTargets, style: style, name: { "\($0.name) \(style.dim("· up to \(sizeText($0.maximumBytes))"))" })
            let allSoftware = try await session.availableSoftware()
            output.finishActiveLine()
            let compatible = StorageAllocation.compatibleSoftware(allSoftware, for: target)
            guard !compatible.isEmpty else {
                throw InstallerError("No compatible images fit in the available space (\(sizeText(target.maximumBytes)) available).")
            }
            let software = try choose(compatible, style: style, name: { "\($0.presentation.title) \(style.dim("· requires \(sizeText($0.minimumBytes))"))" })
            let suggested = StorageAllocation.suggestedAllocationBytes(for: target, software: software)
            let amount = try parseSize(prompt("Space for Gravity Linux", default: "\(suggested)B", style: style))
            guard StorageAllocation.isValidAllocation(amount, on: target, requiredBytes: software.minimumBytes) else {
                throw InstallerError("Choose an installation size between \(sizeText(software.minimumBytes)) and \(sizeText(target.maximumBytes))")
            }
            let name = try prompt("Startup volume name", default: "Gravity Linux", style: style)
            let plan = try await session.plan(InstallSelection(targetID: target.id, softwareID: software.id, bytes: amount, name: name))
            print("\n\(style.bold("Review and install"))")
            for change in plan.changes { print("  \(style.cyan("•")) \(change)") }
            guard try prompt("Type INSTALL to begin", style: style) == "INSTALL" else { return }
            try await runAuthenticated(defaultAdministrator: info.administrator, demo: options.configuration.demo, style: style) { auth in
                try await session.install(planID: plan.id, credentials: auth)
            }
            output.finishActiveLine()
            print("\n\(restartGuide(name, style: style))")
        }
        if try prompt("Shut down now? y/N", style: style).lowercased() == "y" { try await session.powerOff(restart: false) }
    }

    static func formatManualCommands(_ commands: [String], style: TerminalStyle = .detect()) -> String {
        let header = style.bold("Manual commands:")
        let lines = commands.map { "  \(style.dim($0))" }.joined(separator: "\n")
        return "\(header)\n\(lines)"
    }

    static func restartGuide(_ name: String, style: TerminalStyle = .detect()) -> String {
        """
        \(style.success("One restart to finish:"))
          \(style.accent("1.")) Shut down and wait 20 seconds.
          \(style.accent("2.")) Hold your Mac’s power button continuously until “Loading startup options” appears.
          \(style.accent("3.")) Choose \(style.bold(name)), then Continue. If asked to select a volume to recover, pick Macintosh HD, then finalize with your macOS administrator login.
        \(style.dim("For more detailed steps, follow Apple’s recovery mode guide. \(GuideLinks.recovery.absoluteString)"))
        \(style.dim("When Startup Options appears, select \(name) instead of Options."))
        """
    }
}
