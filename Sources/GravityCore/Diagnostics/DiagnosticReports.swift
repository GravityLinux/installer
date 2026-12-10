// SPDX-License-Identifier: GPL-2.0-only
import Foundation

/// Builders that turn installer state into log sections. Each one covers a single
/// question a maintainer asks when reading a report: which build, which Mac, what
/// the disk looked like, what the catalog offered, and what plan was reviewed.
extension DiagnosticSection {
    static func session(build: InstallerBuildInfo, configuration: EngineConfiguration, effectiveUID: uid_t = geteuid()) -> DiagnosticSection {
        var s = DiagnosticSection("session")
        s.add("installer", build.description)
        s.add("macOS", ProcessInfo.processInfo.operatingSystemVersionString)
        s.add("model identifier", DiagnosticFormat.modelIdentifier)
        s.add("effective uid", "\(effectiveUID)")
        s.add("developer mode", configuration.developer)
        s.add("unsupported Macs allowed", configuration.boardDeveloper)
        s.add("image checks bypassed", configuration.bypassImageChecks)
        s.add("image channel", configuration.developerOptions.releaseChannel)
        s.add("keep downloads", configuration.developerOptions.keepDownloads)
        s.add("catalog", configuration.catalogURL.absoluteString)
        s.add("repository", configuration.repositoryURL.absoluteString)
        s.add("stage2", configuration.stage2URL?.path)
        s.add("policy fingerprint", DiagnosticFormat.short(configuration.policyFingerprint))
        return s
    }

    static func hardware(_ system: MacSystem, board: BoardProfile) -> DiagnosticSection {
        var s = DiagnosticSection("hardware")
        s.add("product", system.model)
        s.add("model identifier", DiagnosticFormat.modelIdentifier)
        s.add("device class", system.device)
        s.add("chip id", DiagnosticFormat.hex(system.chip))
        s.add("board id", DiagnosticFormat.hex(system.board))
        s.add("board profile", "\(board.id) (\(board.presentation.marketingName), \(board.presentation.status))")
        s.add("profile minimum macOS", board.minimumMacOS)
        s.add("profile minimum firmware", board.minimumSystemFirmware)
        s.add("installation modes", board.installationModes.map(\.rawValue).sorted().joined(separator: ", "))
        s.add("accepts unscoped images", board.acceptsUnscopedImages)
        s.add("running macOS", system.macOS)
        s.add("boot mode", system.bootMode)
        s.add("boot uuid", system.bootUUID)
        s.add("boot volume group", system.bootVGID)
        s.add("default startup group", system.defaultBoot)
        return s
    }

    /// Everything the disk fingerprint is computed from, so two fingerprints that
    /// differ can be traced back to the partition that changed.
    static func disk(name: String, partitions: [DiskPartition], systems: [InstalledOS], current: InstalledOS, fingerprint: String) -> DiagnosticSection {
        var s = DiagnosticSection("disk")
        s.add("internal disk", name)
        s.add("fingerprint", DiagnosticFormat.short(fingerprint))
        s.add("current macOS", "\(current.label) \(current.version) group=\(current.vgid) on \(current.partition.name)")
        let validOwners = current.administratorAccounts.filter(\.volumeOwner).count
        let apfsListUsers = current.volumeOwnerUUIDs.map { "available (\($0.count) volume owner(s))" } ?? "unavailable"
        s.add("administrators", "\(current.administrators.filter { $0 != "_mbsetupuser" }.count) (preboot records=\(current.administratorAccounts.count), volume owners=\(validOwners), apfs listUsers=\(apfsListUsers))")
        s.row("partitions:")
        for part in partitions {
            let kind = part.free ? "free space" : part.type
            s.row("  \(part.name) offset=\(part.offset) size=\(DiagnosticFormat.bytes(part.size)) \(kind) uuid=\(part.uuid.isEmpty ? "-" : part.uuid)")
        }
        s.row("installed systems:")
        for os in systems {
            let flags = [os.stub ? "stub" : "macOS", os.paired ? "paired" : nil, os.registered ? "registered" : nil].compactMap { $0 }
            s.row("  \(os.label.isEmpty ? "(unnamed)" : os.label) \(os.version.isEmpty ? "-" : os.version) group=\(os.vgid) on \(os.partition.name) [\(flags.joined(separator: ", "))]")
        }
        return s
    }

    static func targets(_ targets: [StorageTarget]) -> DiagnosticSection {
        var s = DiagnosticSection("storage targets")
        for target in targets {
            s.row("\(target.id) \(target.kind) \"\(target.name)\" total=\(DiagnosticFormat.bytes(target.totalBytes)) free=\(DiagnosticFormat.bytes(target.freeBytes)) max=\(DiagnosticFormat.bytes(target.maximumBytes)) unallocated=\(DiagnosticFormat.bytes(target.unallocatedBytes))"
                + (target.unavailableReason.map { " unavailable: \($0)" } ?? ""))
        }
        if targets.isEmpty { s.row("(none)") }
        return s
    }

    static func catalog(source: URL, softwareIDs: [String: SoftwareTemplate], storage: BoardStoragePolicy) -> DiagnosticSection {
        var s = DiagnosticSection("catalog")
        s.add("source", source.absoluteString)
        s.add("images for this Mac", "\(softwareIDs.count)")
        for (id, template) in softwareIDs.sorted(by: { $0.key < $1.key }) {
            let size = (try? template.software(id: id, storage: storage)).map { DiagnosticFormat.bytes($0.minimumBytes) } ?? "invalid"
            s.row("\(id) \"\(template.name)\" mode=\(template.mode.rawValue) minimum=\(size)")
        }
        return s
    }

    static func plan(_ plan: InstallPlan, title: String) -> DiagnosticSection {
        var s = DiagnosticSection(title)
        s.add("plan id", plan.id)
        s.add("software", "\(plan.selection.softwareID) \"\(plan.software.name)\" mode=\(plan.software.mode.rawValue)")
        s.add("software minimum", bytes: plan.software.minimumBytes)
        s.add("volume name", plan.selection.name)
        s.add("allocation", bytes: plan.selection.bytes)
        s.add("target", "\(plan.target.id) \(plan.target.kind) \"\(plan.target.name)\"")
        s.add("target total", bytes: plan.target.totalBytes)
        s.add("target unallocated", bytes: plan.target.unallocatedBytes)
        s.add("macOS after", plan.macOSAfterBytes.map(DiagnosticFormat.bytes) ?? "unchanged")
        s.add("disk fingerprint", DiagnosticFormat.short(plan.fingerprint))
        s.add("policy fingerprint", DiagnosticFormat.short(plan.policyFingerprint))
        s.row("changes:")
        plan.changes.forEach { s.row("  - " + $0) }
        return s
    }

    static func reviewMismatch(_ differences: [ReviewDifference]) -> DiagnosticSection {
        var s = DiagnosticSection("review mismatch")
        for difference in differences {
            s.row("\(difference.field): reviewed=\(difference.reviewed) now=\(difference.current)")
        }
        return s
    }
}
