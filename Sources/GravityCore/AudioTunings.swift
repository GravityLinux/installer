// SPDX-License-Identifier: GPL-2.0-only
import Foundation

/// Universal host speaker tuning collector for `beatdropd`.
///
/// Reads `acoustic-id` from the live IODeviceTree and copies only that Mac's
/// `/System/Library/Audio/Tunings/AID<n>/` data files into `audio/AID<n>/`
/// inside `all_firmware.tar.gz`. Linux (`gravity-fwextract` / `gravity-beatdrop-extract`)
/// compiles those tuning files into `/var/lib/beatdropd/AID<n>.json`.
enum AudioTunings {
    static let tuningsSubpath = "System/Library/Audio/Tunings"
    static let requiredRelativeFiles = [
        "DSP/Graphs/builtin_speaker_out.dspg",
        "DSP/Strips/builtin_speaker_out_general.austrip",
    ]

    /// Extract the Mac's `acoustic-id` from an `ioreg -alp IODeviceTree` plist.
    /// Returns `nil` only when the tree carries no `acoustic-id` property (e.g. synthetic fixtures).
    static func acousticID(in tree: Any) throws -> UInt32? {
        var preferred: [UInt32] = []
        var fallback: [UInt32] = []
        let preferredNames: Set<String> = ["audio", "mca-switch", "aop-audio"]

        func decode(_ value: Any) throws -> UInt32 {
            if let data = value as? Data {
                try require(data.count == 4, "Invalid acoustic-id data length (\(data.count) bytes)")
                let raw = try data.uint(0, 4, big: false)
                try require(raw > 0 && raw <= UInt64(UInt32.max), "Invalid acoustic-id value")
                return UInt32(raw)
            }
            if let num = value as? NSNumber {
                let raw = num.int64Value
                try require(raw > 0 && raw <= Int64(UInt32.max), "Invalid acoustic-id value")
                return UInt32(raw)
            }
            throw InstallerError("Unsupported acoustic-id property type")
        }

        func visit(_ object: Any) throws {
            if let node = object as? [String: Any] {
                if let value = node["acoustic-id"] {
                    let id = try decode(value)
                    if preferredNames.contains(string(node["IORegistryEntryName"])) {
                        preferred.append(id)
                    } else {
                        fallback.append(id)
                    }
                }
                for value in node.values { try visit(value) }
            } else if let nodes = object as? [Any] {
                for node in nodes { try visit(node) }
            }
        }

        try visit(tree)
        let uniquePreferred = Set(preferred)
        if !uniquePreferred.isEmpty {
            try require(uniquePreferred.count == 1, "Ambiguous acoustic-id values in device tree")
            return uniquePreferred.first
        }
        let uniqueFallback = Set(fallback)
        if !uniqueFallback.isEmpty {
            try require(uniqueFallback.count == 1, "Ambiguous acoustic-id values in device tree")
            return uniqueFallback.first
        }
        return nil
    }

    static func readFiles(acousticID: UInt32, host: URL = URL(fileURLWithPath: "/")) throws -> [(relative: String, data: Data)] {
        let aid = "AID\(acousticID)"
        let source = host.appending(tuningsSubpath).appending(aid)
        let base = source.resolvingSymlinksInPath().standardizedFileURL
        var isDirectory: ObjCBool = false
        try require(fm.fileExists(atPath: base.path, isDirectory: &isDirectory) && isDirectory.boolValue,
                    "\(aid) audio tuning directory is missing from macOS")
        let baseComponents = base.pathComponents
        guard let entries = fm.enumerator(at: base, includingPropertiesForKeys: [.isDirectoryKey]) else {
            throw InstallerError("Cannot enumerate \(aid) audio tunings")
        }
        var files: [(relative: String, data: Data)] = []
        var relativeSet = Set<String>()
        for case let path as URL in entries {
            if try path.resourceValues(forKeys: [.isDirectoryKey]).isDirectory == true { continue }
            let resolved = path.resolvingSymlinksInPath().standardizedFileURL
            let components = resolved.pathComponents
            try require(components.count > baseComponents.count && Array(components.prefix(baseComponents.count)) == baseComponents,
                        "Invalid path outside \(aid) audio tuning directory")
            let relative = components.dropFirst(baseComponents.count).joined(separator: "/")
            let data = try Data(contentsOf: resolved)
            files.append((relative, data))
            relativeSet.insert(relative)
        }
        for required in requiredRelativeFiles {
            try require(relativeSet.contains(required), "Missing required \(aid) speaker tuning file: \(required)")
        }
        let propstripRelative = "DSP/Strips/builtin_speaker_out_general.propstrip"
        if let dspgEntry = files.first(where: { $0.relative == "DSP/Graphs/builtin_speaker_out.dspg" }),
           let dspgText = String(data: dspgEntry.data, encoding: .utf8),
           dspgText.contains("spp3") || dspgText.contains("lsm2") {
            try require(relativeSet.contains(propstripRelative), "Missing required \(aid) speaker propstrip: \(propstripRelative)")
        }
        if let propEntry = files.first(where: { $0.relative == propstripRelative }) {
            guard let plist = try PropertyListSerialization.propertyList(from: propEntry.data, format: nil) as? [String: Any] else {
                throw InstallerError("Invalid \(aid) speaker propstrip plist")
            }
            for box in plist["Boxes"] as? [[String: Any]] ?? [] {
                for prop in box["Properties"] as? [[String: Any]] ?? [] {
                    if let rawPath = prop["Path"] as? String, !rawPath.isEmpty {
                        let baseName = URL(fileURLWithPath: rawPath).lastPathComponent
                        try require(
                            relativeSet.contains("DSP/Strips/\(baseName)") || relativeSet.contains("DSP/Graphs/\(baseName)"),
                            "Missing required \(aid) propstrip-referenced file: \(baseName)"
                        )
                    }
                }
            }
        }
        return files.sorted { $0.relative < $1.relative }
    }

    static func validate(deviceTree: Any?, host: URL = URL(fileURLWithPath: "/")) throws {
        guard let tree = deviceTree, let id = try acousticID(in: tree) else { return }
        _ = try readFiles(acousticID: id, host: host)
    }

    static func collect(deviceTree: Any, raw: URL, host: URL = URL(fileURLWithPath: "/")) throws -> FirmwareArchiveSource? {
        guard let id = try acousticID(in: deviceTree) else { return nil }
        let aid = "AID\(id)"
        let files = try readFiles(acousticID: id, host: host)
        let audioRoot = raw.appending("audio")
        let target = audioRoot.appending(aid)
        for (relative, data) in files {
            try write(data, to: target.appending(relative))
        }
        return FirmwareArchiveSource(source: audioRoot, name: "audio")
    }
}
