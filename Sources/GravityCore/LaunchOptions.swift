// SPDX-License-Identifier: GPL-2.0-only
import Foundation

public struct LaunchOptions: Sendable {
    public var configuration: EngineConfiguration
    public var terminal = false
    public var api = false
    public var inspect = false
    public var help = false
    public var firmware: (URL, URL)?
    public var firmwareBoardID: String?
    public var handoff: URL?
    public var handoffIPSW: URL?
    public var previewDirectory: URL?
    public var closeWindowCheck: URL?
    public var version = false
    public var deploymentPath: URL?
    public var expectedRelease: String?
    public var updateChannel: String?
    public var installerBase: URL?
    public var latestURL: URL?
    public var forceDeployment = false
    public var noAutoUpdate = false
    public var waitPID: pid_t?
    public var cleanupDirectory: URL?
    public var relaunchGUI = false
    public var relaunchArguments: [String] = []
    private var catalogOverridden = false
    private var repositoryOverridden = false

    private static func parseSourceURL(_ path: String, description: String) throws -> URL {
        if path.contains("://") {
            guard let url = URL(string: path), let scheme = url.scheme, !scheme.isEmpty else {
                throw InstallerError("Invalid \(description): \(path)")
            }
            if !url.isFileURL && (url.host ?? "").isEmpty {
                throw InstallerError("Invalid \(description): \(path)")
            }
            try ReleaseCatalog.validateSource(url)
            return url
        }
        return URL(fileURLWithPath: path).standardizedFileURL
    }

    private static func parseWebEndpointURL(_ raw: String, option: String) throws -> URL {
        guard let url = URL(string: raw), let scheme = url.scheme, !scheme.isEmpty else {
            throw InstallerError("Invalid URL for \(option): \(raw)")
        }
        if !url.isFileURL && (url.host ?? "").isEmpty {
            throw InstallerError("Invalid URL for \(option): \(raw)")
        }
        try ReleaseCatalog.validateSource(url)
        return url
    }

    public init(
        _ arguments: [String] = Array(CommandLine.arguments.dropFirst()),
        preferences: DeveloperPreferences? = nil,
        resourceDirectory: URL? = nil,
        effectiveUID: uid_t = geteuid()
    ) throws {
        let bundle = Bundle.main.bundleURL.pathExtension == "app" ? Bundle.main.bundleURL : nil
        let resources = resourceDirectory ?? Bundle.main.resourceURL ?? URL(fileURLWithPath: FileManager.default.currentDirectoryPath).appendingPathComponent("Resources")
        let stage2 = resources.appendingPathComponent("stage2.json")
        configuration = EngineConfiguration(
            resourceDirectory: resources,
            appBundle: bundle,
            stage2URL: FileManager.default.fileExists(atPath: stage2.path) ? stage2 : nil
        )
        configuration.demo = Bundle.main.object(forInfoDictionaryKey: "GravityDemo") as? Bool == true
        // Asahi's Recovery app wrapper discards its launch arguments. Recovery
        // can supply AppKit/LaunchServices arguments that are not installer CLI
        // options. Tolerate those only for the embedded graphical launcher.
        let clientModes: Set<String> = [
            "--tui", "--api", "--inspect", "--version", "--help", "-h",
            "--fwextract", "--handoff-bundle", "--deploy-app", "--render-preview", "--check-window-close"
        ]
        let isCLIClient = arguments.contains(where: clientModes.contains)
        let recoveryGUI = configuration.stage2URL != nil && !isCLIClient
        let guiLaunch = !isCLIClient
        if let bundle, let distribution = try InstallerDistribution.read(from: bundle) {
            if let url = distribution.catalogURL { configuration.catalogURL = url }
            if let url = distribution.repositoryURL { configuration.repositoryURL = url }
        }
        let isRootAPI = effectiveUID == 0 && arguments.contains("--api")
        // Demo, preview, TUI, and root --api workers must not load saved GUI preferences.
        if !configuration.demo && !arguments.contains(where: { ["--tui", "--demo", "--render-preview", "--check-window-close"].contains($0) }) {
            if let saved = preferences ?? (isRootAPI ? nil : DeveloperPreferences.load()) {
                configuration.developer = saved.enabled
                configuration.developerOptions = saved.options
            }
        }
        let isAPIMode = arguments.contains("--api")
        var i = 0
        func value() throws -> String {
            i += 1
            guard i < arguments.count else { throw InstallerError("Missing value for \(arguments[i - 1])") }
            return arguments[i]
        }
        while i < arguments.count {
            switch arguments[i] {
            case "--tui": terminal = true
            case "--api": api = true
            case "--inspect": inspect = true
            case "--gui": break
            case "--demo": configuration.demo = true
            case "--developer":
                configuration.developer = true
                if !isAPIMode {
                    configuration.developerOptions.allowUnsupportedMacs = true
                }
            case "--no-developer": configuration.developer = false
            case "--image-channel":
                let channel = try value()
                guard ["stable", "experimental", "nightly"].contains(channel) else {
                    throw InstallerError("Image channel must be stable or experimental.")
                }
                configuration.developerOptions.releaseChannel = channel
            case "--allow-experimental-boards":
                configuration.developerOptions.allowUnsupportedMacs = true
            case "--bypass-image-checks": configuration.developerOptions.bypassImageChecks = true
            case "--keep-downloads": configuration.developerOptions.keepDownloads = true
            case "--discard-downloads": configuration.developerOptions.keepDownloads = false
            case "--resources": configuration.resourceDirectory = URL(fileURLWithPath: try value()).standardizedFileURL
            case "--catalog", "--repository":
                let option = arguments[i], path = try value()
                let url = try Self.parseSourceURL(path, description: "image metadata source")
                if option == "--catalog" { configuration.catalogURL = url; catalogOverridden = true }
                else { configuration.repositoryURL = url; repositoryOverridden = true }
            case "--stage2":
                if i + 1 < arguments.count && !arguments[i + 1].hasPrefix("--") {
                    configuration.stage2URL = URL(fileURLWithPath: try value()).standardizedFileURL
                } else if configuration.stage2URL == nil && !configuration.demo {
                    throw InstallerError("--stage2 requires the installed stage2.json path")
                } else if configuration.demo {
                    configuration.stage2URL = URL(fileURLWithPath: "/demo/stage2.json")
                }
            case "--handoff-bundle": handoff = URL(fileURLWithPath: try value()).standardizedFileURL
            case "--ipsw":
                handoffIPSW = try Self.parseSourceURL(try value(), description: "IPSW source")
            case "--fwextract": firmware = (URL(fileURLWithPath: try value()), URL(fileURLWithPath: try value()))
            case "--board": firmwareBoardID = try value()
            case "--render-preview": previewDirectory = URL(fileURLWithPath: try value()); configuration.demo = true
            case "--check-window-close": closeWindowCheck = URL(fileURLWithPath: try value()); configuration.demo = true
            case "--version": version = true
            case "--deploy-app": deploymentPath = URL(fileURLWithPath: try value()).standardizedFileURL
            case "--expected-release": expectedRelease = try value()
            case "--update-channel": updateChannel = try value()
            case "--installer-base":
                installerBase = try Self.parseWebEndpointURL(try value(), option: "--installer-base")
            case "--latest-url":
                latestURL = try Self.parseWebEndpointURL(try value(), option: "--latest-url")
            case "--force-deploy": forceDeployment = true
            case "--no-auto-update": noAutoUpdate = true
            case "--wait-pid":
                let raw = try value()
                guard let parsed = pid_t(raw), parsed > 1 else { throw InstallerError("Invalid PID for --wait-pid: \(raw)") }
                waitPID = parsed
            case "--cleanup-dir": cleanupDirectory = URL(fileURLWithPath: try value()).standardizedFileURL
            case "--relaunch-gui": relaunchGUI = true
            case "--relaunch-arg": relaunchArguments.append(try value())
            case "--help", "-h": help = true
            default:
                let arg = arguments[i]
                if guiLaunch && arg.hasPrefix("-psn_") {
                    // macOS LaunchServices process serial number argument.
                    break
                } else if guiLaunch && (arg.hasPrefix("-NS") || arg.hasPrefix("-Apple")) {
                    // macOS AppKit / LaunchServices defaults argument (typically followed by a value).
                    if i + 1 < arguments.count && !arguments[i + 1].hasPrefix("-") {
                        i += 1
                    }
                    break
                } else if !recoveryGUI {
                    throw InstallerError("Unknown option: \(arg)")
                }
            }
            i += 1
        }
        if handoff == nil && handoffIPSW != nil { throw InstallerError("--ipsw requires --handoff-bundle") }
        if handoff != nil && (firmware != nil || inspect || api || terminal || configuration.stage2URL != nil) {
            throw InstallerError("--handoff-bundle cannot be combined with another operation")
        }
        if firmwareBoardID != nil && firmware == nil { throw InstallerError("--board selects a firmware archive profile and requires --fwextract") }
        if deploymentPath == nil && (waitPID != nil || cleanupDirectory != nil || relaunchGUI || !relaunchArguments.isEmpty) {
            throw InstallerError("Update handoff options require --deploy-app")
        }
        _ = try resolvedConfiguration()
    }

    public func resolvedConfiguration(developer: Bool? = nil, options: DeveloperOptions? = nil) throws -> EngineConfiguration {
        var result = configuration
        result.developer = developer ?? configuration.developer
        result.developerOptions = options ?? configuration.developerOptions
        if result.developer {
            let sources = try result.developerOptions.sources(defaultCatalog: configuration.catalogURL, defaultRepository: configuration.repositoryURL)
            if !catalogOverridden { result.catalogURL = sources.catalog }
            if !repositoryOverridden { result.repositoryURL = sources.repository }
        }
        return result
    }
}
