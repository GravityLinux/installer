// SPDX-License-Identifier: GPL-2.0-only
import Foundation

/// Live image metadata. A CDN entry cannot add hardware or firmware support.
public enum ReleaseCatalog {
    public static let productionURL = URL(string: "https://cdn.gravitylinux.org/installer/installer_data.json")!
    public static let productionRepository = URL(string: "https://cdn.gravitylinux.org")!
    private struct Document: Decodable { let os_list: [SoftwareTemplate] }
    static func validateSource(_ url: URL) throws {
        try require(url.isFileURL || url.scheme == "https" || (url.scheme == "http" && ["localhost", "127.0.0.1", "::1"].contains(url.host ?? "")), "Image metadata and downloads require HTTPS")
    }
    static func isLocalNetworkHost(_ host: String?) -> Bool {
        guard let raw = host?.lowercased(), !raw.isEmpty else { return false }
        let host = raw.hasPrefix("[") && raw.hasSuffix("]") ? String(raw.dropFirst().dropLast()) : raw
        if host == "localhost" || host == "127.0.0.1" || host == "::1" || host.hasSuffix(".local") { return true }
        let octets = host.split(separator: ".").compactMap { Int($0) }
        if octets.count == 4 && octets.allSatisfy({ (0...255).contains($0) }) {
            if octets[0] == 10 { return true }
            if octets[0] == 172 && (16...31).contains(octets[1]) { return true }
            if octets[0] == 192 && octets[1] == 168 { return true }
            if octets[0] == 169 && octets[1] == 254 { return true }
        }
        if host.hasPrefix("fc") || host.hasPrefix("fd") || host.hasPrefix("fe80:") { return true }
        return false
    }
    private static func isTransientNetworkError(_ error: Error) -> Bool {
        guard let urlError = error as? URLError else { return false }
        switch urlError.code {
        case .notConnectedToInternet, .networkConnectionLost, .cannotConnectToHost, .dnsLookupFailed, .timedOut:
            return true
        default:
            return false
        }
    }
    static func fetch(_ url: URL) throws -> Data {
        try validateSource(url)
        let data: Data
        if url.isFileURL { data = try Data(contentsOf: url) }
        else {
            let localNetwork = isLocalNetworkHost(url.host)
            let configuration = URLSessionConfiguration.ephemeral
            configuration.timeoutIntervalForRequest = 30
            configuration.timeoutIntervalForResource = localNetwork ? 30 : 60
            // macOS 15+ Local Network Privacy asynchronously authorizes LAN hosts on
            // first connect; without waitsForConnectivity, URLSession fails immediately
            // with NSURLErrorNotConnectedToInternet (-1009) before approval completes.
            configuration.waitsForConnectivity = localNetwork
            let session = URLSession(configuration: configuration); defer { session.invalidateAndCancel() }
            var request = URLRequest(url: url, cachePolicy: .reloadIgnoringLocalCacheData)
            request.setValue("no-cache", forHTTPHeaderField: "Cache-Control")
            let maxAttempts = localNetwork ? 3 : 2
            var lastError: Error?
            var fetched: Data?
            for attempt in 0..<maxAttempts {
                do {
                    let (body, response) = try HTTPRangeSource.request(request, session: session)
                    try require(response.statusCode == 200, "Could not load available installation images from the CDN (HTTP \(response.statusCode)).")
                    if let finalURL = response.url { try validateSource(finalURL) }
                    fetched = body
                    break
                } catch {
                    lastError = error
                    if attempt + 1 < maxAttempts && isTransientNetworkError(error) {
                        Thread.sleep(forTimeInterval: localNetwork ? 0.5 : 0.35)
                        continue
                    }
                    throw error
                }
            }
            guard let body = fetched else { throw lastError ?? InstallerError("Could not load available installation images from the CDN.") }
            data = body
        }
        try require(!data.isEmpty && data.count <= 8_000_000, "Invalid installation image metadata size")
        return data
    }
    static func candidates(_ data: Data, board: BoardProfile, developer: Bool, repository: URL, experimental: Bool = false, source: URL? = nil) throws -> [String: SoftwareTemplate] {
        try validateSource(repository)
        let document: Document
        do {
            document = try JSONDecoder().decode(Document.self, from: data)
        } catch {
            let location = source.map { " from \($0.absoluteString)" } ?? ""
            throw InstallerError("Failed to parse installation catalog JSON\(location) (expected installer_data.json): \(error.localizedDescription)")
        }
        let encoder = JSONEncoder(); encoder.outputFormatting = [.sortedKeys]
        var result: [String: SoftwareTemplate] = [:]
        for template in document.os_list where template.experimental == experimental && template.supports(board) && (!template.expert || developer) {
            try require(!template.name.isEmpty, "An installation image is missing its name")
            try require((template.mode != .linux || !template.layout.isEmpty) && template.layout.filter { $0.expand == true }.count <= 1, "Invalid image partition definition")
            if template.mode == .uefi { try require(template.layout.count == 1, "UEFI-only installation requires exactly one ESP") }
            _ = try board.boot.downloadURL(template.boot_object, repository: repository)
            var total: Int64 = 0
            for part in template.layout {
                let bytes = try part.bytes, sum = total.addingReportingOverflow(bytes)
                try require(bytes > 0 && !sum.overflow && sum.partialValue <= Int64.max / 4, "Invalid image partition size")
                total = sum.partialValue
                try require(part.format == nil || part.format == "fat", "Unsupported partition format")
                if part.image != nil || part.source != nil { try require(template.package != nil, "Release image has no package") }
            }
            if let package = template.package { _ = try packageURL(package, repository: repository) }
            // All image/layout fields and the package host are bound to review.
            let identity = try encoder.encode(template) + Data(repository.absoluteString.utf8)
            result[board.id + ":cdn:" + identity.sha256] = template
        }
        return result
    }
    static func packageURL(_ value: String, repository: URL) throws -> URL {
        guard let url = URL(string: value, relativeTo: repository.appendingPathComponent("os/"))?.absoluteURL else { throw InstallerError("Invalid installation image URL") }
        try validateSource(url); return url
    }
}
