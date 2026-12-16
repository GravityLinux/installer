// SPDX-License-Identifier: GPL-2.0-only
import Foundation

/// Describes opaque table data, never executable instructions. New firmware
/// releases must be qualified explicitly before accepting different contents.
struct ISPSetfile: Sendable {
    let board: String
    let name: String
    let magic: UInt64
    let size: Int
    let sections: Int
    let sha256: String
    let requiresModuleCalibration: Bool
    let firmwareNameOverride: String?

    init(board: String, name: String, magic: UInt64, size: Int, sections: Int,
         sha256: String, requiresModuleCalibration: Bool, firmwareNameOverride: String? = nil) {
        self.board = board
        self.name = name
        self.magic = magic
        self.size = size
        self.sections = sections
        self.sha256 = sha256
        self.requiresModuleCalibration = requiresModuleCalibration
        self.firmwareNameOverride = firmwareNameOverride
    }

    var firmwareName: String { firmwareNameOverride ?? "apple/isp_\(name).dat" }

    /// Share a qualified sensor format while retaining board-specific archive
    /// provenance. The board profile explicitly opts into the shared template.
    func forBoard(_ board: String, firmwareName: String? = nil) -> ISPSetfile {
        ISPSetfile(board: board, name: name, magic: magic, size: size, sections: sections,
                   sha256: sha256, requiresModuleCalibration: requiresModuleCalibration,
                   firmwareNameOverride: firmwareName ?? firmwareNameOverride)
    }

    private func validateStructure(_ data: Data) throws {
        try require(!firmwareName.isEmpty && !firmwareName.hasPrefix("/") &&
                    !firmwareName.split(separator: "/").contains(".."),
                    "Invalid ISP firmware output path")
        try require(size >= 20 && size <= 1_048_576 && sections > 0 && sections <= 1024,
                    "Invalid ISP setfile specification")
        try require(data.count == size && data.uint(0, 4, big: true) == magic,
                    "Invalid ISP setfile \(name) size or magic")
        try require(data.uint(8, 8) == 0 && data.uint(16, 4) == UInt64(sections),
                    "Invalid ISP setfile \(name) directory")
        var position = 20
        for _ in 0..<sections {
            let length = Int(try data.uint(position, 4))
            try require(length >= 6 && length <= data.count - position - 4,
                        "Truncated ISP setfile \(name) section")
            position += 4 + length
        }
        try require(position == data.count, "Unexpected bytes after ISP setfile \(name) sections")
    }

    func validate(_ data: Data) throws {
        try validateStructure(data)
        try require(data.sha256 == sha256, "Unqualified ISP setfile \(name) contents")
    }

    func extract(_ daemon: Data) throws -> FirmwareFile {
        // Search data markers instead of architecture-specific offsets or a
        // Mach-O parser. Universal binaries can contain identical table copies.
        try require(size >= 20 && size <= 1_048_576 && sections > 0 && sections <= 1024,
                    "Invalid ISP setfile specification")
        let bytes = Data(daemon)
        let marker = Data((0..<4).map { UInt8(truncatingIfNeeded: magic >> ((3 - $0) * 8)) })
        var start = 0
        var matches: [Data] = []
        while start < bytes.count, let found = bytes.range(of: marker, in: start..<bytes.count) {
            let offset = found.lowerBound
            start = offset + marker.count
            guard size <= bytes.count - offset else { continue }
            let candidate = try bytes.part(offset, size)
            // A marker inside unrelated data is not a table. Validate the
            // directory first; all structurally valid copies must agree.
            do {
                try validateStructure(candidate)
                matches.append(candidate)
            } catch { continue }
        }
        guard let first = matches.first else { throw InstallerError("ISP setfile \(name) not found in the camera daemon") }
        try require(matches.allSatisfy { $0 == first }, "Conflicting copies of ISP setfile \(name)")
        try validate(first)
        return FirmwareFile(name: firmwareName, data: first)
    }
}

/// Board firmware collectors can call this component from validateRecovery,
/// collect and rebuild. Original table bytes are extracted at installation;
/// no Apple blobs or per-machine captured uploads are bundled with this code.
struct ISPData {
    let setfile: ISPSetfile
    let archiveName: String
    // Separate from a board's own metadata.json, preserving existing archives.
    static let metadataName = "isp-metadata.json"

    init(setfile: ISPSetfile, archiveName: String? = nil) {
        self.setfile = setfile
        self.archiveName = archiveName ?? "isp/\(setfile.board)"
    }

    static let cameraDaemonPaths = [
        "usr/libexec/appleh16camerad",
        "usr/sbin/appleh16camerad",
        "usr/libexec/appleh17camerad",
        "usr/sbin/appleh17camerad"
    ]

    private struct Metadata: Codable {
        let version: Int
        let board: String
        let name: String
        let bytes: Int
        let sha256: String
        let source: String
        let sourceSHA256: String
        let stage: String
        let requiresModuleCalibration: Bool
    }

    private func source(in host: URL) throws -> (path: String, data: Data, file: FirmwareFile) {
        for path in Self.cameraDaemonPaths {
            let url = host.appending(path)
            if fm.fileExists(atPath: url.path) {
                let data = try Data(contentsOf: url)
                return (path, data, try setfile.extract(data))
            }
        }
        throw InstallerError("ISP camera daemon is missing from the macOS source volume")
    }

    func validateSource(in host: URL) throws {
        _ = try source(in: host)
    }

    func collect(from host: URL, raw: URL, into package: FirmwarePackage) throws -> [FirmwareArchiveSource] {
        let input = try source(in: host)
        let saved = raw.appending(archiveName)
        let metadata = Metadata(version: 1, board: setfile.board, name: input.file.name,
            bytes: input.file.data.count, sha256: input.file.data.sha256,
            source: input.path, sourceSHA256: input.data.sha256,
            stage: "extracted-template", requiresModuleCalibration: setfile.requiresModuleCalibration)
        try write(input.file.data, to: saved.appending(input.file.name))
        try write(JSONEncoder().encode(metadata), to: saved.appending(Self.metadataName))
        try package.add(input.file)
        return [FirmwareArchiveSource(source: saved, name: archiveName)]
    }

    func rebuild(from raw: URL, into package: FirmwarePackage,
                 allowLegacyMetadata: Bool = false) throws {
        let saved = raw.appending(archiveName)
        let data = try Data(contentsOf: saved.appending(setfile.firmwareName))
        // A stored checksum alone cannot qualify a table. Enforce the board's
        // compiled-in pin even when reading an archive made by an older app.
        try setfile.validate(data)
        let metadataURL = saved.appending(Self.metadataName)
        if fm.fileExists(atPath: metadataURL.path) {
            let metadata = try JSONDecoder().decode(Metadata.self,
                from: Data(contentsOf: metadataURL))
            try require(metadata.version == 1 && metadata.board == setfile.board &&
                        metadata.name == setfile.firmwareName && metadata.bytes == setfile.size &&
                        metadata.stage == "extracted-template" &&
                        metadata.requiresModuleCalibration == setfile.requiresModuleCalibration &&
                        Self.cameraDaemonPaths.contains(metadata.source) &&
                        metadata.sourceSHA256.count == 64 &&
                        metadata.sourceSHA256.allSatisfy { $0.isHexDigit },
                        "Saved ISP setfile metadata does not match this board")
            try require(metadata.sha256 == data.sha256, "Saved ISP setfile checksum mismatch")
        } else {
            try require(allowLegacyMetadata, "Saved ISP setfile provenance is missing")
        }
        try package.add(FirmwareFile(name: setfile.firmwareName, data: data))
    }
}
