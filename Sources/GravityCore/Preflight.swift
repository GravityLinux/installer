// SPDX-License-Identifier: GPL-2.0-only
import Foundation

enum InstallPreflight {
    static let minimumRetainedWorkingSpaceBytes: Int64 = 1 * 1024 * 1024 * 1024
    static let backgroundWriteMarginBytes: Int64 = 1 * 1024 * 1024 * 1024
    static let estimatedDownloadCacheBufferBytes: Int64 = 3 * 1024 * 1024 * 1024

    private static func apfsSnapshotMetadata(commands: CommandRunning) -> [String: [String: Any]] {
        var result: [String: [String: Any]] = [:]
        for target in ["/System/Volumes/Data", "/"] {
            guard let data = try? commands.run("/usr/sbin/diskutil", ["apfs", "listSnapshots", target, "-plist"], input: nil),
                  let info = try? plist(data) else { continue }
            for entry in array(info["Snapshots"]) {
                let name = string(entry["SnapshotName"])
                if !name.isEmpty { result[name] = entry }
            }
        }
        return result
    }

    private static func isEmptyTimeMachineSnapshot(line: String, name: String, metadata: [String: [String: Any]]) -> Bool {
        if line.lowercased().contains("(dataless)") { return true }
        guard let info = metadata[name] else { return false }
        if info["Dataless"] as? Bool == true { return true }
        // `diskutil apfs listSnapshots -plist` sets `LimitingContainerShrink` to true
        // only on snapshots that actually restrict shrinking (and omits the key otherwise).
        return info["LimitingContainerShrink"] as? Bool != true
    }

    static func timeMachineSnapshotMessage(count: Int) -> String {
        let noun = count == 1 ? "snapshot is" : "snapshots are"
        return "Time Machine local \(noun) (\(count)) limiting how far macOS can shrink. Delete local snapshots in Terminal (sudo tmutil deletelocalsnapshots / — or if that exits with status 70, run sudo tmutil thinlocalsnapshots / 999999999999 4 or sudo diskutil apfs deleteSnapshot /System/Volumes/Data -uuid <UUID>), then try again."
    }

    static func timeMachineLocalSnapshots(commands: CommandRunning) throws -> [String] {
        let output = try commands.run("/usr/bin/tmutil", ["listlocalsnapshots", "/"], input: nil)
        let rawLines = String(decoding: output, as: UTF8.self)
            .components(separatedBy: .newlines)
            .map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }
            .filter { $0.hasPrefix("com.apple.TimeMachine.") }
        let nonDataless = rawLines.filter { !$0.lowercased().contains("(dataless)") }
        guard !nonDataless.isEmpty else { return [] }
        let metadata = apfsSnapshotMetadata(commands: commands)
        return nonDataless.compactMap { line in
            let name = line.split(whereSeparator: \.isWhitespace).first.map(String.init) ?? line
            return isEmptyTimeMachineSnapshot(line: line, name: name, metadata: metadata) ? nil : name
        }
    }

    static func validateTimeMachineSnapshots(commands: CommandRunning) throws {
        let snapshots = try timeMachineLocalSnapshots(commands: commands)
        try require(snapshots.isEmpty, timeMachineSnapshotMessage(count: snapshots.count))
    }

    static func validateFileVaultConversion(container: [String: Any], commands: CommandRunning) throws {
        for volume in array(container["Volumes"]) {
            if volume["CryptoMigrationOn"] as? Bool == true ||
                volume["EncryptionProgress"] != nil ||
                volume["DecryptionProgress"] != nil {
                throw InstallerError("FileVault encryption or decryption is currently in progress on Macintosh HD. Wait for conversion to finish before resizing macOS.")
            }
        }
        if let statusData = try? commands.run("/usr/bin/fdesetup", ["status"], input: nil) {
            let status = String(decoding: statusData, as: UTF8.self).lowercased()
            if status.contains("in progress") || status.contains("converting") || status.contains("paused") {
                throw InstallerError("FileVault encryption or decryption is currently in progress. Wait for it to finish before resizing macOS.")
            }
        }
    }

    /// Remove stale inactive boot-object hash directories under Preboot/<vgid>/boot/
    /// while leaving the active boot directory and all other metadata untouched.
    /// Frees headroom when upgrading legacy 2.5 GB stubs in place.
    static func pruneInactiveBootObjects(prebootVolume: URL, vgid: String) {
        guard !vgid.isEmpty, !vgid.contains("/"), vgid != ".", vgid != ".." else { return }
        let bootDir = prebootVolume.appending("\(vgid)/boot")
        guard let activeData = try? Data(contentsOf: bootDir.appending("active")) else { return }
        let activeHash = String(decoding: activeData, as: UTF8.self)
            .trimmingCharacters(in: .whitespacesAndNewlines)
            .lowercased()
        guard activeHash.count >= 32, activeHash.allSatisfy({ $0.isHexDigit }) else { return }
        guard let entries = try? fm.contentsOfDirectory(at: bootDir, includingPropertiesForKeys: [.isDirectoryKey], options: []) else { return }
        for entry in entries {
            let name = entry.lastPathComponent
            guard name.count >= 32,
                  name.allSatisfy({ $0.isHexDigit }),
                  name.lowercased() != activeHash else { continue }
            var isDir: ObjCBool = false
            guard fm.fileExists(atPath: entry.path, isDirectory: &isDir), isDir.boolValue else { continue }
            try? fm.removeItem(at: entry)
        }
    }

    static func validateISCPrebootFreeSpace(requiredBytes: Int64 = 64 * 1024 * 1024, path: String = "/System/Volumes/iSCPreboot") throws {
        guard fm.fileExists(atPath: path) else { return }
        if let attrs = try? fm.attributesOfFileSystem(forPath: path) {
            let free = int(attrs[.systemFreeSize])
            try require(free >= requiredBytes,
                "iSCPreboot has only \(sizeText(free)) free, but at least \(sizeText(requiredBytes)) is needed to register the startup boot object.")
        }
    }

    static func validateEFIPayloadSize(efiPartitionBytes: Int64, payloadBytes: Int64) throws {
        // Reserve 16 MiB for FAT32 structures and filesystem metadata overhead.
        let headroom: Int64 = 16 * 1024 * 1024
        try require(payloadBytes + headroom <= efiPartitionBytes,
            "EFI partition (\(sizeText(efiPartitionBytes))) is too small for the staged boot files and firmware (\(sizeText(payloadBytes))).")
    }
    static func validateTemporaryFreeSpace(requiredBytes: Int64, temporaryDirectory: URL = fm.temporaryDirectory) throws {
        let free = try fm.attributesOfFileSystem(forPath: temporaryDirectory.path)
        try require(int(free[.systemFreeSize]) >= requiredBytes,
            "Need at least \(sizeText(requiredBytes)) of temporary free space to validate recovery and stage installation files.")
    }

    static func validateMacOSWorkingHeadroom(
        macOSFreeBytes: Int64,
        shrinkBytes: Int64,
        macOSReserveBytes: Int64,
        workingBufferBytes: Int64,
        cacheReserveBytes: Int64
    ) throws {
        guard shrinkBytes > 0 else { return }
        let requiredFreeBeforeShrink = shrinkBytes + macOSReserveBytes + workingBufferBytes + cacheReserveBytes
        try require(
            macOSFreeBytes >= requiredFreeBeforeShrink,
            "Macintosh HD needs \(sizeText(requiredFreeBeforeShrink)) free before shrinking (\(sizeText(shrinkBytes)) for the installation, \(sizeText(macOSReserveBytes)) macOS reserve, and \(sizeText(workingBufferBytes + cacheReserveBytes)) temporary working space), but only \(sizeText(macOSFreeBytes)) is available."
        )
    }

    static func pendingRemotePackageCacheBytes(template: SoftwareTemplate, archive: ZIPArchive?, packageURL: URL?, hasCache: Bool) throws -> Int64 {
        guard hasCache, let archive, let packageURL, !packageURL.isFileURL else { return 0 }
        var seen = Set<String>()
        var total: Int64 = 0
        func addEntry(_ name: String) throws {
            let entry = try archive.entry(name)
            if seen.insert(entry.name).inserted { total += entry.compressedSize }
        }
        if let icon = template.icon { try addEntry(icon) }
        for partition in template.layout {
            if let image = partition.image { try addEntry(image) }
            if let source = partition.source {
                let prefix = source.hasSuffix("/") ? source : source + "/"
                for entry in archive.entries where entry.name.hasPrefix(prefix) {
                    if seen.insert(entry.name).inserted { total += entry.compressedSize }
                }
            }
        }
        return total
    }

    static func validateTemplatePreflight(
        template: SoftwareTemplate,
        selectionBytes: Int64,
        stubBytes: Int64,
        archive: ZIPArchive?,
        extrasCheck: (URL) throws -> Void = { _ = try HTTPRangeSource($0) }
    ) throws {
        let expansion = template.expandable ? selectionBytes - stubBytes - (try template.minimum) : 0
        if let icon = template.icon {
            guard let archive else { throw InstallerError("Release image has no package") }
            _ = try archive.entry(icon)
        }
        for partition in template.layout {
            let plannedSize = try partition.bytes + (partition.expand == true ? expansion : 0)
            try require(plannedSize > 0, "Invalid planned partition size for \(partition.name)")
            if let volumeID = partition.volume_id {
                let hex = volumeID.hasPrefix("0x") || volumeID.hasPrefix("0X") ? String(volumeID.dropFirst(2)) : volumeID
                try require(!hex.isEmpty && hex.count <= 8 && UInt32(hex, radix: 16) != nil,
                    "Invalid FAT volume identifier for \(partition.name): \(volumeID)")
            }
            if let image = partition.image {
                guard let archive else { throw InstallerError("Release image has no package") }
                let entry = try archive.entry(image)
                try require(entry.size <= plannedSize && entry.size % 4096 == 0,
                    "Linux image exceeds its partition or is not aligned to 4 KiB")
            }
            if let source = partition.source {
                guard let archive else { throw InstallerError("Release image has no package") }
                try archive.validateTree(source)
            }
        }
        let hasEFI = template.layout.contains { $0.type.uppercased() == "EFI" }
        if let next = template.next_object, template.mode != .bootloader {
            try require(hasEFI, "Chainloading requires an EFI partition")
            try require(!next.isEmpty && next.canBeConverted(to: .ascii) && !next.contains("\n") && !next.contains("\0"),
                "Invalid Graviton variables")
        }
        if let extras = template.extras, !extras.isEmpty, template.mode != .bootloader {
            try require(hasEFI, "Additional files require an EFI partition")
            for value in extras {
                guard let url = URL(string: value), url.scheme == "https", !url.lastPathComponent.isEmpty else {
                    throw InstallerError("Extras require HTTPS")
                }
                try extrasCheck(url)
            }
        }
    }
}
