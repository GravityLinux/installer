// SPDX-License-Identifier: GPL-2.0-only
import Foundation

public enum InstallStep: String, Codable, CaseIterable, Sendable {
    case inspecting, metadata, package, stage1, ipsw, validateRecovery, decodeRecovery, verifyRecovery
    case resize, createStub, volumes, systemVolume, dataVolume, preboot, bootability, restoreFirmware, administrators
    case recoveryVolume, compressRecovery, stage2App, partition, format, calibration, wifi, bluetooth, multitouch, kernel, boardFirmware, firmwareArchive
    case systemImage, systemFiles, extras, bootObject, installerData, reducedSecurity, defaultBoot, restart
    case check1TR, externalPreboot, securityPolicy, registerBoot, finish, complete, repair, uninstall
    public var title: String {
        switch self {
        case .inspecting: return "Checking this Mac"
        case .metadata: return "Loading available software"
        case .package: return "Opening the Gravity Linux package"
        case .stage1: return "Downloading the startup bootloader"
        case .ipsw: return "Opening Apple restore firmware"
        case .validateRecovery: return "Checking recovery compatibility, this may take a while"
        case .decodeRecovery: return "Decoding recovery"
        case .verifyRecovery: return "Verifying recovery"
        case .resize: return "Making room for Gravity Linux"
        case .createStub: return "Creating the startup partition"
        case .volumes: return "Preparing APFS volumes"
        case .systemVolume: return "Setting up the System volume"
        case .dataVolume: return "Setting up the Data volume"
        case .preboot: return "Setting up Preboot"
        case .bootability: return "Installing Apple bootability tools"
        case .restoreFirmware: return "Installing Apple restore firmware"
        case .administrators: return "Preparing administrator authentication"
        case .recoveryVolume: return "Installing recovery"
        case .compressRecovery: return "Compressing recovery"
        case .stage2App: return "Preparing the recovery installer"
        case .partition: return "Creating Linux partitions"
        case .format: return "Formatting the EFI partition"
        case .calibration: return "Collecting this Mac’s radio calibration"
        case .wifi: return "Collecting Wi-Fi firmware"
        case .bluetooth: return "Collecting Bluetooth firmware"
        case .multitouch: return "Collecting multitouch firmware"
        case .kernel: return "Collecting USB controller firmware"
        case .boardFirmware: return "Collecting firmware"
        case .firmwareArchive: return "Saving firmware for future updates"
        case .systemImage: return "Writing the Linux system image"
        case .systemFiles: return "Copying system files"
        case .extras: return "Downloading additional files"
        case .bootObject: return "Building the startup boot object"
        case .installerData: return "Saving installation information"
        case .reducedSecurity: return "Preparing recovery startup"
        case .defaultBoot: return "Selecting Gravity Linux for startup"
        case .restart: return "Ready for startup options"
        case .check1TR: return "Checking startup options"
        case .externalPreboot: return "Preparing external Preboot authentication"
        case .securityPolicy: return "Authorizing the Linux startup policy"
        case .registerBoot: return "Registering Gravity Linux"
        case .finish: return "Finishing installation"
        case .complete: return "Gravity Linux is installed"
        case .repair: return "Repairing startup files"
        case .uninstall: return "Removing Gravity Linux"
        }
    }
    public var help: String {
        switch self {
        case .inspecting: return "Checking the model, macOS version, boot environment, and partition layout."
        case .metadata: return "Checking the CDN for available installation images compatible with this Mac."
        case .package: return "Only the needed parts of the software archive are downloaded."
        case .stage1: return "Fetching stage1 from the selected CDN and checking its SHA-256 before changing partitions."
        case .ipsw: return "Apple restore firmware provides the boot files and recovery environment this Mac needs."
        case .validateRecovery: return "Recovery and the firmware required by this board are checked before any partition changes."
        case .decodeRecovery: return "macOS is decoding the Apple recovery image. This needs at least 4 GiB of temporary free space."
        case .verifyRecovery: return "Checking the qualified recovery SHA-256 pins and Apple disk image checksums."
        case .resize: return "Apple’s APFS tool is shrinking macOS. This may take a long while and your Mac may briefly stop responding; let it finish."
        case .createStub, .volumes: return "Creating a separate Apple boot environment for Gravity Linux. Keep your Mac connected to power."
        case .systemVolume, .dataVolume: return "These small APFS volumes let Apple’s startup system recognize Gravity Linux."
        case .preboot, .bootability, .restoreFirmware: return "Copying the boot files for this exact Mac and Apple restore build."
        case .administrators: return "Copying macOS machine-owner records so Apple can authenticate startup changes."
        case .recoveryVolume: return "Installing a recovery environment paired with Gravity Linux."
        case .compressRecovery: return "Using APFS transparent LZFSE compression, then reading back the image to verify it."
        case .stage2App: return "Saving this same installer on the new startup volume so it can finish offline in recovery."
        case .partition, .format: return "Preparing the EFI and Linux partitions inside the space you reviewed."
        case .calibration: return "Saving factory calibration from this Mac, bound to its own Wi-Fi and Bluetooth addresses."
        case .wifi: return "Collecting the Wi-Fi firmware and configuration required by this board."
        case .bluetooth: return "Collecting the Bluetooth firmware and configuration required by this board."
        case .multitouch: return "Converting any multitouch firmware provided by the selected restore identity."
        case .kernel: return "Extracting this board’s required firmware from Apple’s kernel cache."
        case .boardFirmware: return "Collecting Wi-Fi, Bluetooth, multitouch, camera, USB, and calibration firmware for this Mac."
        case .firmwareArchive: return "Saving the original firmware and calibration so future updates can rebuild the same package."
        case .systemImage: return "Writing the selected image to its Linux partition and checking its archive CRC."
        case .systemFiles: return "Copying boot and system files. Keep your Mac plugged in and awake."
        case .extras: return "Fetching the additional files defined for this release. Stay connected to the internet."
        case .bootObject: return "Preserving the EFI partition identifiers and applying this board’s boot object alignment."
        case .installerData: return "Saving restore metadata and partition identities for repairs and firmware updates."
        case .reducedSecurity, .defaultBoot: return "Apple requires a macOS machine-owner login to select the new startup environment."
        case .restart: return "Shut down, wait 20 seconds, then hold the power button until startup options appear."
        case .check1TR: return "Finalization requires One True Recovery and the recovery environment paired with this installation."
        case .externalPreboot: return "Copying the matching administrator records for Apple’s external-volume boot registration."
        case .securityPolicy: return "This startup policy applies to Gravity Linux’s volume group. macOS keeps its own security policy."
        case .registerBoot: return "Registering Graviton with Apple’s boot system using the existing entry point and address parameters."
        case .finish: return "Restoring the startup volume’s final markers. Don’t shut down until this finishes."
        case .complete: return "Restart to use Gravity Linux. Hold the power button at startup to choose macOS."
        case .repair: return "Refreshing startup authentication while preserving the Linux files and settings."
        case .uninstall: return "Removing only partitions recorded by this installation, then returning adjacent free space to macOS."
        }
    }
}
public struct InstallEvent: Codable, Sendable {
    public let step: InstallStep
    public let fraction: Double?
    public let detail: String?
    public let command: String?
    public let boardHelp: String?
    public let operationTitle: String?
    public init(_ step: InstallStep, fraction: Double? = nil, detail: String? = nil, command: String? = nil, help: String? = nil, title: String? = nil) {
        self.step = step; self.fraction = fraction; self.detail = detail; self.command = command; self.boardHelp = help; self.operationTitle = title
    }
    public var help: String { boardHelp ?? step.help }
    public var title: String { operationTitle ?? step.title }
}
public typealias EventSink = @Sendable (InstallEvent) -> Void

public enum InstallationMode: String, Codable, Sendable {
    case linux, uefi, bootloader
}
public enum SoftwareKind: String, Codable, Equatable, Sendable {
    case desktopKDE, desktopGNOME, desktopSway, minimal, uefiOnly, tetheredBoot, custom
    public var isDesktop: Bool {
        switch self {
        case .desktopKDE, .desktopGNOME, .desktopSway: return true
        case .minimal, .uefiOnly, .tetheredBoot, .custom: return false
        }
    }
}
public struct SoftwareDescription: Codable, Equatable, Sendable {
    public let kind: SoftwareKind
    public let title: String
    public let summary: String
    public let symbolName: String
    public let badge: String?
    public let isRecommended: Bool
    public init(kind: SoftwareKind, title: String, summary: String, symbolName: String, badge: String? = nil, isRecommended: Bool = false) {
        self.kind = kind; self.title = title; self.summary = summary
        self.symbolName = symbolName; self.badge = badge; self.isRecommended = isRecommended
    }
    public static func resolve(name: String, mode: InstallationMode, developer: Bool) -> SoftwareDescription {
        if mode == .bootloader {
            return SoftwareDescription(kind: .tetheredBoot, title: "Tethered boot",
                summary: "Bootloader only in a development configuration",
                symbolName: "chevron.left.forwardslash.chevron.right", badge: "Developer")
        }
        if mode == .uefi {
            let title = name.lowercased().contains("minimal") ? "Minimal" : name
            return SoftwareDescription(kind: .uefiOnly, title: title,
                summary: "Just the startup firmware, to install another distribution",
                symbolName: "square.3.layers.3d", badge: developer ? "Developer" : nil)
        }
        let lower = name.lowercased()
        if lower.contains("kde") || lower.contains("plasma") {
            return SoftwareDescription(kind: .desktopKDE, title: "KDE Plasma",
                summary: "Familiar and customizable.", symbolName: "desktopcomputer", isRecommended: true)
        }
        if lower.contains("gnome") {
            return SoftwareDescription(kind: .desktopGNOME, title: "GNOME",
                summary: "Calm and focused, with fewer settings.", symbolName: "desktopcomputer")
        }
        if lower.contains("sway") {
            return SoftwareDescription(kind: .desktopSway, title: "Sway",
                summary: "Tiling windows, driven by the keyboard.", symbolName: "desktopcomputer")
        }
        if lower.contains("minimal") {
            return SoftwareDescription(kind: .minimal, title: "Minimal",
                summary: "Command line only, no desktop", symbolName: "terminal",
                badge: developer ? "Developer" : nil)
        }
        return SoftwareDescription(kind: .custom, title: name,
            summary: "Command line only, no desktop", symbolName: "terminal",
            badge: developer ? "Developer" : nil)
    }
}
public struct Software: Codable, Identifiable, Equatable, Sendable {
    public let id: String
    public let name: String
    public let minimumBytes: Int64
    public let recommendedBytes: Int64
    public let developer: Bool
    public var mode: InstallationMode = .linux
    public var kind: SoftwareKind
    public var presentation: SoftwareDescription
    public init(id: String, name: String, minimumBytes: Int64, recommendedBytes: Int64, developer: Bool,
                mode: InstallationMode = .linux, kind: SoftwareKind? = nil, presentation: SoftwareDescription? = nil) {
        self.id = id; self.name = name; self.minimumBytes = minimumBytes
        self.recommendedBytes = recommendedBytes; self.developer = developer; self.mode = mode
        let resolved = presentation ?? SoftwareDescription.resolve(name: name, mode: mode, developer: developer)
        self.kind = kind ?? resolved.kind
        self.presentation = resolved
    }
    enum CodingKeys: String, CodingKey {
        case id, name, minimumBytes, recommendedBytes, developer, mode, kind, presentation
    }
    public init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        let id = try c.decode(String.self, forKey: .id)
        let name = try c.decode(String.self, forKey: .name)
        let minimumBytes = try c.decode(Int64.self, forKey: .minimumBytes)
        let recommendedBytes = try c.decode(Int64.self, forKey: .recommendedBytes)
        let developer = try c.decode(Bool.self, forKey: .developer)
        let mode = try c.decodeIfPresent(InstallationMode.self, forKey: .mode) ?? .linux
        let presentation = try c.decodeIfPresent(SoftwareDescription.self, forKey: .presentation)
            ?? SoftwareDescription.resolve(name: name, mode: mode, developer: developer)
        let kind = try c.decodeIfPresent(SoftwareKind.self, forKey: .kind) ?? presentation.kind
        self.init(id: id, name: name, minimumBytes: minimumBytes, recommendedBytes: recommendedBytes,
                  developer: developer, mode: mode, kind: kind, presentation: presentation)
    }
}
public enum StorageTargetKind: String, Codable, Sendable { case resize, free }
public struct StorageTarget: Codable, Identifiable, Equatable, Sendable {
    public let id: String
    public let name: String
    public let kind: String
    public let totalBytes: Int64
    public let freeBytes: Int64
    public let maximumBytes: Int64
    public var unavailableReason: String? = nil
    public var existingFreeBytes: Int64? = nil
    public init(id: String, name: String, kind: String, totalBytes: Int64, freeBytes: Int64,
                maximumBytes: Int64, unavailableReason: String? = nil, existingFreeBytes: Int64? = nil) {
        self.id = id; self.name = name; self.kind = kind; self.totalBytes = totalBytes
        self.freeBytes = freeBytes; self.maximumBytes = maximumBytes
        self.unavailableReason = unavailableReason; self.existingFreeBytes = existingFreeBytes
    }
    public var targetKind: StorageTargetKind { kind == "resize" ? .resize : .free }
    public var isResizable: Bool { targetKind == .resize }
    public var unallocatedBytes: Int64 { kind == "free" ? alignDown(totalBytes) : existingFreeBytes ?? 0 }
    public var diagramTotalBytes: Int64 { totalBytes + (kind == "resize" ? unallocatedBytes : 0) }
    /// Existing free space is used first. macOS is only ever shrunk.
    public func shrinkBytes(for allocation: Int64) -> Int64 { kind == "resize" ? max(0, allocation - unallocatedBytes) : 0 }
    public func unusedBytes(for allocation: Int64) -> Int64 { max(0, unallocatedBytes - allocation) }
    public func resizedMacOSBytes(for allocation: Int64) -> Int64? {
        let change = shrinkBytes(for: allocation)
        return change == 0 ? nil : alignDown(totalBytes - change)
    }
    public func boundedAllocation(_ requestedBytes: Int64) -> Int64 { min(maximumBytes, max(0, alignDown(requestedBytes))) }
    public func canAllocate(_ allocation: Int64, minimumBytes: Int64) -> Bool { allocation >= alignDown(minimumBytes) && allocation <= maximumBytes }
    public func canHost(_ software: Software) -> Bool { unavailableReason == nil && maximumBytes >= alignDown(software.minimumBytes) }
}
public enum MaintenanceOperation: String, Codable, CaseIterable, Sendable {
    case repair, upgrade, uninstall
    public var title: String {
        switch self {
        case .repair: return "Repair"
        case .upgrade: return "Repair or upgrade firmware"
        case .uninstall: return "Uninstall"
        }
    }
    public var subtitle: String {
        switch self {
        case .repair: return "Refresh startup firmware and fix boot problems. Your files and settings in Gravity Linux are kept."
        case .upgrade: return "Update startup firmware and fix boot problems. Your files and settings in Gravity Linux are kept."
        case .uninstall: return "Remove Gravity Linux and give its space back to macOS."
        }
    }
    public var iconName: String {
        switch self {
        case .repair: return "wrench"
        case .upgrade: return "cpu"
        case .uninstall: return "trash"
        }
    }
    public var actionTitle: String { self == .uninstall ? "Uninstall" : "Install" }
    public var reviewHeading: String { self == .uninstall ? "Review and uninstall" : "Review and install" }
    public var confirmationWord: String { rawValue.uppercased() }
}
public struct ExistingInstallation: Codable, Identifiable, Sendable {
    public let id: String
    public let name: String
    public let needsFinalization: Bool
    public let canUninstall: Bool
    public var canRepair: Bool = true
    public var canUpgrade: Bool = true
    public var isIncomplete: Bool = false
    public var availableOperations: [MaintenanceOperation] {
        var ops: [MaintenanceOperation] = []
        if canRepair { ops.append(.repair) }
        if canUpgrade { ops.append(.upgrade) }
        if canUninstall { ops.append(.uninstall) }
        return ops
    }
    public init(id: String, name: String, needsFinalization: Bool, canUninstall: Bool,
                canRepair: Bool = true, canUpgrade: Bool = true, isIncomplete: Bool = false) {
        self.id = id; self.name = name; self.needsFinalization = needsFinalization; self.canUninstall = canUninstall
        self.canRepair = canRepair; self.canUpgrade = canUpgrade; self.isIncomplete = isIncomplete
    }
    enum CodingKeys: String, CodingKey {
        case id, name, needsFinalization, canUninstall, canRepair, canUpgrade, isIncomplete
    }
    public init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        id = try c.decode(String.self, forKey: .id)
        name = try c.decode(String.self, forKey: .name)
        needsFinalization = try c.decode(Bool.self, forKey: .needsFinalization)
        canUninstall = try c.decode(Bool.self, forKey: .canUninstall)
        canRepair = try c.decodeIfPresent(Bool.self, forKey: .canRepair) ?? true
        canUpgrade = try c.decodeIfPresent(Bool.self, forKey: .canUpgrade) ?? true
        isIncomplete = try c.decodeIfPresent(Bool.self, forKey: .isIncomplete) ?? false
    }
}
public struct AdministratorAccount: Codable, Equatable, Sendable {
    public let username: String
    public let realName: String
    public let uid: String
    public let volumeOwner: Bool

    public init(username: String, realName: String = "", uid: String = "", volumeOwner: Bool = true) {
        self.username = username
        self.realName = realName
        self.uid = uid
        self.volumeOwner = volumeOwner
    }

    public var displayLabel: String {
        let trimmed = realName.trimmingCharacters(in: .whitespacesAndNewlines)
        if trimmed.isEmpty || trimmed == username { return username }
        return "\(trimmed) (\(username))"
    }
}
public struct Inspection: Codable, Sendable {
    public let model: String
    public let bootMode: String
    public let administrator: String
    public let administrators: [String]
    public var administratorAccounts: [AdministratorAccount] = []
    public let targets: [StorageTarget]
    public var software: [Software]
    public let existing: [ExistingInstallation]
    public var board: BoardPresentation? = nil
    public var boardProfileID: String? = nil
    public var macOSReserveBytes: Int64 = BoardStoragePolicy.defaultMacOSReserveBytes
    public var minimumInstallBytes: Int64 = 30_000_000_000

    public init(
        model: String,
        bootMode: String,
        administrator: String,
        administrators: [String],
        administratorAccounts: [AdministratorAccount] = [],
        targets: [StorageTarget],
        software: [Software],
        existing: [ExistingInstallation],
        board: BoardPresentation? = nil,
        boardProfileID: String? = nil,
        macOSReserveBytes: Int64 = BoardStoragePolicy.defaultMacOSReserveBytes,
        minimumInstallBytes: Int64 = 30_000_000_000
    ) {
        self.model = model
        self.bootMode = bootMode
        self.administrator = administrator
        self.administrators = administrators
        self.administratorAccounts = administratorAccounts
        self.targets = targets
        self.software = software
        self.existing = existing
        self.board = board
        self.boardProfileID = boardProfileID
        self.macOSReserveBytes = macOSReserveBytes
        self.minimumInstallBytes = minimumInstallBytes
    }

    enum CodingKeys: String, CodingKey {
        case model, bootMode, administrator, administrators, administratorAccounts, targets, software, existing, board, boardProfileID, macOSReserveBytes, minimumInstallBytes
    }

    public init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        model = try c.decode(String.self, forKey: .model)
        bootMode = try c.decode(String.self, forKey: .bootMode)
        administrator = try c.decode(String.self, forKey: .administrator)
        administrators = try c.decode([String].self, forKey: .administrators)
        administratorAccounts = try c.decodeIfPresent([AdministratorAccount].self, forKey: .administratorAccounts) ?? []
        targets = try c.decode([StorageTarget].self, forKey: .targets)
        software = try c.decode([Software].self, forKey: .software)
        existing = try c.decode([ExistingInstallation].self, forKey: .existing)
        board = try c.decodeIfPresent(BoardPresentation.self, forKey: .board)
        boardProfileID = try c.decodeIfPresent(String.self, forKey: .boardProfileID)
        macOSReserveBytes = try c.decodeIfPresent(Int64.self, forKey: .macOSReserveBytes) ?? BoardStoragePolicy.defaultMacOSReserveBytes
        minimumInstallBytes = try c.decodeIfPresent(Int64.self, forKey: .minimumInstallBytes) ?? 30_000_000_000
    }
}
public struct InstallSelection: Codable, Equatable, Sendable {
    public var targetID: String
    public var softwareID: String
    public var bytes: Int64
    public var name: String
    public init(targetID: String, softwareID: String, bytes: Int64, name: String = "Gravity Linux") {
        self.targetID = targetID; self.softwareID = softwareID; self.bytes = bytes; self.name = name
    }
}
public struct PlanChange: Codable, Equatable, Sendable {
    public enum Kind: String, Codable, Sendable {
        case storage, existingSpace, unallocatedGap, partitions, modeSummary, bootSelection
    }
    public let kind: Kind
    public let summary: String
    public init(kind: Kind, summary: String) {
        self.kind = kind; self.summary = summary
    }
}
public struct InstallPlan: Codable, Identifiable, Sendable {
    public let id: String
    public let selection: InstallSelection
    public let target: StorageTarget
    public let software: Software
    public let macOSAfterBytes: Int64?
    public let changes: [String]
    public var structuredChanges: [PlanChange] = []
    public var fingerprint: String? = nil
    public var policyFingerprint: String? = nil

    public var modeSummaryText: String? {
        let notes = structuredChanges.filter { $0.kind == .modeSummary }.map(\.summary)
        return notes.isEmpty ? nil : notes.joined(separator: ". ") + "."
    }

    public init(id: String, selection: InstallSelection, target: StorageTarget, software: Software,
                macOSAfterBytes: Int64?, changes: [String], structuredChanges: [PlanChange] = [],
                fingerprint: String? = nil, policyFingerprint: String? = nil) {
        self.id = id; self.selection = selection; self.target = target; self.software = software
        self.macOSAfterBytes = macOSAfterBytes; self.changes = changes
        self.structuredChanges = structuredChanges
        self.fingerprint = fingerprint; self.policyFingerprint = policyFingerprint
    }
    enum CodingKeys: String, CodingKey {
        case id, selection, target, software, macOSAfterBytes, changes, structuredChanges, fingerprint, policyFingerprint
    }
    public init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        id = try c.decode(String.self, forKey: .id)
        selection = try c.decode(InstallSelection.self, forKey: .selection)
        target = try c.decode(StorageTarget.self, forKey: .target)
        software = try c.decode(Software.self, forKey: .software)
        macOSAfterBytes = try c.decodeIfPresent(Int64.self, forKey: .macOSAfterBytes)
        changes = try c.decode([String].self, forKey: .changes)
        structuredChanges = try c.decodeIfPresent([PlanChange].self, forKey: .structuredChanges) ?? []
        fingerprint = try c.decodeIfPresent(String.self, forKey: .fingerprint)
        policyFingerprint = try c.decodeIfPresent(String.self, forKey: .policyFingerprint)
    }

}
public struct Credentials: Sendable {
    public let username: String
    public let password: String
    public init(username: String, password: String) { self.username = username; self.password = password }
}
public struct EngineConfiguration: Sendable {
    public var resourceDirectory: URL
    public var catalogURL: URL
    public var repositoryURL: URL
    public var appBundle: URL?
    public var stage2URL: URL?
    public var developer = false
    public var developerOptions = DeveloperOptions()
    public var boardDeveloper: Bool { developer && developerOptions.allowUnsupportedMacs }
    public var bypassImageChecks: Bool { developer && developerOptions.bypassImageChecks }
    public var experimentalImages: Bool { developer && developerOptions.experimentalImages }
    public var allowsUsernameEditing: Bool { geteuid() == 0 || demo }
    public static func resolveDownloadCache(
        developer: Bool,
        keepDownloads: Bool,
        effectiveUID: uid_t = geteuid(),
        userCachesDirectory: URL? = FileManager.default.urls(for: .cachesDirectory, in: .userDomainMask).first
    ) -> URL? {
        guard developer && keepDownloads else { return nil }
        if effectiveUID == 0 {
            return URL(fileURLWithPath: "/Library/Caches/org.gravitylinux.installer/downloads", isDirectory: true)
        }
        return userCachesDirectory?.appendingPathComponent("org.gravitylinux.installer/downloads", isDirectory: true)
    }
    public var downloadCache: URL? {
        Self.resolveDownloadCache(developer: developer, keepDownloads: developerOptions.keepDownloads)
    }
    var policyFingerprint: String { Data("\(boardDeveloper):\(bypassImageChecks):\(experimentalImages)".utf8).sha256 }
    public var demo = false
    /// Where this process writes its diagnostic log. Nil keeps the default:
    /// root workers log to /var/log, other processes do not log.
    public var diagnosticLogURL: URL?
    public init(resourceDirectory: URL, appBundle: URL? = nil, stage2URL: URL? = nil, demo: Bool = false,
                catalogURL: URL = ReleaseCatalog.productionURL, repositoryURL: URL = ReleaseCatalog.productionRepository) {
        self.resourceDirectory = resourceDirectory; self.appBundle = appBundle; self.stage2URL = stage2URL; self.demo = demo
        self.catalogURL = catalogURL; self.repositoryURL = repositoryURL
    }
}
public struct DeveloperOptions: Equatable, Sendable {
    public var customCDN = ""
    public var releaseChannel = "stable"
    public var experimentalImages: Bool { ["experimental", "nightly"].contains(releaseChannel) }
    public var bypassImageChecks = false
    public var allowUnsupportedMacs = false
    public var keepDownloads = false
    public init() {}
    public func sources(defaultCatalog: URL, defaultRepository: URL) throws -> (catalog: URL, repository: URL) {
        let text = customCDN.trimmingCharacters(in: .whitespacesAndNewlines)
        // Both channels share one catalog. Keep the old saved Nightly value
        // as an alias for Experimental, without requiring another CDN endpoint.
        guard ["stable", "experimental", "nightly"].contains(releaseChannel) else { throw InstallerError("Enter a valid release channel.") }
        guard !text.isEmpty else { return (defaultCatalog, defaultRepository) }
        guard let base = URL(string: text) else { throw InstallerError("Enter a valid CDN URL.") }
        try ReleaseCatalog.validateSource(base)
        return (base.appendingPathComponent("installer/installer_data.json"), base)
    }
}
public enum GuideLinks {
    public static let recovery = URL(string: "https://support.apple.com/en-us/102518")!
    public static let safety = URL(string: "https://gravitylinux.org/docs/installer-safety")!
}
public struct PartitionTemplate: Codable, Sendable {
    let name: String, type: String, size: String
    let format: String?, image: String?, source: String?
    let expand: Bool?, copy_firmware: Bool?, copy_installer_data: Bool?, volume_id: String?
    public init(name: String, type: String, size: String, format: String? = nil, image: String? = nil, source: String? = nil,
                expand: Bool = false, copyFirmware: Bool = false, copyInstallerData: Bool = false, volumeID: String? = nil) {
        self.name = name; self.type = type; self.size = size; self.format = format; self.image = image; self.source = source
        self.expand = expand; copy_firmware = copyFirmware; copy_installer_data = copyInstallerData; volume_id = volumeID
    }
    var bytes: Int64 { get throws { alignUp(try parseSize(size)) } }
}
public struct SoftwareTemplate: Codable, Sendable {
    let name: String, default_os_name: String, boot_object: String
    let package: String?, icon: String?, next_object: String?
    let expert: Bool
    let experimental: Bool
    let extras: [String]?
    let partitions: [PartitionTemplate]
    let mode: InstallationMode
    let supported_boards: [String]?, supported_devices: [String]?, supported_fw: [String]?
    public init(name: String, mode: InstallationMode, bootObject: String = BoardBootAssets.defaultStage1(), package: URL? = nil,
                partitions: [PartitionTemplate] = [], defaultOSName: String = "Gravity Linux", icon: String? = nil,
                nextObject: String? = nil, developer: Bool = false, experimental: Bool = false, extras: [URL] = []) {
        self.name = name; self.mode = mode; boot_object = bootObject; self.package = package?.absoluteString
        self.partitions = partitions; default_os_name = defaultOSName; self.icon = icon; next_object = nextObject
        expert = developer; self.experimental = experimental; self.extras = extras.map(\.absoluteString)
        supported_boards = nil; supported_devices = nil; supported_fw = nil
    }
    enum CodingKeys: String, CodingKey {
        case name, default_os_name, boot_object, package, icon, next_object, expert, experimental, extras, partitions
        case mode = "install_mode"
        case supported_boards, supported_devices, supported_fw
    }
    public init(from decoder: Decoder) throws {
        let values = try decoder.container(keyedBy: CodingKeys.self)
        name = try values.decode(String.self, forKey: .name)
        default_os_name = try values.decodeIfPresent(String.self, forKey: .default_os_name) ?? "Gravity Linux"
        boot_object = try values.decodeIfPresent(String.self, forKey: .boot_object) ?? BoardBootAssets.defaultStage1()
        package = try values.decodeIfPresent(String.self, forKey: .package)
        icon = try values.decodeIfPresent(String.self, forKey: .icon)
        next_object = try values.decodeIfPresent(String.self, forKey: .next_object)
        expert = try values.decodeIfPresent(Bool.self, forKey: .expert) ?? false
        experimental = try values.decodeIfPresent(Bool.self, forKey: .experimental) ?? false
        extras = try values.decodeIfPresent([String].self, forKey: .extras)
        partitions = try values.decodeIfPresent([PartitionTemplate].self, forKey: .partitions) ?? []
        mode = try values.decodeIfPresent(InstallationMode.self, forKey: .mode) ?? .linux
        supported_boards = try values.decodeIfPresent([String].self, forKey: .supported_boards)
        supported_devices = try values.decodeIfPresent([String].self, forKey: .supported_devices)
        supported_fw = try values.decodeIfPresent([String].self, forKey: .supported_fw)
    }
    func supports(_ board: BoardProfile) -> Bool {
        if let ids = supported_boards, !ids.contains(board.id) { return false }
        if let devices = supported_devices, !devices.contains(board.deviceClass) { return false }
        if supported_boards == nil && supported_devices == nil && !board.acceptsUnscopedImages { return false }
        if let versions = supported_fw, !versions.contains(board.restore.version) { return false }
        return board.installationModes.contains(mode)
    }
    public static let bootloaderOnly = SoftwareTemplate(name: "Bootloader only", mode: .bootloader, developer: true)
    static func bootloaderOnly(bootObject: String) -> SoftwareTemplate {
        SoftwareTemplate(name: bootloaderOnly.name, mode: .bootloader, bootObject: bootObject, developer: true)
    }
    var layout: [PartitionTemplate] {
        switch mode {
        case .linux: return partitions
        case .uefi: return partitions.filter { $0.type.uppercased() == "EFI" }
        case .bootloader: return []
        }
    }
    var minimum: Int64 { get throws { try layout.reduce(0) { try $0 + $1.bytes } } }
    var expandable: Bool { mode == .linux && layout.contains { $0.expand == true } }
    func software(id: String, storage: BoardStoragePolicy = BoardStoragePolicy()) throws -> Software {
        let minimum = try self.minimum
        let recommended = max(storage.minimumLinuxBytes, storage.stubBytes + (expandable ? minimum * 2 : minimum))
        return Software(id: id, name: name, minimumBytes: mode == .linux ? recommended : storage.stubBytes + minimum, recommendedBytes: recommended, developer: expert == true, mode: mode)
    }
}
