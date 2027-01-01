// SPDX-License-Identifier: GPL-2.0-only
import Foundation

/// Machine-readable release manifest (`latest.json`) published alongside `latest`.
public struct InstallerLatestManifest: Codable, Equatable, Sendable {
    public let version: String?
    public let release: String
    public let package: String
    public let sha256: String

    public init(version: String?, release: String, package: String, sha256: String) {
        self.version = version
        self.release = release
        self.package = package
        self.sha256 = sha256.lowercased()
    }

    public func validate() throws {
        if let version {
            try require(InstallerUpdater.isValidSemanticVersion(version), "Invalid installer version in update manifest")
        }
        try require(InstallerUpdater.isValidReleaseIdentifier(release), "Invalid installer release identifier in update manifest")
        try require(package == "installer-\(release).tar.gz", "Invalid installer package name in update manifest")
        let lower = sha256.lowercased()
        try require(lower.count == 64 && lower.allSatisfy { "0123456789abcdef".contains($0) }, "Invalid installer checksum in update manifest")
    }
}

public enum InstallerUpdateCheck: Equatable, Sendable {
    case upToDate
    case available(InstallerLatestManifest)
}

public struct PreparedInstallerUpdate: Sendable {
    public let stagingDirectory: URL
    public let appBundle: URL
    public let manifest: InstallerLatestManifest
    public let distribution: InstallerDistribution

    public var executableURL: URL {
        appBundle.appendingPathComponent("Contents/MacOS/gravity-installer")
    }
}

/// Checks for newer installer releases, verifies downloads, and coordinates atomic replacement.
public enum InstallerUpdater {
    public typealias DataFetcher = @Sendable (URL) async throws -> Data
    public static let maxArchiveBytes = 250 * 1024 * 1024

    public static func isValidSemanticVersion(_ version: String) -> Bool {
        let parts = version.split(separator: ".", omittingEmptySubsequences: false)
        return parts.count == 3 && parts.allSatisfy { !$0.isEmpty && $0.allSatisfy(\.isNumber) && UInt32($0) != nil }
    }

    public static func isValidReleaseIdentifier(_ release: String) -> Bool {
        !release.isEmpty && release.allSatisfy { $0.isASCII && ($0.isLetter || $0.isNumber || "._-".contains($0)) }
    }

    public static func manifestURL(for distribution: InstallerDistribution) -> URL {
        if distribution.latestURL.lastPathComponent == "latest" {
            return distribution.latestURL.deletingLastPathComponent().appendingPathComponent("latest.json")
        }
        return distribution.installerBaseURL.appendingPathComponent("latest.json")
    }

    public static func inPlaceUpdateIssue(destination: URL) -> String? {
        if geteuid() == 0 {
            return "Gravity Installer cannot auto-update while running as root. Quit and launch it as your normal macOS user."
        }
        let dest = destination.standardizedFileURL
        let parent = dest.deletingLastPathComponent()
        let user = NSUserName()
        if !fm.isWritableFile(atPath: parent.path) {
            return "Cannot update \(dest.path) because \(parent.path) is not writable by \(user)."
        }
        if fm.fileExists(atPath: dest.path) && !fm.isWritableFile(atPath: dest.path) {
            let owner = (try? fm.attributesOfItem(atPath: dest.path)[.ownerAccountName] as? String) ?? "another user"
            return "Cannot update \(dest.path) because it is owned by \(owner) and is not writable by \(user). Remove it with 'sudo rm -rf \"\(dest.path)\"' and reinstall without sudo."
        }
        let lockFile = InstallerApplicationLock.lockFileURL(for: dest)
        if fm.fileExists(atPath: lockFile.path) && !fm.isWritableFile(atPath: lockFile.path) {
            let owner = (try? fm.attributesOfItem(atPath: lockFile.path)[.ownerAccountName] as? String) ?? "another user"
            return "Cannot update \(dest.path) because its update lock (\(lockFile.path)) is owned by \(owner) and is not writable by \(user). Remove it with 'sudo rm -f \"\(lockFile.path)\"' and try again."
        }
        return nil
    }

    public static func canUpdateInPlace(destination: URL) -> Bool {
        inPlaceUpdateIssue(destination: destination) == nil
    }

    public static func installedDistribution(bundleURL: URL = Bundle.main.bundleURL) -> InstallerDistribution? {
        guard bundleURL.pathExtension == "app",
              let distribution = try? InstallerDistribution.read(from: bundleURL),
              URL(fileURLWithPath: distribution.installationPath).standardizedFileURL == bundleURL.standardizedFileURL else {
            return nil
        }
        return distribution
    }

    public static func shouldAutoUpdate(
        options: LaunchOptions,
        bundleURL: URL = Bundle.main.bundleURL,
        environment: [String: String] = ProcessInfo.processInfo.environment
    ) -> Bool {
        if options.noAutoUpdate { return false }
        if environment["GRAVITY_NO_AUTO_UPDATE"] == "1" || environment["GRAVITY_AUTO_UPDATED"] == "1" { return false }
        if options.configuration.demo || options.configuration.stage2URL != nil { return false }
        if options.api || options.inspect || options.firmware != nil || options.handoff != nil ||
            options.deploymentPath != nil || options.previewDirectory != nil || options.closeWindowCheck != nil ||
            options.version || options.help {
            return false
        }
        return installedDistribution(bundleURL: bundleURL) != nil
    }

    public static func needsUpdate(current: InstallerBuildInfo, candidate: InstallerLatestManifest) -> Bool {
        if current.release == candidate.release { return false }
        if let candidateVersion = candidate.version,
           isValidSemanticVersion(current.version),
           isValidSemanticVersion(candidateVersion) {
            let cmp = current.version.compare(candidateVersion, options: .numeric)
            if cmp == .orderedDescending { return false }
            if cmp == .orderedAscending { return true }
            return current.release != candidate.release
        }
        return current.release != candidate.release
    }

    public static func check(
        current: InstallerBuildInfo = .current,
        distribution: InstallerDistribution,
        fetch: DataFetcher? = nil
    ) async throws -> InstallerUpdateCheck {
        try distribution.validate()
        let loader = fetch ?? { url in
            try await Self.fetchData(from: url, requestTimeout: 6, resourceTimeout: 12, maxBytes: 1_048_576)
        }
        let manifest: InstallerLatestManifest
        if let data = try? await loader(manifestURL(for: distribution)),
           let decoded = try? JSONDecoder().decode(InstallerLatestManifest.self, from: data) {
            let normalized = InstallerLatestManifest(version: decoded.version, release: decoded.release, package: decoded.package, sha256: decoded.sha256)
            try normalized.validate()
            manifest = normalized
        } else {
            // Backwards-compatible fallback for servers serving plain `latest` + `.sha256`.
            let latestData = try await loader(distribution.latestURL)
            let release = String(decoding: latestData, as: UTF8.self).trimmingCharacters(in: .whitespacesAndNewlines)
            try require(isValidReleaseIdentifier(release), "Invalid installer release version")
            let package = "installer-\(release).tar.gz"
            let shaURL = distribution.installerBaseURL.appendingPathComponent(package + ".sha256")
            let shaData = try await loader(shaURL)
            let line = String(decoding: shaData, as: UTF8.self).trimmingCharacters(in: .whitespacesAndNewlines)
            let fields = line.split(whereSeparator: \.isWhitespace).map(String.init)
            try require(fields.count == 2 && fields[1] == package, "Invalid installer checksum manifest")
            let normalized = InstallerLatestManifest(version: nil, release: release, package: package, sha256: fields[0])
            try normalized.validate()
            manifest = normalized
        }
        return needsUpdate(current: current, candidate: manifest) ? .available(manifest) : .upToDate
    }

    public static func prepareUpdate(
        manifest: InstallerLatestManifest,
        distribution: InstallerDistribution,
        current: InstallerBuildInfo = .current,
        download: DataFetcher? = nil,
        commands: CommandRunning = SystemCommands()
    ) async throws -> PreparedInstallerUpdate {
        try manifest.validate()
        try distribution.validate()
        let staging = fm.temporaryDirectory.appendingPathComponent("gravity-update-\(UUID().uuidString)", isDirectory: true)
        try mkdir(staging)
        do {
            let packageURL = distribution.installerBaseURL.appendingPathComponent(manifest.package)
            let loader = download ?? { url in
                try await Self.fetchData(from: url, requestTimeout: 30, resourceTimeout: 120, maxBytes: Self.maxArchiveBytes)
            }
            let archiveData = try await loader(packageURL)
            try require(!archiveData.isEmpty && archiveData.count <= maxArchiveBytes, "Downloaded installer archive has an invalid size")
            let actualSHA = archiveData.sha256.lowercased()
            try require(actualSHA == manifest.sha256.lowercased(), "Downloaded installer archive checksum mismatch")

            let archiveFile = staging.appendingPathComponent(manifest.package)
            try write(archiveData, to: archiveFile)
            let extractDir = staging.appendingPathComponent("extracted", isDirectory: true)
            try mkdir(extractDir)
            _ = try commands.run("/usr/bin/tar", ["-xzf", archiveFile.path, "-C", extractDir.path], input: nil)
            try? fm.removeItem(at: archiveFile)

            let appBundle = extractDir.appendingPathComponent("Gravity Installer.app", isDirectory: true)
            let executable = appBundle.appendingPathComponent("Contents/MacOS/gravity-installer")
            try require(fm.isExecutableFile(atPath: executable.path), "The downloaded release archive has no installer app")
            let build = try InstallerBuildInfo.read(appBundle)
            try require(build.release == manifest.release, "Downloaded installer release does not match manifest")
            if isValidSemanticVersion(current.version) && current.version.compare(build.version, options: .numeric) == .orderedDescending {
                throw InstallerError("Installed Gravity Installer is newer than the downloaded release")
            }
            _ = try commands.run("/usr/bin/codesign", ["--verify", "--strict", "--ignore-resources", executable.path], input: nil)
            return PreparedInstallerUpdate(stagingDirectory: staging, appBundle: appBundle, manifest: manifest, distribution: distribution)
        } catch {
            try? fm.removeItem(at: staging)
            throw error
        }
    }

    public static func deployArguments(
        for prepared: PreparedInstallerUpdate,
        waitPID: pid_t? = nil,
        cleanupDirectory: URL? = nil,
        relaunchGUI: Bool = false,
        relaunchArguments: [String] = []
    ) -> [String] {
        var args = [
            "--deploy-app", prepared.distribution.installationPath,
            "--expected-release", prepared.manifest.release,
            "--update-channel", prepared.distribution.channel,
            "--installer-base", prepared.distribution.installerBaseURL.absoluteString,
            "--latest-url", prepared.distribution.latestURL.absoluteString
        ]
        if let catalog = prepared.distribution.catalogURL {
            args += ["--catalog", catalog.absoluteString]
        }
        if let repo = prepared.distribution.repositoryURL {
            args += ["--repository", repo.absoluteString]
        }
        if let waitPID {
            args += ["--wait-pid", String(waitPID)]
        }
        if let cleanupDirectory {
            args += ["--cleanup-dir", cleanupDirectory.path]
        }
        if relaunchGUI {
            args.append("--relaunch-gui")
        }
        for arg in relaunchArguments {
            args += ["--relaunch-arg", arg]
        }
        return args
    }

    public static func waitForProcessExit(pid: pid_t, timeoutSeconds: Double = 15) -> Bool {
        let deadline = Date().addingTimeInterval(timeoutSeconds)
        while Date() < deadline {
            if kill(pid, 0) != 0 && errno == ESRCH { return true }
            Thread.sleep(forTimeInterval: 0.05)
        }
        return kill(pid, 0) != 0 && errno == ESRCH
    }

    public static func refreshCLIWrapper(for installedApp: URL, binDirectory: URL? = nil) {
        let cliSource = installedApp.appendingPathComponent("Contents/Resources/gravity-installer")
        guard fm.fileExists(atPath: cliSource.path) else { return }
        let targetDir: URL
        if let binDirectory {
            targetDir = binDirectory
        } else if installedApp.deletingLastPathComponent().standardizedFileURL.path == "/Applications" {
            targetDir = URL(fileURLWithPath: "/usr/local/bin", isDirectory: true)
        } else {
            return
        }
        let target = targetDir.appendingPathComponent("gravity-installer")
        let writable = fm.fileExists(atPath: targetDir.path)
            ? fm.isWritableFile(atPath: targetDir.path) && (!fm.fileExists(atPath: target.path) || fm.isWritableFile(atPath: target.path))
            : fm.isWritableFile(atPath: targetDir.deletingLastPathComponent().path)
        guard writable else { return }
        do {
            try mkdir(targetDir)
            let data = try Data(contentsOf: cliSource)
            try write(data, to: target)
            try fm.setAttributes([.posixPermissions: 0o755], ofItemAtPath: target.path)
        } catch {
            // Keep app updates non-fatal if /usr/local/bin cannot be updated.
        }
    }

    public static func launchDetachedGUIUpdate(
        prepared: PreparedInstallerUpdate,
        currentPID: pid_t = getpid(),
        relaunchArguments: [String] = []
    ) throws {
        let process = Process()
        process.executableURL = prepared.executableURL
        process.arguments = deployArguments(
            for: prepared,
            waitPID: currentPID,
            cleanupDirectory: prepared.stagingDirectory,
            relaunchGUI: true,
            relaunchArguments: relaunchArguments
        )
        process.standardInput = FileHandle.nullDevice
        process.standardOutput = FileHandle.nullDevice
        process.standardError = FileHandle.nullDevice
        try process.run()
    }

    public static func applySynchronously(
        prepared: PreparedInstallerUpdate
    ) throws {
        let dest = URL(fileURLWithPath: prepared.distribution.installationPath)
        if let issue = inPlaceUpdateIssue(destination: dest) {
            throw InstallerError(issue)
        }
        let args = deployArguments(for: prepared, cleanupDirectory: prepared.stagingDirectory)
        let process = Process()
        process.executableURL = prepared.executableURL
        process.arguments = args
        let stderrPipe = Pipe()
        process.standardOutput = FileHandle.nullDevice
        process.standardError = stderrPipe
        try process.run()
        process.waitUntilExit()
        if process.terminationStatus != 0 {
            let errText = String(decoding: stderrPipe.fileHandleForReading.readDataToEndOfFile(), as: UTF8.self)
                .trimmingCharacters(in: .whitespacesAndNewlines)
            throw InstallerError(errText.isEmpty ? "Failed to apply installer update" : errText)
        }
    }

    public static func relaunchInstalledGUI(app: URL, arguments: [String] = []) throws {
        let process = Process()
        process.executableURL = URL(fileURLWithPath: "/usr/bin/open")
        process.arguments = ["-n", app.path, "--args", "--no-auto-update"] + arguments
        process.standardInput = FileHandle.nullDevice
        process.standardOutput = FileHandle.nullDevice
        process.standardError = FileHandle.nullDevice
        try process.run()
        process.waitUntilExit()
        try require(process.terminationStatus == 0, "Could not relaunch Gravity Installer after updating")
    }

    public static func relaunchArgumentsPreservingUserFlags(_ rawArguments: [String]) -> [String] {
        var result: [String] = []
        var i = 0
        while i < rawArguments.count {
            let arg = rawArguments[i]
            if arg == "--no-auto-update" || arg.hasPrefix("-psn_") {
                i += 1; continue
            }
            if arg.hasPrefix("-NS") || arg.hasPrefix("-Apple") {
                i += 1
                if i < rawArguments.count && !rawArguments[i].hasPrefix("-") { i += 1 }
                continue
            }
            result.append(arg)
            i += 1
        }
        return result
    }

    private static func fetchData(from url: URL, requestTimeout: TimeInterval, resourceTimeout: TimeInterval, maxBytes: Int) async throws -> Data {
        try ReleaseCatalog.validateSource(url)
        if url.isFileURL {
            let data = try Data(contentsOf: url)
            try require(data.count <= maxBytes, "Installer update response exceeded size limit")
            return data
        }
        let configuration = URLSessionConfiguration.ephemeral
        configuration.timeoutIntervalForRequest = requestTimeout
        configuration.timeoutIntervalForResource = resourceTimeout
        configuration.waitsForConnectivity = false
        let session = URLSession(configuration: configuration)
        defer { session.invalidateAndCancel() }
        var request = URLRequest(url: url, cachePolicy: .reloadIgnoringLocalCacheData)
        request.setValue("no-cache", forHTTPHeaderField: "Cache-Control")
        let (data, response) = try await session.data(for: request)
        guard let http = response as? HTTPURLResponse else {
            throw InstallerError("Invalid response while checking for updates")
        }
        try require(http.statusCode == 200, "Update server returned HTTP \(http.statusCode)")
        if let finalURL = http.url { try ReleaseCatalog.validateSource(finalURL) }
        try require(data.count <= maxBytes, "Installer update response exceeded size limit")
        return data
    }
}
