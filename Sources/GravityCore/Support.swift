// SPDX-License-Identifier: GPL-2.0-only
import Foundation
import CryptoKit
import CInstallerSupport

public struct InstallerError: LocalizedError, Sendable {
    public let message: String
    public let didBeginMutation: Bool
    public init(_ message: String, didBeginMutation: Bool = false) {
        self.message = message; self.didBeginMutation = didBeginMutation
    }
    public var errorDescription: String? { message }
}
func require(_ condition: @autoclosure () throws -> Bool, _ message: String) throws {
    if try !condition() { throw InstallerError(message) }
}
let fm = FileManager.default
extension URL {
    func appending(_ path: String) -> URL { appendingPathComponent(path) }
}
func mkdir(_ url: URL) throws { try fm.createDirectory(at: url, withIntermediateDirectories: true) }
func write(_ data: Data, to url: URL) throws { try mkdir(url.deletingLastPathComponent()); try data.write(to: url, options: .atomic) }
func copy(_ from: URL, _ to: URL) throws {
    try mkdir(to.deletingLastPathComponent())
    if fm.fileExists(atPath: to.path) { try fm.removeItem(at: to) }
    try fm.copyItem(at: from, to: to)
}
/// Match the directory merge used by Asahi's external-Preboot cp -R workaround.
/// Keep destination files that are absent from the source, and do not traverse
/// a destination symlink while copying authentication metadata.
func copyMergingDirectory(_ from: URL, _ to: URL) throws {
    let sourceType = try fm.attributesOfItem(atPath: from.path)[.type] as? FileAttributeType
    let destinationType = (try? fm.attributesOfItem(atPath: to.path)[.type]) as? FileAttributeType
    if sourceType == .typeDirectory {
        try require(destinationType == nil || destinationType == .typeDirectory, "Cannot merge Preboot metadata into a file or symbolic link")
        if destinationType == nil { try copy(from, to); return }
        for child in try fm.contentsOfDirectory(at: from, includingPropertiesForKeys: nil) {
            try copyMergingDirectory(child, to.appending(child.lastPathComponent))
        }
    } else {
        try require(destinationType != .typeDirectory, "Cannot replace a Preboot metadata directory with a file")
        try mkdir(to.deletingLastPathComponent())
        if destinationType != nil { try fm.removeItem(at: to) }
        try fm.copyItem(at: from, to: to)
    }
}
func plist(_ data: Data) throws -> [String: Any] {
    guard let value = try PropertyListSerialization.propertyList(from: data, options: [], format: nil) as? [String: Any] else {
        throw InstallerError("Expected a property list dictionary")
    }
    return value
}
func plist(_ url: URL) throws -> [String: Any] { try plist(Data(contentsOf: url)) }
func writePlist(_ value: [String: Any], _ url: URL) throws {
    try write(PropertyListSerialization.data(fromPropertyList: value, format: .xml, options: 0), to: url)
}
func jsonData(_ value: Any) throws -> Data { try JSONSerialization.data(withJSONObject: value, options: [.prettyPrinted, .sortedKeys]) }
func int(_ value: Any?) -> Int64 { (value as? NSNumber)?.int64Value ?? 0 }
func string(_ value: Any?) -> String { value as? String ?? "" }
func dict(_ value: Any?) -> [String: Any] { value as? [String: Any] ?? [:] }
func array(_ value: Any?) -> [[String: Any]] { value as? [[String: Any]] ?? [] }
func alignUp(_ n: Int64, _ a: Int64 = 1_048_576) -> Int64 { (n + a - 1) & ~(a - 1) }
func alignDown(_ n: Int64, _ a: Int64 = 1_048_576) -> Int64 { n & ~(a - 1) }
public func parseSize(_ input: String) throws -> Int64 {
    let s = input.uppercased().replacingOccurrences(of: " ", with: "")
    for (suffix, factor) in [("TIB", 1_099_511_627_776.0), ("GIB", 1_073_741_824.0), ("MIB", 1_048_576.0), ("KIB", 1024.0), ("TB", 1e12), ("GB", 1e9), ("MB", 1e6), ("KB", 1e3), ("B", 1.0), ("", 1.0)] {
        if s.hasSuffix(suffix), let n = Double(s.dropLast(suffix.count)), n.isFinite, n >= 0, n * factor < Double(Int64.max) { return Int64(n * factor) }
    }
    throw InstallerError("Invalid size: \(input)")
}
public func sizeText(_ bytes: Int64) -> String { ByteCountFormatter.string(fromByteCount: bytes, countStyle: .decimal) }
func versionAtLeast(_ version: String, _ minimum: String) -> Bool {
    version.compare(minimum, options: .numeric) != .orderedAscending
}
extension Data {
    var hex: String { map { String(format: "%02x", $0) }.joined() }
    var sha256: String { Data(SHA256.hash(data: self)).hex }
    var crc32: UInt32 { withUnsafeBytes { gravity_crc32(0, $0.bindMemory(to: UInt8.self).baseAddress, count) } }
    func uint(_ offset: Int, _ bytes: Int, big: Bool = false) throws -> UInt64 {
        try require(offset >= 0 && bytes > 0 && bytes <= 8 && offset <= count - bytes, "Truncated binary data")
        var n: UInt64 = 0
        for i in 0..<bytes { n |= UInt64(self[startIndex + offset + i]) << ((big ? bytes - 1 - i : i) * 8) }
        return n
    }
    func part(_ offset: Int, _ count: Int) throws -> Data {
        try require(offset >= 0 && count >= 0 && offset <= self.count - count, "Truncated binary data")
        return subdata(in: offset..<(offset + count))
    }
    mutating func appendLE(_ n: UInt64, bytes: Int = 4) { for i in 0..<bytes { append(UInt8(truncatingIfNeeded: n >> (8*i))) } }
    mutating func pad(to alignment: Int) { append(Data(count: (alignment - count % alignment) % alignment)) }
}
func checksums(_ url: URL) throws -> (sha256: String, crc: UInt32, size: Int64) {
    let descriptor = open(url.path, O_RDONLY | O_CLOEXEC)
    try require(descriptor >= 0, "Could not open \(url.lastPathComponent) for checksum verification (errno \(errno))")
    defer { close(descriptor) }
    var hash = SHA256(); var crc: UInt32 = 0; var size: Int64 = 0
    var buffer = Data(count: 1_048_576)
    while true {
        let count = buffer.withUnsafeMutableBytes { read(descriptor, $0.baseAddress, $0.count) }
        if count < 0 && errno == EINTR { continue }
        try require(count >= 0, "Could not read \(url.lastPathComponent) for checksum verification (errno \(errno))")
        if count == 0 { break }
        let data = buffer.prefix(count)
        hash.update(data: data); crc = data.withUnsafeBytes { gravity_crc32(crc, $0.bindMemory(to: UInt8.self).baseAddress, data.count) }; size += Int64(data.count)
    }
    return (Data(hash.finalize()).hex, crc, size)
}

/// Formats executable + argument arrays into copy-pasteable POSIX shell commands.
public enum ShellCommand {
    public static func quote(_ argument: String) -> String {
        if argument.isEmpty { return "''" }
        let isSafe = argument.unicodeScalars.allSatisfy { scalar in
            let v = scalar.value
            return (v >= 0x30 && v <= 0x39) // 0-9
                || (v >= 0x41 && v <= 0x5A) // A-Z
                || (v >= 0x61 && v <= 0x7A) // a-z
                || v == 0x5F || v == 0x2E || v == 0x2F || v == 0x3A || v == 0x3D || v == 0x2B || v == 0x2D // _ . / : = + -
        }
        if isSafe { return argument }
        return "'" + argument.replacingOccurrences(of: "'", with: "'\\''") + "'"
    }

    public static func format(_ executable: String, _ arguments: [String]) -> String {
        ([executable] + arguments).map(quote).joined(separator: " ")
    }
}

/// Wraps a CommandRunning implementation to emit each exact formatted command
/// right before execution so both logs and live UI show what is running.
final class ObservingCommands: CommandRunning, @unchecked Sendable {
    private let base: CommandRunning
    private let lock = NSLock()
    private var currentStep: InstallStep
    private let onCommand: @Sendable (InstallStep, String) -> Void

    init(base: CommandRunning, initialStep: InstallStep, onCommand: @escaping @Sendable (InstallStep, String) -> Void) {
        self.base = base
        self.currentStep = initialStep
        self.onCommand = onCommand
    }

    func setStep(_ step: InstallStep) {
        lock.lock()
        currentStep = step
        lock.unlock()
    }

    func record(_ executable: String, _ arguments: [String]) {
        lock.lock()
        let step = currentStep
        lock.unlock()
        onCommand(step, ShellCommand.format(executable, arguments))
    }

    func run(_ executable: String, _ arguments: [String], input: Data?) throws -> Data {
        record(executable, arguments)
        return try base.run(executable, arguments, input: input)
    }

    func runStreaming(_ executable: String, _ arguments: [String], onOutput: @escaping (String) -> Void) throws -> Data {
        record(executable, arguments)
        return try base.runStreaming(executable, arguments, onOutput: onOutput)
    }

    func authenticated(_ executable: String, _ arguments: [String], credentials: Credentials) throws {
        record(executable, arguments)
        try base.authenticated(executable, arguments, credentials: credentials)
    }
}

/// Commands are argument arrays, never shell text. Credential arguments are not logged.
public protocol CommandRunning: Sendable {
    func run(_ executable: String, _ arguments: [String], input: Data?) throws -> Data
    func runStreaming(_ executable: String, _ arguments: [String], onOutput: @escaping (String) -> Void) throws -> Data
    func authenticated(_ executable: String, _ arguments: [String], credentials: Credentials) throws
}
public extension CommandRunning {
    func runStreaming(_ executable: String, _ arguments: [String], onOutput: @escaping (String) -> Void) throws -> Data {
        let data = try run(executable, arguments, input: nil)
        let text = String(decoding: data, as: UTF8.self)
        for line in text.components(separatedBy: CharacterSet.newlines) where !line.isEmpty {
            onOutput(line)
        }
        return data
    }
    func authenticated(_ executable: String, _ arguments: [String], credentials: Credentials) throws {
        _ = try run(executable, arguments, input: Data((credentials.username + "\n" + credentials.password + "\n").utf8))
    }
}
public struct SystemCommands: CommandRunning {
    public init() {}
    public func run(_ executable: String, _ arguments: [String], input: Data? = nil) throws -> Data {
        let process = Process(); process.executableURL = URL(fileURLWithPath: executable); process.arguments = arguments
        // File output avoids pipe deadlocks on large ioreg/diskutil output.
        let temp = try TemporaryDirectory(prefix: "gravity-command")
        let out = temp.url.appending("stdout"); let err = temp.url.appending("stderr")
        fm.createFile(atPath: out.path, contents: nil); fm.createFile(atPath: err.path, contents: nil)
        let stdout = try FileHandle(forWritingTo: out), stderr = try FileHandle(forWritingTo: err)
        defer { try? stdout.close(); try? stderr.close() }
        process.standardOutput = stdout; process.standardError = stderr
        if let input {
            let stdin = Pipe(); process.standardInput = stdin
            _ = fcntl(stdin.fileHandleForWriting.fileDescriptor, F_SETNOSIGPIPE, 1)
            try process.run()
            var writeError: Error?
            do { try stdin.fileHandleForWriting.write(contentsOf: input) }
            catch { writeError = error }
            try? stdin.fileHandleForWriting.close()
            process.waitUntilExit()
            if process.terminationStatus == 0, let writeError {
                let ns = writeError as NSError
                if ns.domain != NSPOSIXErrorDomain || ns.code != Int(EPIPE) { throw writeError }
            }
        } else {
            process.standardInput = FileHandle.nullDevice
            try process.run(); process.waitUntilExit()
        }
        let data = try Data(contentsOf: out)
        if process.terminationStatus != 0 {
            let errData = readBounded(err, limit: 131_072)
            let detail = String(decoding: errData + data.prefix(131_072), as: UTF8.self)
            throw InstallerError("\(URL(fileURLWithPath: executable).lastPathComponent) failed (\(process.terminationStatus)). \(detail)")
        }
        return data
    }
}
func readBounded(_ url: URL, limit: Int) -> Data {
    guard let handle = try? FileHandle(forReadingFrom: url) else { return Data() }
    defer { try? handle.close() }
    let size = (try? handle.seekToEnd()) ?? 0
    if size > UInt64(limit) {
        _ = try? handle.seek(toOffset: size - UInt64(limit))
        return Data("... (stderr truncated)\n".utf8) + ((try? handle.read(upToCount: limit)) ?? Data())
    }
    _ = try? handle.seek(toOffset: 0)
    return (try? handle.read(upToCount: limit)) ?? Data()
}
enum TemporaryDirectoryRegistry {
    private static let lock = NSLock()
    private static var directories: Set<String> = []
    private static var mounts: Set<String> = []
    static func registerDirectory(_ path: String) {
        lock.lock(); directories.insert(path); lock.unlock()
    }
    static func unregisterDirectory(_ path: String) {
        lock.lock(); directories.remove(path); lock.unlock()
    }
    static func registerMount(_ path: String) {
        lock.lock(); mounts.insert(path); lock.unlock()
    }
    static func unregisterMount(_ path: String) {
        lock.lock(); mounts.remove(path); lock.unlock()
    }
    static func activeDirectories() -> [String] {
        lock.lock(); defer { lock.unlock() }; return Array(directories)
    }
    static func cleanupAll() {
        lock.lock()
        let activeMounts = Array(mounts)
        let activeDirs = Array(directories)
        mounts.removeAll()
        directories.removeAll()
        lock.unlock()
        for mount in activeMounts {
            let process = Process()
            process.executableURL = URL(fileURLWithPath: "/usr/bin/hdiutil")
            process.arguments = ["detach", "-force", mount]
            process.standardOutput = FileHandle.nullDevice
            process.standardError = FileHandle.nullDevice
            if (try? process.run()) != nil { process.waitUntilExit() }
        }
        for path in activeDirs {
            try? FileManager.default.removeItem(atPath: path)
        }
    }
}
public enum ProcessSignalSupport {
    private static let lock = NSLock()
    private static var sources: [DispatchSourceSignal] = []
    private static let signalQueue = DispatchQueue(label: "org.gravitylinux.installer.signals")
    public static func ignoreBrokenPipe() { signal(SIGPIPE, SIG_IGN) }
    public static func installCleanupHandlers() {
        lock.lock(); defer { lock.unlock() }
        guard sources.isEmpty else { return }
        for sig in [SIGINT, SIGTERM] {
            signal(sig, SIG_IGN)
            let source = DispatchSource.makeSignalSource(signal: sig, queue: signalQueue)
            source.setEventHandler {
                TemporaryDirectoryRegistry.cleanupAll()
                exit(128 + sig)
            }
            source.resume()
            sources.append(source)
        }
    }
}
final class TemporaryDirectory {
    let url: URL
    init(prefix: String = "gravity") throws {
        url = fm.temporaryDirectory.appending("\(prefix)-\(UUID().uuidString)")
        try fm.createDirectory(at: url, withIntermediateDirectories: false, attributes: [.posixPermissions: 0o700])
        TemporaryDirectoryRegistry.registerDirectory(url.path)
    }
    deinit {
        TemporaryDirectoryRegistry.unregisterDirectory(url.path)
        try? fm.removeItem(at: url)
    }
}

func posixRead(_ fd: Int32, maxBytes: Int = 4096) throws -> Data? {
    var buffer = [UInt8](repeating: 0, count: maxBytes)
    while true {
        let n = buffer.withUnsafeMutableBytes { Darwin.read(fd, $0.baseAddress, $0.count) }
        if n > 0 { return Data(buffer.prefix(n)) }
        if n == 0 { return Data() }
        if errno == EINTR { continue }
        if errno == EAGAIN || errno == EWOULDBLOCK { return nil }
        if errno == EIO { return Data() }
        throw InstallerError("Stream read failed (errno \(errno))")
    }
}

func posixWriteAll(_ fd: Int32, data: Data, context: String = "Stream write") throws {
    try data.withUnsafeBytes { raw in
        guard let base = raw.baseAddress else { return }
        var offset = 0
        while offset < raw.count {
            let n = Darwin.write(fd, base.advanced(by: offset), raw.count - offset)
            if n > 0 { offset += n; continue }
            if n < 0 && errno == EINTR { continue }
            let code = errno
            let reason = String(cString: strerror(code))
            throw InstallerError("\(context) failed: \(reason) (errno \(code))")
        }
    }
}

/// Buffers arbitrary streaming chunks (such as ZIP deflate output) into aligned
/// blocks so raw macOS character block devices (/dev/rdisk*) never receive
/// non-sector-aligned write() calls (which fail with EINVAL).
final class AlignedDeviceWriter {
    let path: String
    let label: String
    let alignment: Int
    let chunkSize: Int
    private var fd: Int32
    private var buffer: Data
    private(set) var bytesWritten: Int64 = 0

    init(path: String, label: String, alignment: Int = 4096, chunkSize: Int = 1_048_576) throws {
        try require(alignment > 0 && chunkSize >= alignment && chunkSize % alignment == 0, "Invalid raw device write alignment")
        let opened = open(path, O_WRONLY | O_CLOEXEC)
        if opened < 0 {
            let code = errno
            throw InstallerError("Could not open \(label) (\(path)) for writing: \(String(cString: strerror(code))) (errno \(code))")
        }
        self.path = path
        self.label = label
        self.alignment = alignment
        self.chunkSize = chunkSize
        self.fd = opened
        self.buffer = Data()
        self.buffer.reserveCapacity(chunkSize + alignment)
    }

    func write(_ data: Data) throws {
        guard !data.isEmpty else { return }
        buffer.append(data)
        let fullCount = (buffer.count / chunkSize) * chunkSize
        guard fullCount > 0 else { return }
        var offset = 0
        while offset < fullCount {
            let block = Data(buffer[offset..<(offset + chunkSize)])
            try posixWriteAll(fd, data: block, context: "Writing \(label) to \(path) at offset \(bytesWritten)")
            bytesWritten += Int64(block.count)
            offset += chunkSize
        }
        if fullCount == buffer.count {
            buffer.removeAll(keepingCapacity: true)
        } else {
            buffer = Data(buffer[fullCount...])
        }
    }

    func finish() throws {
        if !buffer.isEmpty {
            try require(buffer.count % alignment == 0, "Unaligned trailing data (\(buffer.count) bytes) while writing \(label) to \(path)")
            try posixWriteAll(fd, data: buffer, context: "Writing \(label) to \(path) at offset \(bytesWritten)")
            bytesWritten += Int64(buffer.count)
            buffer.removeAll(keepingCapacity: false)
        }
        if fsync(fd) != 0 {
            let code = errno
            // Raw character block devices (/dev/rdisk*) bypass the buffer cache and
            // may return EINVAL or ENOTSUP for fsync().
            if code != EINVAL && code != ENOTSUP {
                throw InstallerError("Syncing \(label) (\(path)) failed: \(String(cString: strerror(code))) (errno \(code))")
            }
        }
        let closeResult = Darwin.close(fd)
        fd = -1
        if closeResult != 0 {
            let code = errno
            throw InstallerError("Closing \(label) (\(path)) failed: \(String(cString: strerror(code))) (errno \(code))")
        }
    }

    deinit {
        if fd >= 0 { _ = Darwin.close(fd) }
    }
}

extension SystemCommands {
    /// Run a command under a PTY so tools like `diskutil` flush real-time
    /// progress lines and percentage updates instead of buffering to a file.
    public func runStreaming(_ executable: String, _ arguments: [String], onOutput: @escaping (String) -> Void) throws -> Data {
        var strings = ([executable] + arguments).map { strdup($0) }; strings.append(nil)
        defer { for pointer in strings { free(pointer) } }
        var fd: Int32 = -1
        let pid = strings.withUnsafeMutableBufferPointer { argv in executable.withCString { gravity_spawn_pty($0, argv.baseAddress, &fd) } }
        try require(pid > 0 && fd >= 0, "Could not start \(URL(fileURLWithPath: executable).lastPathComponent)")
        _ = fcntl(fd, F_SETNOSIGPIPE, 1)
        defer { close(fd) }
        var collected = Data()
        var pending = ""
        var reaped = false
        do {
            while true {
                let readable = gravity_poll_readable(fd, 250)
                try require(readable >= 0, "\(URL(fileURLWithPath: executable).lastPathComponent) stream failed")
                guard readable > 0 else { continue }
                guard let chunk = try posixRead(fd, maxBytes: 4096) else { continue }
                if chunk.isEmpty { break }
                if collected.count < 262_144 {
                    collected.append(chunk)
                } else {
                    collected = Data(collected.suffix(131_072)) + chunk
                }
                pending += String(decoding: chunk, as: UTF8.self)
                while let sep = pending.firstIndex(where: { $0 == "\n" || $0 == "\r" }) {
                    let segment = String(pending[..<sep])
                    pending.removeSubrange(...sep)
                    if !segment.isEmpty { onOutput(segment) }
                }
            }
            if !pending.isEmpty { onOutput(pending) }
            let result = gravity_wait_pty(pid)
            reaped = true
            if result != 0 {
                let detail = String(decoding: collected.suffix(131_072), as: UTF8.self)
                throw InstallerError("\(URL(fileURLWithPath: executable).lastPathComponent) failed (\(result)). \(detail)")
            }
            return collected
        } catch {
            if !reaped { kill(pid, SIGTERM); _ = gravity_wait_pty(pid) }
            throw error
        }
    }

    private static let confirmationPromptPattern =
        #"(\([yn]/[yn]\)|\[[yn]/[yn]\]|\byes/no\b|\b(?:type|enter) ['\"]?y['\"]? (?:to\b|or ['\"]?n['\"]?\s*\)))"#

    private static let usernamePromptPattern =
        #"^\s*(?:(?:please\s+)?(?:enter|specify|type)\s+(?:a\s+|an\s+|the\s+|your\s+)?(?:(?:local|macos|admin(?:istrator)?|authorized|volume\s+owner|machine\s+owner)\s+)*(?:user ?name|user)(?:\s+(?:for|of)\s+[^:\r\n?]{1,60})?|(?:(?:local|macos|admin(?:istrator)?|authorized|volume\s+owner|machine\s+owner)\s+)*user(?: ?name)?)\s*(?:\([^)]*\))?\s*[:?]\s*$"#

    private static let passwordPromptPattern =
        #"(?:password|passphrase)(?:\s+for\s+[^:\r\n]{1,60})?\s*:"#

    /// fork/exec under a controlling PTY. Passwords are sent only while ECHO is off.
    /// bputil/kmutil confirmations are answered from their text prompts.
    public func authenticated(_ executable: String, _ arguments: [String], credentials: Credentials) throws {
        try authenticated(executable, arguments, credentials: credentials, timeoutSeconds: 120)
    }

    func authenticated(_ executable: String, _ arguments: [String], credentials: Credentials, timeoutSeconds: TimeInterval) throws {
        try require(!credentials.username.contains("\n") && !credentials.password.contains("\n") && !credentials.password.contains("\0"), "Invalid administrator credentials")
        var strings = ([executable] + arguments).map { strdup($0) }; strings.append(nil)
        defer { for pointer in strings { free(pointer) } }
        var fd: Int32 = -1
        let pid = strings.withUnsafeMutableBufferPointer { argv in executable.withCString { gravity_spawn_pty($0, argv.baseAddress, &fd) } }
        try require(pid > 0 && fd >= 0, "Could not create an authentication terminal")
        _ = fcntl(fd, F_SETNOSIGPIPE, 1)
        var fdClosed = false
        func closeMaster() {
            if !fdClosed {
                fdClosed = true
                close(fd)
            }
        }
        defer { closeMaster() }
        let tool = URL(fileURLWithPath: executable).lastPathComponent
        var pending = "", transcript = "", answers = 0, passwords = 0
        var passwordSent = false
        var reaped = false
        var lastActivity = Date()
        do {
            while true {
                let readable = gravity_poll_readable(fd, 100)
                try require(readable >= 0, "Authentication terminal failed")
                if readable > 0 {
                    guard let data = try posixRead(fd, maxBytes: 4096) else { continue }
                    if data.isEmpty { break }
                    let chunk = String(decoding: data, as: UTF8.self)
                    let lowered = chunk.lowercased()
                    pending += lowered
                    transcript += chunk
                    if transcript.count > 16384 { transcript = String(transcript.suffix(16384)) }
                    let currentPrompt = pending.components(separatedBy: .newlines).last ?? ""
                    // Reset passwordSent if a fresh password prompt arrives (including
                    // "Enter password for user '<name>':") even if ECHO toggled back
                    // on and off faster than the 100 ms poll interval.
                    if currentPrompt.range(of: Self.passwordPromptPattern, options: .regularExpression) != nil {
                        passwordSent = false
                    }
                    lastActivity = Date()
                }
                if Date().timeIntervalSince(lastActivity) >= timeoutSeconds {
                    throw InstallerError(MachineOwner.classifyAuthFailure(
                        tool: tool,
                        username: credentials.username,
                        transcript: transcript,
                        password: credentials.password,
                        exitCode: nil,
                        timedOut: true
                    ))
                }
                if pending.count > 8192 { pending = String(pending.suffix(8192)) }
                let prompt = pending.components(separatedBy: .newlines).last ?? ""
                var response: String?
                let echo = gravity_terminal_echo(fd)
                if echo == 1 { passwordSent = false }
                if echo == 0 && !passwordSent {
                    let loweredTranscript = transcript.lowercased()
                    if passwords >= 1 && (MachineOwner.detectRejection(in: loweredTranscript) != nil || passwords >= 2) {
                        throw InstallerError(MachineOwner.classifyAuthFailure(
                            tool: tool,
                            username: credentials.username,
                            transcript: transcript,
                            password: credentials.password,
                            exitCode: nil,
                            timedOut: false,
                            repeatedPasswordPrompt: true
                        ))
                    }
                    passwords += 1
                    response = credentials.password; passwordSent = true
                } else if echo == 1 {
                    if prompt.range(of: Self.confirmationPromptPattern, options: .regularExpression) != nil {
                        response = "y"
                    } else if prompt.range(of: Self.usernamePromptPattern, options: .regularExpression) != nil {
                        if answers >= 1, MachineOwner.detectRejection(in: transcript.lowercased()) != nil {
                            throw InstallerError(MachineOwner.classifyAuthFailure(
                                tool: tool,
                                username: credentials.username,
                                transcript: transcript,
                                password: credentials.password,
                                exitCode: nil,
                                timedOut: false
                            ))
                        }
                        response = credentials.username
                    }
                }
                if let response {
                    answers += 1
                    if answers > 12 {
                        throw InstallerError(MachineOwner.classifyAuthFailure(
                            tool: tool,
                            username: credentials.username,
                            transcript: transcript,
                            password: credentials.password,
                            exitCode: nil,
                            timedOut: false
                        ))
                    }
                    try posixWriteAll(fd, data: Data((response + "\n").utf8)); pending = ""
                    lastActivity = Date()
                }
            }
            let result = gravity_wait_pty(pid)
            reaped = true
            if result != 0 {
                throw InstallerError(MachineOwner.classifyAuthFailure(
                    tool: tool,
                    username: credentials.username,
                    transcript: transcript,
                    password: credentials.password,
                    exitCode: result,
                    timedOut: false
                ))
            }
        } catch {
            // Close the PTY master FIRST so the child gets SIGHUP/EOF even if it
            // blocks or ignores SIGTERM during password input, then escalate
            // SIGTERM -> SIGKILL so cleanup can never wedge the installer.
            closeMaster()
            if !reaped { _ = gravity_terminate_pty(pid, 1500) }
            throw error
        }
    }
}
