// SPDX-License-Identifier: GPL-2.0-only
import Foundation
import CInstallerSupport

/// Stage1 is release content from the selected CDN, never an app resource.
/// Keep the verified bytes for the whole operation so no later request can
/// change the bootloader after partition changes have begun.
enum Stage1Download {
    static let maximumCompressedBytes = 32 * 1024 * 1024
    static let maximumBytes = 256 * 1024 * 1024

    static func load(boot: BoardBootAssets, name: String, repository: URL, events: EventSink, session: URLSession? = nil) throws -> Data {
        let url = try boot.downloadURL(name, repository: repository)
        events(InstallEvent(.stage1))
        let configuration = URLSessionConfiguration.ephemeral
        configuration.timeoutIntervalForRequest = 30; configuration.timeoutIntervalForResource = 60
        configuration.waitsForConnectivity = ReleaseCatalog.isLocalNetworkHost(url.host)
        let owned = session == nil
        let session = session ?? URLSession(configuration: configuration)
        defer { if owned { session.invalidateAndCancel() } }

        let result: Data
        if name.hasSuffix(".gz") {
            let checksum = try fetch(url.appendingPathExtension("sha256"), limit: 4096, session: session)
            let compressed = try fetch(url, limit: maximumCompressedBytes, session: session)
            try verify(compressed, checksum: checksum, name: name)
            result = try decompressGzip(compressed, limit: maximumBytes)
        } else {
            let gzName = name + ".gz"
            let gzURL = try boot.downloadURL(gzName, repository: repository)
            if let gzChecksum = try fetchOptional(gzURL.appendingPathExtension("sha256"), limit: 4096, session: session) {
                let compressed = try fetch(gzURL, limit: maximumCompressedBytes, session: session)
                try verify(compressed, checksum: gzChecksum, name: gzName)
                result = try decompressGzip(compressed, limit: maximumBytes)
            } else {
                let checksum = try fetch(url.appendingPathExtension("sha256"), limit: 4096, session: session)
                let bytes = try fetch(url, limit: maximumBytes, session: session)
                try verify(bytes, checksum: checksum, name: name)
                result = bytes
            }
        }
        events(InstallEvent(.stage1, fraction: 1))
        return result
    }

    private static func fetch(_ url: URL, limit: Int, session: URLSession) throws -> Data {
        guard let bytes = try fetchOptional(url, limit: limit, session: session) else {
            throw InstallerError("Could not download stage1 from \(url.absoluteString) (HTTP 404)")
        }
        return bytes
    }

    private static func fetchOptional(_ url: URL, limit: Int, session: URLSession) throws -> Data? {
        try ReleaseCatalog.validateSource(url)
        let bytes: Data
        if url.isFileURL {
            guard fm.fileExists(atPath: url.path) else { return nil }
            let file = try FileHandle(forReadingFrom: url); defer { try? file.close() }
            bytes = try file.read(upToCount: limit + 1) ?? Data()
        } else {
            var request = URLRequest(url: url, cachePolicy: .reloadIgnoringLocalCacheData)
            request.setValue("no-cache", forHTTPHeaderField: "Cache-Control")
            request.setValue("identity", forHTTPHeaderField: "Accept-Encoding")
            let (data, response) = try HTTPRangeSource.request(request, session: session)
            if let final = response.url { try ReleaseCatalog.validateSource(final) }
            if response.statusCode == 404 { return nil }
            try require(response.statusCode == 200, "Could not download stage1 from \(url.absoluteString) (HTTP \(response.statusCode))")
            bytes = data
        }
        try require(!bytes.isEmpty && bytes.count <= limit, "Invalid stage1 download size: \(url.lastPathComponent)")
        return bytes
    }

    static func decompressGzip(_ compressed: Data, limit: Int = maximumBytes) throws -> Data {
        guard let state = gravity_gunzip_create() else {
            throw InstallerError("Could not initialize stage1 gzip decompressor")
        }
        defer { gravity_inflate_destroy(state) }

        var output = Data()
        var scratch = [UInt8](repeating: 0, count: 1024 * 1024)
        var pos = 0
        var ended = false

        try compressed.withUnsafeBytes { rawIn in
            let base = rawIn.bindMemory(to: UInt8.self).baseAddress
            while !ended {
                var used = compressed.count - pos
                var produced = scratch.count
                let result = scratch.withUnsafeMutableBufferPointer { outBuf in
                    gravity_inflate(
                        state,
                        base.map { $0.advanced(by: pos) },
                        &used,
                        outBuf.baseAddress!,
                        &produced
                    )
                }
                pos += used
                if produced > 0 {
                    try require(output.count + produced <= limit, "Decompressed stage1 exceeds maximum allowed size")
                    output.append(contentsOf: scratch[..<produced])
                }
                if result == 1 {
                    ended = true
                } else {
                    try require(result == 0, "Invalid gzip stream in stage1 download")
                    try require(used > 0 || produced > 0, "Truncated gzip stream in stage1 download")
                }
            }
        }
        try require(pos == compressed.count, "Trailing data after gzip stream in stage1 download")
        try require(!output.isEmpty, "Decompressed stage1 image is empty")
        return output
    }

    private static func verify(_ bytes: Data, checksum: Data, name: String) throws {
        guard let text = String(data: checksum, encoding: .utf8) else { throw InstallerError("Invalid stage1 SHA-256 file") }
        let lines = text.split(whereSeparator: { $0.isNewline })
        try require(lines.count == 1, "Stage1 requires exactly one SHA-256 checksum")
        let fields = lines[0].split(whereSeparator: { $0.isWhitespace })
        guard let digest = fields.first else { throw InstallerError("Missing stage1 SHA-256 checksum") }
        try require(digest.count == 64 && digest.allSatisfy { "0123456789abcdefABCDEF".contains($0) } && fields.count <= 2, "Invalid stage1 SHA-256 checksum")
        if fields.count == 2 {
            let filename = fields[1].hasPrefix("*") ? fields[1].dropFirst() : fields[1][...]
            try require(filename == URL(fileURLWithPath: name).lastPathComponent, "The stage1 checksum names another file")
        }
        try require(bytes.sha256 == digest.lowercased(), "Stage1 SHA-256 mismatch; no partition changes have been made")
    }
}
