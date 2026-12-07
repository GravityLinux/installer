// SPDX-License-Identifier: GPL-2.0-only
import Foundation
import AppKit
import SwiftUI
import GravityCore

@main struct Launcher {
    private static var applicationLock: InstallerApplicationLock?
    static var initialLaunchOptions: LaunchOptions?

    static func releaseApplicationLock() {
        applicationLock = nil
    }

    static func reacquireApplicationLock() {
        applicationLock = try? InstallerApplicationLock.acquireForCurrentProcess()
    }

    private static func presentStartupAlert(_ message: String) {
        let app = NSApplication.shared
        app.setActivationPolicy(.regular)
        app.activate(ignoringOtherApps: true)
        let alert = NSAlert()
        alert.alertStyle = .critical
        alert.messageText = "Gravity Installer couldn’t start"
        alert.informativeText = message
        alert.addButton(withTitle: "Quit")
        alert.runModal()
    }

    static func main() {
        ProcessSignalSupport.ignoreBrokenPipe()
        do {
            applicationLock = try InstallerApplicationLock.acquireForCurrentProcess()
            var options = try LaunchOptions()
            options.configuration.enableClientDiagnosticLog()
            initialLaunchOptions = options
            if options.version { print(InstallerBuildInfo.current.description); return }
            if let destination = options.deploymentPath {
                defer {
                    if let cleanup = options.cleanupDirectory {
                        try? FileManager.default.removeItem(at: cleanup)
                    }
                }
                guard let source = options.configuration.appBundle, let expectedRelease = options.expectedRelease,
                      let channel = options.updateChannel, let base = options.installerBase, let latest = options.latestURL else {
                    throw InstallerError("App deployment requires a packaged app, release ID, channel, and update endpoints")
                }
                if let waitPID = options.waitPID {
                    guard InstallerUpdater.waitForProcessExit(pid: waitPID) else {
                        throw InstallerError("Timed out waiting for Gravity Installer to quit before updating")
                    }
                }
                let distribution = InstallerDistribution(
                    installationPath: destination.path,
                    channel: channel,
                    installerBaseURL: base,
                    latestURL: latest,
                    catalogURL: options.configuration.catalogURL,
                    repositoryURL: options.configuration.repositoryURL
                )
                let result = try InstallerApplication.install(
                    source: source,
                    destination: destination,
                    expectedRelease: expectedRelease,
                    distribution: distribution,
                    force: options.forceDeployment
                )
                InstallerUpdater.refreshCLIWrapper(for: destination)
                FileHandle.standardOutput.write(try JSONEncoder().encode(result) + Data([10]))
                if options.relaunchGUI {
                    try InstallerUpdater.relaunchInstalledGUI(app: destination, arguments: options.relaunchArguments)
                }
                return
            }
            if options.help { print(TerminalClient.formattedUsage()); return }
            if options.api || options.terminal || options.inspect || options.firmware != nil || options.handoff != nil {
                Task {
                    do { try await TerminalClient.run(options); exit(0) }
                    catch { FileHandle.standardError.write(Data(("Error: \(error.localizedDescription)\n").utf8)); exit(1) }
                }
                dispatchMain()
            } else {
                InstallerTheme.registerFonts(resources: options.configuration.resourceDirectory)
                GravityApp.main()
            }
        } catch {
            FileHandle.standardError.write(Data(("\(error.localizedDescription)\n\n\(TerminalClient.usage)\n").utf8))
            if isatty(STDERR_FILENO) == 0 && isatty(STDIN_FILENO) == 0 {
                presentStartupAlert(error.localizedDescription)
            }
            exit(2)
        }
    }
}
