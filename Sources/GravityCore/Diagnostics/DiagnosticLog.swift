// SPDX-License-Identifier: GPL-2.0-only
import Foundation

/// Append-only installer log meant to be pasted into a bug report.
///
/// Every process that runs the engine writes its own file: the privileged worker
/// writes `/var/log/gravity-installer.log`, and the unprivileged client that builds
/// the plan the user reviews writes `~/Library/Logs/Gravity Installer/installer.log`.
/// Each entry is tagged with the process ID and role so the two can be compared.
///
/// The log never contains passwords, PTY transcripts, or administrator account names.
final class DiagnosticLog: @unchecked Sendable {
    static let privilegedLogURL = URL(fileURLWithPath: "/var/log/gravity-installer.log")

    /// Where an unprivileged client writes, or nil when the home Library cannot be resolved.
    static func clientLogURL(fileManager: FileManager = .default) -> URL? {
        fileManager.urls(for: .libraryDirectory, in: .userDomainMask).first?
            .appendingPathComponent("Logs/Gravity Installer/installer.log")
    }

    /// The destination for an engine: an explicit configuration value wins, then the
    /// privileged log for root workers. Demo engines never write.
    static func destination(for configuration: EngineConfiguration, effectiveUID: uid_t = geteuid()) -> URL? {
        if configuration.demo { return nil }
        return configuration.diagnosticLogURL ?? (effectiveUID == 0 ? privilegedLogURL : nil)
    }

    let url: URL?
    private let handle: FileHandle?
    private let tag: String
    private let lock = NSLock()
    private var previousEvent: (step: InstallStep, title: String, detail: String?)?
    private var loggedOnce: Set<String> = []
    private var lastSections: [String: [String]] = [:]

    init(destination: URL?, role: String = geteuid() == 0 ? "privileged" : "client", pid: Int32 = getpid()) {
        tag = "[pid \(pid) \(role)]"
        guard let destination, let handle = Self.open(destination) else { url = nil; handle = nil; return }
        self.url = destination; self.handle = handle
    }

    private static func open(_ url: URL) -> FileHandle? {
        let fm = FileManager.default
        try? fm.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
        if !fm.fileExists(atPath: url.path) { fm.createFile(atPath: url.path, contents: nil, attributes: [.posixPermissions: 0o600]) }
        guard let handle = try? FileHandle(forWritingTo: url) else { return nil }
        _ = try? handle.seekToEnd()
        return handle
    }

    deinit { try? handle?.close() }

    /// The last progress step, used to explain where a failure happened.
    var lastContext: String? {
        lock.lock(); defer { lock.unlock() }
        guard let previous = previousEvent else { return nil }
        if let detail = previous.detail, !detail.isEmpty { return "\(previous.title) (\(detail))" }
        return previous.title
    }

    /// Progress events, with consecutive repeats collapsed. Command lines are always logged.
    func event(_ event: InstallEvent) {
        lock.lock(); defer { lock.unlock() }
        if let command = event.command {
            write("cmd: \(command)")
            return
        }
        if let previous = previousEvent, previous.step == event.step, previous.title == event.title,
           previous.detail == event.detail, event.fraction != 1 { return }
        previousEvent = (event.step, event.title, event.detail)
        write("step \(event.step.rawValue): \(event.title)" + (event.detail.map { " (\($0))" } ?? ""))
    }

    func command(_ commandLine: String) {
        lock.lock(); defer { lock.unlock() }
        write("cmd: \(commandLine)")
    }

    func failure(_ message: String) {
        lock.lock(); defer { lock.unlock() }
        let step = previousEvent?.step.rawValue ?? "none"
        write("ERROR during step \(step): " + message.replacingOccurrences(of: "\n", with: " "))
    }

    /// A one-line note, such as `startup-selection matches=true`.
    func note(_ category: String, _ fields: [(String, String)]) {
        lock.lock(); defer { lock.unlock() }
        write(([category] + fields.map { "\($0.0)=\($0.1)" }).joined(separator: " "))
    }

    /// A multi-line section. When `deduplicate` is set and the section's content is
    /// identical to the last time it was written, only a short "unchanged" line is logged.
    func record(_ section: DiagnosticSection, deduplicate: Bool = false) {
        lock.lock(); defer { lock.unlock() }
        let lines = section.lines
        if deduplicate && lastSections[section.title] == lines {
            write("\(section.title): unchanged since the last check")
            return
        }
        lastSections[section.title] = lines
        write(([section.title] + lines.map { "    " + $0 }).joined(separator: "\n"))
    }

    /// Writes a section only the first time a key is seen in this process.
    func recordOnce(_ key: String, _ section: () -> DiagnosticSection) {
        lock.lock()
        let first = loggedOnce.insert(key).inserted
        lock.unlock()
        if first { record(section()) }
    }

    private func write(_ text: String) {
        guard let handle else { return }
        let stamp = ISO8601DateFormatter().string(from: Date())
        try? handle.write(contentsOf: Data("\(stamp) \(tag) \(text)\n".utf8))
    }
}

extension EngineConfiguration {
    /// Called by the app at launch. The unprivileged client builds the plan the
    /// user reviews, so it logs too; root workers already default to /var/log.
    public mutating func enableClientDiagnosticLog(effectiveUID: uid_t = geteuid()) {
        guard effectiveUID != 0, !demo, diagnosticLogURL == nil else { return }
        diagnosticLogURL = DiagnosticLog.clientLogURL()
    }
}
