// SPDX-License-Identifier: GPL-2.0-only
import Foundation

/// A titled block of `key: value` fields followed by free-form rows.
struct DiagnosticSection: Equatable {
    let title: String
    var fields: [Field] = []
    var rows: [String] = []

    struct Field: Equatable {
        let key: String, value: String
    }

    init(_ title: String) { self.title = title }

    mutating func add(_ key: String, _ value: String) { fields.append(Field(key: key, value: value.isEmpty ? "(empty)" : value)) }
    mutating func add(_ key: String, _ value: Bool) { add(key, value ? "yes" : "no") }
    mutating func add(_ key: String, bytes: Int64) { add(key, DiagnosticFormat.bytes(bytes)) }
    mutating func add(_ key: String, _ value: String?) { add(key, value ?? "none") }
    mutating func row(_ text: String) { rows.append(text) }

    var lines: [String] {
        let width = fields.map(\.key.count).max() ?? 0
        return fields.map { $0.key.padding(toLength: width, withPad: " ", startingAt: 0) + " : " + $0.value } + rows
    }
}

enum DiagnosticFormat {
    /// Exact byte count plus a readable size, so values compare exactly in reports.
    static func bytes(_ value: Int64) -> String { "\(value) (\(sizeText(value)))" }
    static func hex(_ value: Int64) -> String { "0x" + String(value, radix: 16) }
    static func short(_ hash: String?) -> String { hash.map { String($0.prefix(16)) } ?? "none" }

    /// The Mac's model identifier, such as `Mac16,10`.
    static var modelIdentifier: String {
        var size = 0
        guard sysctlbyname("hw.model", nil, &size, nil, 0) == 0, size > 0 else { return "unknown" }
        var buffer = [CChar](repeating: 0, count: size)
        guard sysctlbyname("hw.model", &buffer, &size, nil, 0) == 0 else { return "unknown" }
        return String(cString: buffer)
    }
}
