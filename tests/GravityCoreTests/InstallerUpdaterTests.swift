// SPDX-License-Identifier: GPL-2.0-only
import Foundation
import Testing
@testable import GravityCore

private func makeUpdaterTestApp(at directory: URL, version: String, release: String, revision: String = "0123456789abcdef") throws -> URL {
    let app = directory.appendingPathComponent("Gravity Installer.app", isDirectory: true)
    let macOS = app.appendingPathComponent("Contents/MacOS", isDirectory: true)
    let resources = app.appendingPathComponent("Contents/Resources", isDirectory: true)
    try mkdir(macOS); try mkdir(resources)
    let info: [String: Any] = [
        "CFBundleIdentifier": InstallerBuildInfo.bundleIdentifier,
        "CFBundleExecutable": "gravity-installer",
        "CFBundleShortVersionString": version,
        "CFBundleVersion": "1",
        "GravityRelease": release,
        "GravityRevision": revision,
    ]
    let plistData = try PropertyListSerialization.data(fromPropertyList: info, format: .xml, options: 0)
    try write(plistData, to: app.appendingPathComponent("Contents/Info.plist"))
    let binary = macOS.appendingPathComponent("gravity-installer")
    try Data(contentsOf: URL(fileURLWithPath: "/usr/bin/true")).write(to: binary)
    try fm.setAttributes([.posixPermissions: 0o755], ofItemAtPath: binary.path)
    try write(Data("#!/bin/sh\nexit 0\n".utf8), to: resources.appendingPathComponent("launch.sh"))
    try fm.setAttributes([.posixPermissions: 0o755], ofItemAtPath: resources.appendingPathComponent("launch.sh").path)
    try write(Data("#!/bin/sh\necho wrapper-\(release)\n".utf8), to: resources.appendingPathComponent("gravity-installer"))
    try fm.setAttributes([.posixPermissions: 0o755], ofItemAtPath: resources.appendingPathComponent("gravity-installer").path)
    _ = try SystemCommands().run("/usr/bin/codesign", ["--force", "--sign", "-", binary.path], input: nil)
    return app
}

@Test func updaterManifestAndVersionComparisonRules() throws {
    let validSHA = String(repeating: "a", count: 64)
    let good = InstallerLatestManifest(version: "0.9.2", release: "v0.9.2", package: "installer-v0.9.2.tar.gz", sha256: validSHA)
    try good.validate()

    #expect(throws: (any Error).self) {
        try InstallerLatestManifest(version: "0.9", release: "v0.9.2", package: "installer-v0.9.2.tar.gz", sha256: validSHA).validate()
    }
    #expect(throws: (any Error).self) {
        try InstallerLatestManifest(version: "0.9.2", release: "v0.9.2", package: "../escape.tar.gz", sha256: validSHA).validate()
    }
    #expect(throws: (any Error).self) {
        try InstallerLatestManifest(version: "0.9.2", release: "v0.9.2", package: "installer-v0.9.2.tar.gz", sha256: "not-a-sha").validate()
    }

    let current = InstallerBuildInfo(version: "0.9.2", release: "v0.9.2", revision: "aaa")
    #expect(!InstallerUpdater.needsUpdate(current: current, candidate: good))
    #expect(InstallerUpdater.needsUpdate(current: InstallerBuildInfo(version: "0.9.1", release: "v0.9.1", revision: "aaa"), candidate: good))
    #expect(!InstallerUpdater.needsUpdate(current: InstallerBuildInfo(version: "0.9.3", release: "v0.9.3", revision: "aaa"), candidate: good))
    #expect(InstallerUpdater.needsUpdate(current: InstallerBuildInfo(version: "0.9.2", release: "abc1234", revision: "aaa"), candidate: good))
}

@Test func updaterCheckSupportsLatestJSONAndLegacyFallback() async throws {
    let validSHA = String(repeating: "b", count: 64)
    let dist = InstallerDistribution(
        installationPath: "/Applications/Gravity Installer.app",
        channel: "stable",
        installerBaseURL: URL(string: "https://github.com/GravityLinux/installer/releases/latest/download")!,
        latestURL: URL(string: "https://github.com/GravityLinux/installer/releases/latest/download/latest")!
    )
    #expect(InstallerUpdater.manifestURL(for: dist).absoluteString == "https://github.com/GravityLinux/installer/releases/latest/download/latest.json")

    let current = InstallerBuildInfo(version: "0.9.1", release: "v0.9.1", revision: "aaa")
    let jsonPayload = try JSONEncoder().encode(InstallerLatestManifest(version: "0.9.2", release: "v0.9.2", package: "installer-v0.9.2.tar.gz", sha256: validSHA))
    let jsonResult = try await InstallerUpdater.check(current: current, distribution: dist) { url in
        if url.lastPathComponent == "latest.json" { return jsonPayload }
        throw InstallerError("Unexpected URL \(url)")
    }
    #expect(jsonResult == .available(InstallerLatestManifest(version: "0.9.2", release: "v0.9.2", package: "installer-v0.9.2.tar.gz", sha256: validSHA)))

    // Legacy fallback when latest.json is missing (404).
    let legacyResult = try await InstallerUpdater.check(current: current, distribution: dist) { url in
        switch url.lastPathComponent {
        case "latest.json": throw InstallerError("404")
        case "latest": return Data("v0.9.2\n".utf8)
        case "installer-v0.9.2.tar.gz.sha256": return Data("\(validSHA)  installer-v0.9.2.tar.gz\n".utf8)
        default: throw InstallerError("Unexpected URL \(url)")
        }
    }
    #expect(legacyResult == .available(InstallerLatestManifest(version: nil, release: "v0.9.2", package: "installer-v0.9.2.tar.gz", sha256: validSHA)))
}

@Test func updaterEligibilityGuardsAndRelaunchFlagSanitization() throws {
    let temp = try TemporaryDirectory()
    let app = try makeUpdaterTestApp(at: temp.url, version: "0.9.1", release: "v0.9.1")
    let dist = InstallerDistribution(
        installationPath: app.path,
        channel: "stable",
        installerBaseURL: URL(string: "https://github.com/GravityLinux/installer/releases/latest/download")!,
        latestURL: URL(string: "https://github.com/GravityLinux/installer/releases/latest/download/latest")!
    )
    try write(try JSONEncoder().encode(dist), to: InstallerDistribution.location(in: app))

    let guiOptions = try LaunchOptions([], preferences: DeveloperPreferences())
    #expect(InstallerUpdater.shouldAutoUpdate(options: guiOptions, bundleURL: app, environment: [:]))
    #expect(!InstallerUpdater.shouldAutoUpdate(options: guiOptions, bundleURL: app, environment: ["GRAVITY_NO_AUTO_UPDATE": "1"]))
    #expect(!InstallerUpdater.shouldAutoUpdate(options: guiOptions, bundleURL: app, environment: ["GRAVITY_AUTO_UPDATED": "1"]))
    #expect(!InstallerUpdater.shouldAutoUpdate(options: try LaunchOptions(["--no-auto-update"], preferences: DeveloperPreferences()), bundleURL: app, environment: [:]))
    #expect(!InstallerUpdater.shouldAutoUpdate(options: try LaunchOptions(["--demo"], preferences: DeveloperPreferences()), bundleURL: app, environment: [:]))
    #expect(!InstallerUpdater.shouldAutoUpdate(options: try LaunchOptions(["--api"], preferences: DeveloperPreferences()), bundleURL: app, environment: [:]))
    #expect(!InstallerUpdater.shouldAutoUpdate(options: try LaunchOptions(["--inspect"], preferences: DeveloperPreferences()), bundleURL: app, environment: [:]))
    #expect(!InstallerUpdater.shouldAutoUpdate(options: guiOptions, bundleURL: temp.url, environment: [:]))

    let preserved = InstallerUpdater.relaunchArgumentsPreservingUserFlags([
        "-psn_0_12345", "-NSDocumentRevisionsDebugMode", "YES", "--no-auto-update", "--developer", "--tui", "--catalog", "https://cdn.gravitylinux.org/installer/installer_data.json"
    ])
    #expect(preserved == ["--developer", "--tui", "--catalog", "https://cdn.gravitylinux.org/installer/installer_data.json"])

    #expect(throws: (any Error).self) {
        _ = try LaunchOptions(["--relaunch-gui"], preferences: DeveloperPreferences())
    }
    #expect(throws: (any Error).self) {
        _ = try LaunchOptions(["--wait-pid", "1234"], preferences: DeveloperPreferences())
    }
}

@Test func updaterPrepareVerifiesChecksumAtomicallyReplacesAppAndRefreshesCLI() async throws {
    let temp = try TemporaryDirectory()
    let appsDir = temp.url.appendingPathComponent("Applications", isDirectory: true)
    let binDir = temp.url.appendingPathComponent("bin", isDirectory: true)
    let srcV1 = temp.url.appendingPathComponent("src-v1", isDirectory: true)
    let srcV2 = temp.url.appendingPathComponent("src-v2", isDirectory: true)
    let serverDir = temp.url.appendingPathComponent("server", isDirectory: true)
    try mkdir(appsDir); try mkdir(binDir); try mkdir(srcV1); try mkdir(srcV2); try mkdir(serverDir)

    let appV1 = try makeUpdaterTestApp(at: srcV1, version: "0.9.1", release: "v0.9.1")
    let _ = try makeUpdaterTestApp(at: srcV2, version: "0.9.2", release: "v0.9.2")
    let archiveURL = serverDir.appendingPathComponent("installer-v0.9.2.tar.gz")
    _ = try SystemCommands().run("/usr/bin/tar", ["-czf", archiveURL.path, "-C", srcV2.path, "Gravity Installer.app"], input: nil)
    let archiveData = try Data(contentsOf: archiveURL)
    let archiveSHA = archiveData.sha256.lowercased()

    let installedApp = appsDir.appendingPathComponent("Gravity Installer.app", isDirectory: true)
    let dist = InstallerDistribution(
        installationPath: installedApp.path,
        channel: "stable",
        installerBaseURL: serverDir,
        latestURL: serverDir.appendingPathComponent("latest")
    )
    _ = try InstallerApplication.install(source: appV1, destination: installedApp, expectedRelease: "v0.9.1", distribution: dist)
    try write(try JSONEncoder().encode(InstallerLatestManifest(version: "0.9.2", release: "v0.9.2", package: "installer-v0.9.2.tar.gz", sha256: archiveSHA)), to: serverDir.appendingPathComponent("latest.json"))

    // Checksum mismatch must fail and not leave staged files behind.
    let badManifest = InstallerLatestManifest(version: "0.9.2", release: "v0.9.2", package: "installer-v0.9.2.tar.gz", sha256: String(repeating: "0", count: 64))
    await #expect(throws: (any Error).self) {
        _ = try await InstallerUpdater.prepareUpdate(manifest: badManifest, distribution: dist, current: InstallerBuildInfo(version: "0.9.1", release: "v0.9.1", revision: "aaa"))
    }

    // Valid check + prepare + atomic swap + CLI wrapper refresh.
    let checkResult = try await InstallerUpdater.check(current: InstallerBuildInfo(version: "0.9.1", release: "v0.9.1", revision: "aaa"), distribution: dist)
    guard case let .available(manifest) = checkResult else {
        Issue.record("Expected update to be available")
        return
    }
    let prepared = try await InstallerUpdater.prepareUpdate(manifest: manifest, distribution: dist, current: InstallerBuildInfo(version: "0.9.1", release: "v0.9.1", revision: "aaa"))
    defer { try? fm.removeItem(at: prepared.stagingDirectory) }

    let deployArgs = InstallerUpdater.deployArguments(for: prepared, waitPID: 4242, cleanupDirectory: prepared.stagingDirectory, relaunchGUI: true, relaunchArguments: ["--developer"])
    #expect(deployArgs.contains("--wait-pid") && deployArgs.contains("4242") && deployArgs.contains("--relaunch-gui") && deployArgs.contains("--relaunch-arg"))

    let result = try InstallerApplication.install(source: prepared.appBundle, destination: installedApp, expectedRelease: manifest.release, distribution: dist)
    #expect(result.status == "updated" && result.build.version == "0.9.2" && result.build.release == "v0.9.2")
    InstallerUpdater.refreshCLIWrapper(for: installedApp, binDirectory: binDir)
    let wrapper = try String(contentsOf: binDir.appendingPathComponent("gravity-installer"), encoding: .utf8)
    #expect(wrapper.contains("wrapper-v0.9.2"))
}
