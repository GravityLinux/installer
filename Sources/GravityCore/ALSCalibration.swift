// SPDX-License-Identifier: GPL-2.0-only
import Foundation

/// Ambient Light Sensor (ALS) calibration collector for `iio_aop_als`.
///
/// Linux `drivers/iio/common/aop_sensors/aop_als.rs` requests
/// `apple/aop-als-cal.bin`, which contains either the machine-unique
/// `CalibrationData` payload exposed by macOS's `als` IORegistry node or, on
/// platforms such as J700 (A18 Pro) where AOP ALS calibration lives in Syscfg,
/// the `LSCI` blob exposed under IODeviceTree's `exbright` node. Desktops
/// without an ALS yield neither property and skip ALS collection cleanly.
enum ALSCalibration {
    static let firmwareName = "apple/aop-als-cal.bin"
    static let archiveName = "als"
    static let metadataName = "aop-als-cal.json"
    static let maxCalibrationSize = 65_536
    static let maxFactoryRecordSize = 1_048_576

    private struct Metadata: Codable {
        let version: Int
        let name: String
        let bytes: Int
        let sha256: String
    }

    /// Query the live host's `als` IORegistry subtree (`ioreg -r -a -n als -l`).
    /// Returns `nil` when no `als` node exists (e.g. desktops) or `ioreg` fails.
    static func queryHostTree(commands: CommandRunning) -> Any? {
        guard let output = try? commands.run("/usr/sbin/ioreg", ["-r", "-a", "-n", "als", "-l"], input: nil),
              !output.isEmpty else {
            return nil
        }
        return try? PropertyListSerialization.propertyList(from: output, options: [], format: nil)
    }

    /// Extract `CalibrationData` from an `ioreg -r -a -n als -l` plist tree.
    static func calibrationData(in tree: Any) throws -> Data? {
        var matches: [Data] = []
        func visit(_ object: Any) throws {
            if let node = object as? [String: Any] {
                if let value = node["CalibrationData"] {
                    guard let data = value as? Data else {
                        throw InstallerError("Unsupported ALS CalibrationData property type")
                    }
                    try require((1...maxCalibrationSize).contains(data.count),
                                "Invalid ALS calibration data size (\(data.count) bytes)")
                    matches.append(data)
                }
                if let children = node["IORegistryEntryChildren"] {
                    try visit(children)
                }
            } else if let nodes = object as? [Any] {
                for node in nodes { try visit(node) }
            }
        }
        try visit(tree)
        guard let first = matches.first else { return nil }
        try require(matches.allSatisfy { $0 == first }, "Conflicting ALS CalibrationData entries in IORegistry")
        return first
    }

    /// Extract `LSCI` from the `exbright` node in an `ioreg -alp IODeviceTree` plist.
    static func exbrightLSCI(in deviceTree: Any) throws -> Data? {
        var matches: [Data] = []
        func visit(_ object: Any) throws {
            if let node = object as? [String: Any] {
                if string(node["IORegistryEntryName"]) == "exbright", let value = node["LSCI"] {
                    guard let data = value as? Data else {
                        throw InstallerError("Unsupported ALS LSCI property type")
                    }
                    try require((1...maxCalibrationSize).contains(data.count),
                                "Invalid ALS LSCI data size (\(data.count) bytes)")
                    matches.append(data)
                }
                if let children = node["IORegistryEntryChildren"] {
                    try visit(children)
                }
            } else if let nodes = object as? [Any] {
                for node in nodes { try visit(node) }
            }
        }
        try visit(deviceTree)
        guard let first = matches.first else { return nil }
        try require(matches.allSatisfy { $0 == first }, "Conflicting ALS LSCI entries in device tree")
        return first
    }

    /// Resolve ALS calibration payload from `als` `CalibrationData`, falling back
    /// to IODeviceTree's `/exbright/LSCI` when `CalibrationData` is absent.
    static func calibrationData(alsTree: Any?, deviceTree: Any?) throws -> Data? {
        if let alsTree, let data = try calibrationData(in: alsTree) {
            return data
        }
        if let deviceTree, let data = try exbrightLSCI(in: deviceTree) {
            return data
        }
        return nil
    }

    /// Collect `apple/aop-als-cal.bin` (plus raw `HmCA*` factory records if accessible)
    /// into `package` and return an `"als"` archive source for `all_firmware.tar.gz`.
    static func collect(alsTree: Any?, deviceTree: Any? = nil, raw: URL, into package: FirmwarePackage,
                        factory: URL = URL(fileURLWithPath: RadioCalibration.factoryPath)) throws -> FirmwareArchiveSource? {
        guard let data = try calibrationData(alsTree: alsTree, deviceTree: deviceTree) else { return nil }
        let saved = raw.appending(archiveName)
        let metadata = Metadata(version: 1, name: firmwareName, bytes: data.count, sha256: data.sha256)
        try write(data, to: saved.appending(firmwareName))
        try write(JSONEncoder().encode(metadata), to: saved.appending(metadataName))
        if let entries = try? fm.contentsOfDirectory(at: factory, includingPropertiesForKeys: nil) {
            for entry in entries.filter({ $0.lastPathComponent.hasPrefix("HmCA") }).sorted(by: { $0.path < $1.path }) {
                if let attrs = try? fm.attributesOfItem(atPath: entry.path),
                   int(attrs[.size]) <= maxFactoryRecordSize,
                   let rawRecord = try? Data(contentsOf: entry), !rawRecord.isEmpty {
                    try write(rawRecord, to: saved.appending("factory/" + entry.lastPathComponent))
                }
            }
        }
        try package.add(FirmwareFile(name: firmwareName, data: data))
        return FirmwareArchiveSource(source: saved, name: archiveName)
    }

    /// Restore `apple/aop-als-cal.bin` from an unpacked `all_firmware.tar.gz` directory.
    /// Legacy archives without `als/` are skipped cleanly.
    static func rebuild(from raw: URL, into package: FirmwarePackage) throws {
        let saved = raw.appending(archiveName)
        let payloadURL = saved.appending(firmwareName)
        let metadataURL = saved.appending(metadataName)
        if fm.fileExists(atPath: payloadURL.path) {
            try require(int(try fm.attributesOfItem(atPath: payloadURL.path)[.size]) <= maxCalibrationSize,
                        "Saved ALS calibration exceeds size limit")
            let data = try Data(contentsOf: payloadURL)
            try require((1...maxCalibrationSize).contains(data.count), "Invalid saved ALS calibration size")
            if fm.fileExists(atPath: metadataURL.path) {
                let metadata = try JSONDecoder().decode(Metadata.self, from: Data(contentsOf: metadataURL))
                try require(metadata.version == 1 && metadata.name == firmwareName &&
                            metadata.bytes == data.count && metadata.sha256 == data.sha256,
                            "Saved ALS calibration checksum mismatch")
            }
            try package.add(FirmwareFile(name: firmwareName, data: data))
            return
        }
        // Compatibility with legacy archive layout (`apple/aop-als-cal.bin`).
        let legacyURL = raw.appending(firmwareName)
        if fm.fileExists(atPath: legacyURL.path) {
            let data = try Data(contentsOf: legacyURL)
            try require((1...maxCalibrationSize).contains(data.count), "Invalid legacy ALS calibration size")
            try package.add(FirmwareFile(name: firmwareName, data: data))
        }
    }
}
