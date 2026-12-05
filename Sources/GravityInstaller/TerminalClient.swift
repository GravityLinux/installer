// SPDX-License-Identifier: GPL-2.0-only
import Foundation
import GravityCore

final class TerminalOutput: @unchecked Sendable {
    let lock = NSLock()
    let api: Bool
    init(api: Bool) { self.api = api }
    func printJSON(_ object: Any) {
        lock.lock(); defer { lock.unlock() }
        if let data = try? JSONSerialization.data(withJSONObject: object, options: [.sortedKeys]) {
            try? FileHandle.standardOutput.write(contentsOf: data + Data([10]))
        }
    }
    func value<T: Encodable>(_ value: T) throws -> Any { try InstallerAPIServer.encodeValue(value) }
    func event(_ event: InstallEvent) {
        if api {
            printJSON(InstallerAPIServer.encodeEvent(event))
        } else {
            lock.lock(); defer { lock.unlock() }
            if event.fraction == nil || event.fraction == 1 {
                print("\n\(event.fraction == 1 ? "✓" : "→") \(event.title)\(event.detail.map { ": " + $0 } ?? "")\n  \(event.help)")
            } else if isatty(STDOUT_FILENO) != 0 {
                print(String(format: "\r  %3.0f%%", event.fraction! * 100), terminator: ""); fflush(stdout)
            }
        }
    }
}

enum TerminalClient {
    static let usage = """
    Gravity Linux Installer
      gravity-installer                         Open SwiftUI installer
      gravity-installer --version               Show installer version and build
      gravity-installer --tui              Interactive terminal installer
      gravity-installer --api              JSON Lines API on stdin/stdout
      gravity-installer --inspect          Print machine inspection as JSON
      gravity-installer --demo [--tui|--api]     Preview with no disk access
      gravity-installer --stage2 /Volumes/Gravity\\ Linux/Finish\\ Installation.app/Contents/Resources/stage2.json [--tui]
      gravity-installer --handoff-bundle DEST [--ipsw URL_OR_PATH]
      gravity-installer --fwextract SOURCE DEST  Rebuild saved firmware (optional: --board PROFILE_ID)
    Options: --resources PATH --developer|--no-developer
             --image-channel stable|experimental (with --developer)
      --catalog URL_OR_PATH --repository URL_OR_PATH  Override CDN image sources
    Developer flags: --allow-experimental-boards --bypass-image-checks
      --keep-downloads --verbose-logging|--quiet-logging
    Stage2 is automatic when launched from the installed recovery app.
    """

    static func prompt(_ text: String, default fallback: String? = nil) throws -> String {
        print(text + (fallback.map { " [\($0)]" } ?? "") + ": ", terminator: ""); fflush(stdout)
        guard let line = readLine() else { throw InstallerError("Input closed") }; return line.isEmpty ? (fallback ?? "") : line
    }

    static func choose<T>(_ items: [T], name: (T) -> String) throws -> T {
        guard !items.isEmpty else { throw InstallerError("There are no available choices") }
        for (i, item) in items.enumerated() { print("  \(i + 1). \(name(item))") }
        while true {
            if let n = Int(try prompt("Choose", default: "1")), items.indices.contains(n - 1) { return items[n - 1] }
            print("Enter a number from 1 to \(items.count).")
        }
    }

    static func credentials(_ administrator: String) throws -> Credentials {
        let user = try prompt("macOS administrator username", default: administrator)
        guard isatty(STDIN_FILENO) != 0 else {
            throw InstallerError("Password entry requires a terminal. For automation, pass credentials through --api stdin.")
        }
        guard let password = getpass("macOS administrator password: ") else { throw InstallerError("Password entry cancelled") }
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
            "enter your macos administrator password",
            "enter a valid macos machine-owner administrator login",
            "use the administrator account currently logged in to macos",
            "does not have administrator (sudo) privileges",
            "invalid administrator credentials",
            "apple rejected the administrator password",
            "apple authentication failed",
            "apple authentication timed out",
            "macos authorization timed out",
            "authentication or boot registration failed",
        ]
        return retryableSubstrings.contains(where: { message.contains($0) })
    }

    static func runAuthenticated(
        defaultAdministrator: String,
        demo: Bool,
        promptCredentials: (String) throws -> Credentials = credentials,
        onRetry: (String) -> Void = { message in
            print("\n✗ \(message)\nTry again, or press Ctrl-C to cancel.\n")
        },
        operation: (Credentials) async throws -> Void
    ) async throws {
        if demo {
            try await operation(Credentials(username: "demo", password: "demo"))
            return
        }
        while true {
            let auth = try promptCredentials(defaultAdministrator)
            do {
                try await operation(auth)
                return
            } catch {
                guard isRetryableCredentialError(error) else { throw error }
                onRetry(error.localizedDescription)
            }
        }
    }

    static func run(_ options: LaunchOptions) async throws {
        ProcessSignalSupport.installCleanupHandlers()
        let output = TerminalOutput(api: options.api || options.inspect || options.handoff != nil)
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
            return
        }
        if options.configuration.stage2URL != nil {
            let status = try await session.stage2Status()
            if options.inspect { output.printJSON(try output.value(status)); return }
            print("Finish installing \(status.name)\n\(InstallStep.check1TR.help)")
            if status.complete { print("Installation is already complete.") }
            else {
                guard status.in1TR && status.paired && status.ready else {
                    print(restartGuide(status.name))
                    throw InstallerError("Start the paired recovery in 1TR before finalizing")
                }
                guard try prompt("Type FINALIZE to continue") == "FINALIZE" else { return }
                try await runAuthenticated(defaultAdministrator: "", demo: options.configuration.demo) { auth in
                    try await session.finalize(credentials: auth)
                }
            }
            if try prompt("Restart now? y/N").lowercased() == "y" { try await session.powerOff(restart: true) }
            return
        }
        let info = try await session.inspect()
        if options.inspect { output.printJSON(try output.value(info)); return }
        print("\nInstall Gravity Linux · \(info.board?.productNumber ?? info.boardProfileID ?? info.model)\n")
        if let board = info.board { print("\(board.status) · \(board.notes)\n") }
        if !info.existing.isEmpty {
            let os = try choose(info.existing, name: { $0.name })
            enum ExistingChoice { case operation(MaintenanceOperation), quit }
            let choices = os.availableOperations.map(ExistingChoice.operation) + [.quit]
            let picked = try choose(choices, name: {
                switch $0 {
                case .operation(let op): return op.rawValue
                case .quit: return "quit"
                }
            })
            guard case .operation(let action) = picked else { return }
            let plan = try await session.planMaintenance(installationID: os.id, operation: action)
            for change in plan.changes { print("  • \(change)") }
            guard try prompt("Type \(action.confirmationWord) to continue") == action.confirmationWord else { return }
            try await runAuthenticated(defaultAdministrator: info.administrator, demo: options.configuration.demo) { auth in
                try await session.maintain(planID: plan.id, credentials: auth)
            }
            if action == .uninstall { print("Gravity Linux was removed."); return }
            print(restartGuide(os.name))
        } else {
            print("Gravity Linux runs alongside macOS. Keep your Mac connected to power and the internet.")
            for target in info.targets where target.unavailableReason != nil { print("\(target.name): \(target.unavailableReason!)") }
            let availableTargets = info.targets.filter { $0.unavailableReason == nil }
            let target = try choose(availableTargets, name: { "\($0.name) · up to \(sizeText($0.maximumBytes))" })
            let allSoftware = try await session.availableSoftware()
            let compatible = StorageAllocation.compatibleSoftware(allSoftware, for: target)
            guard !compatible.isEmpty else {
                throw InstallerError("No compatible images fit in the available space (\(sizeText(target.maximumBytes)) available).")
            }
            let software = try choose(compatible, name: { "\($0.presentation.title) · requires \(sizeText($0.minimumBytes))" })
            let suggested = StorageAllocation.suggestedAllocationBytes(for: target, software: software)
            let amount = try parseSize(prompt("Space for Gravity Linux", default: "\(suggested)B"))
            guard StorageAllocation.isValidAllocation(amount, on: target, requiredBytes: software.minimumBytes) else {
                throw InstallerError("Choose an installation size between \(sizeText(software.minimumBytes)) and \(sizeText(target.maximumBytes))")
            }
            let name = try prompt("Startup volume name", default: "Gravity Linux")
            let plan = try await session.plan(InstallSelection(targetID: target.id, softwareID: software.id, bytes: amount, name: name))
            print("\nReview and install")
            for change in plan.changes { print("  • \(change)") }
            guard try prompt("Type INSTALL to begin") == "INSTALL" else { return }
            try await runAuthenticated(defaultAdministrator: info.administrator, demo: options.configuration.demo) { auth in
                try await session.install(planID: plan.id, credentials: auth)
            }
            print(restartGuide(name))
        }
        if try prompt("Shut down now? y/N").lowercased() == "y" { try await session.powerOff(restart: false) }
    }

    static func restartGuide(_ name: String) -> String {
        """
        One restart to finish:
          1. Shut down and wait 20 seconds.
          2. Hold your Mac’s power button continuously until “Loading startup options” appears.
          3. Choose \(name), then Continue, and finalize with your macOS administrator login.
        Keep these steps on your phone: \(GuideLinks.recovery.absoluteString)
        """
    }
}
