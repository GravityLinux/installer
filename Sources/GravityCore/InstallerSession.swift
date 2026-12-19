// SPDX-License-Identifier: GPL-2.0-only
import Foundation
import CInstallerSupport

/// One GUI/TUI/API session. Read-only planning stays in the caller; the first
/// committed operation starts a private root process using the credentials
/// entered after Review. That process stays alive through completion/power-off.
private final class RPCClientState: @unchecked Sendable {
    private let configuration: EngineConfiguration
    private let events: EventSink
    var privileged: PrivilegedProcess?

    init(configuration: EngineConfiguration, events: @escaping EventSink) {
        self.configuration = configuration
        self.events = events
    }

    func connection(_ credentials: Credentials) throws -> PrivilegedProcess {
        if let privileged, privileged.isAlive { return privileged }
        let process = try PrivilegedProcess(configuration: configuration, credentials: credentials, events: events)
        privileged = process
        return process
    }
}

public actor InstallerSession {
    public let engine: InstallerEngine
    public let configuration: EngineConfiguration
    private let events: EventSink
    private let rpc: RPCClientState
    private var plans: [String: InstallPlan] = [:]
    private var maintenance: [String: MaintenancePlan] = [:]
    private let rpcQueue = DispatchQueue(label: "org.gravitylinux.installer.rpc")

    public init(configuration: EngineConfiguration, events: @escaping EventSink = { _ in }) {
        self.configuration = configuration; self.events = events
        self.rpc = RPCClientState(configuration: configuration, events: events)
        engine = InstallerEngine(configuration: configuration, events: events)
    }

    public func checkBoardSupport() async throws -> BoardPresentation { try await engine.checkBoardSupport() }
    public func inspect() async throws -> Inspection { try await engine.inspect() }
    public func availableSoftware() async throws -> [Software] { try await engine.availableSoftware() }
    public func stage2Status() async throws -> Stage2Status { try await engine.stage2Status() }
    public func plan(_ selection: InstallSelection) async throws -> InstallPlan {
        let plan = try await engine.plan(selection); plans = [plan.id: plan]; return plan
    }
    public func planMaintenance(installationID: String, operation: MaintenanceOperation) async throws -> MaintenancePlan {
        let plan = try await engine.planMaintenance(installationID: installationID, operation: operation)
        maintenance = [plan.id: plan]; return plan
    }
    public func planMaintenance(installationID: String, operation: String) async throws -> MaintenancePlan {
        guard let op = MaintenanceOperation(rawValue: operation) else { throw InstallerError("Unknown maintenance operation") }
        return try await planMaintenance(installationID: installationID, operation: op)
    }

    private var local: Bool { configuration.allowsUsernameEditing }

    private func runRPC<T: Sendable>(_ work: @escaping @Sendable (RPCClientState) throws -> T) async throws -> T {
        let rpc = self.rpc
        return try await withCheckedThrowingContinuation { continuation in
            rpcQueue.async {
                do { continuation.resume(returning: try work(rpc)) }
                catch { continuation.resume(throwing: error) }
            }
        }
    }

    /// Explicit API authorization for clients that are ready to commit. The
    /// graphical client only creates this session from its final password sheet.
    public func authorize(credentials: Credentials) async throws -> Int32 {
        if local { return getpid() }
        return try await runRPC { rpc in
            let process = try rpc.connection(credentials)
            let result = try process.request(method: "privilegedSession", timeout: 30) as? [String: Any]
            guard let pid = result?["pid"] as? Int32 ?? (result?["pid"] as? Int).map(Int32.init) else {
                throw InstallerError("The privileged session could not be verified.")
            }
            return pid
        }
    }

    public func authorizationStatus() async throws -> Int32 {
        if local { return getpid() }
        return try await runRPC { rpc in
            guard let privileged = rpc.privileged,
                  let result = try privileged.request(method: "privilegedSession", timeout: 30) as? [String: Any],
                  let pid = result["pid"] as? Int32 ?? (result["pid"] as? Int).map(Int32.init) else {
                throw InstallerError("Administrator authorization is required.")
            }
            return pid
        }
    }

    public func install(planID: String, credentials: Credentials) async throws {
        if local { try await engine.install(planID: planID, credentials: credentials); return }
        guard let plan = plans[planID] else { throw InstallerError("Review an installation plan first") }
        let payload = try json(plan)
        let sendablePayload = try JSONSerialization.data(withJSONObject: payload)
        try await runRPC { rpc in
            let fields = try JSONSerialization.jsonObject(with: sendablePayload)
            let process = try rpc.connection(credentials)
            _ = try process.request(method: "installReviewed", fields: ["reviewedPlan": fields], credentials: credentials)
        }
        plans = [:]
    }

    public func maintain(planID: String, credentials: Credentials) async throws {
        if local { try await engine.maintain(planID: planID, credentials: credentials); return }
        guard let plan = maintenance[planID] else { throw InstallerError("Review a maintenance plan first") }
        let payload = try json(plan)
        let sendablePayload = try JSONSerialization.data(withJSONObject: payload)
        try await runRPC { rpc in
            let fields = try JSONSerialization.jsonObject(with: sendablePayload)
            let process = try rpc.connection(credentials)
            _ = try process.request(method: "maintainReviewed", fields: ["reviewedMaintenance": fields], credentials: credentials)
        }
        maintenance = [:]
    }

    public func installReviewed(_ plan: InstallPlan, credentials: Credentials) async throws {
        try await engine.installReviewed(plan, credentials: credentials)
    }

    public func maintainReviewed(_ plan: MaintenancePlan, credentials: Credentials) async throws {
        try await engine.maintainReviewed(plan, credentials: credentials)
    }

    public func finalize(credentials: Credentials) async throws {
        if local { try await engine.finalize(credentials: credentials); return }
        try await runRPC { rpc in
            let process = try rpc.connection(credentials)
            _ = try process.request(method: "finalize", credentials: credentials)
        }
    }

    public func powerOff(restart: Bool) async throws {
        if local { try await engine.powerOff(restart: restart); return }
        try await runRPC { rpc in
            guard let privileged = rpc.privileged else { throw InstallerError("Restart or shut down from the Apple menu.") }
            _ = try privileged.request(method: restart ? "reboot" : "shutdown", timeout: 30)
        }
    }

    public func collectHandoffBundle(destination: URL, ipsw: URL?) async throws {
        try await engine.collectHandoffBundle(destination: destination, ipsw: ipsw)
    }

    public func rebuildFirmware(source: URL, destination: URL, boardID: String?) async throws {
        try await engine.rebuildFirmware(source: source, destination: destination, boardID: boardID)
    }

    private func json<T: Encodable>(_ value: T) throws -> Any {
        try JSONSerialization.jsonObject(with: JSONEncoder().encode(value))
    }
}

private final class PrivilegedProcess: @unchecked Sendable {
    private let process = Process(), input = Pipe(), output = Pipe(), errors = Pipe()
    private var buffer = Data(), diagnostic = Data()
    private var errorsEOF = false
    private var sawMutatingEvent = false
    private let events: EventSink

    var isAlive: Bool { process.isRunning }

    private static let mutatingSteps: Set<InstallStep> = [
        .resize, .createStub, .volumes, .stage2App, .systemVolume, .dataVolume,
        .preboot, .bootability, .restoreFirmware, .administrators, .recoveryVolume,
        .compressRecovery, .partition, .format, .systemImage, .systemFiles,
        .extras, .bootObject, .installerData, .reducedSecurity, .defaultBoot,
        .externalPreboot, .securityPolicy, .registerBoot, .finish, .uninstall, .repair
    ]

    init(configuration: EngineConfiguration, credentials: Credentials, events: @escaping EventSink) throws {
        self.events = events
        guard credentials.username == NSUserName() else {
            throw InstallerError("Use the administrator account currently logged in to macOS: \(NSUserName()).")
        }
        guard !credentials.password.isEmpty && !credentials.password.contains("\n") && !credentials.password.contains("\0") else {
            throw InstallerError("Enter your macOS administrator password.")
        }
        let executablePath = Bundle.main.executablePath.map { URL(fileURLWithPath: $0).standardizedFileURL.path }
            ?? URL(fileURLWithPath: CommandLine.arguments[0]).standardizedFileURL.path
        process.executableURL = URL(fileURLWithPath: "/usr/bin/sudo")
        var arguments = ["-S", "-k", "-p", "", "--", executablePath, "--api", "--resources", configuration.resourceDirectory.path]
        arguments.append(configuration.developer ? "--developer" : "--no-developer")
        if configuration.developerOptions.allowUnsupportedMacs { arguments.append("--allow-experimental-boards") }
        if configuration.bypassImageChecks { arguments.append("--bypass-image-checks") }
        arguments.append(configuration.developerOptions.keepDownloads ? "--keep-downloads" : "--discard-downloads")
        arguments += [
            "--image-channel", configuration.developerOptions.releaseChannel,
            "--catalog", configuration.catalogURL.absoluteString,
            "--repository", configuration.repositoryURL.absoluteString
        ]
        if let stage2 = configuration.stage2URL { arguments += ["--stage2", stage2.path] }
        process.arguments = arguments
        process.standardInput = input
        _ = fcntl(input.fileHandleForWriting.fileDescriptor, F_SETNOSIGPIPE, 1)
        process.standardOutput = output
        process.standardError = errors
        try process.run()
        do {
            try posixWriteAll(input.fileHandleForWriting.fileDescriptor, data: Data((credentials.password + "\n").utf8))
            let hello = try next(deadline: Date().addingTimeInterval(30))
            guard hello["type"] as? String == "hello" else {
                throw InstallerError("The privileged installer did not start correctly.")
            }
        } catch {
            shutdown(timeoutSeconds: 1.0)
            throw error
        }
    }

    private func shutdown(timeoutSeconds: TimeInterval) {
        try? input.fileHandleForWriting.close()
        try? output.fileHandleForReading.close()
        try? errors.fileHandleForReading.close()
        let pid = process.processIdentifier
        if process.isRunning {
            process.terminate()
            let deadline = Date().addingTimeInterval(timeoutSeconds)
            while process.isRunning && Date() < deadline {
                if pid > 0 {
                    var status: Int32 = 0
                    let reaped = waitpid(pid, &status, WNOHANG)
                    if reaped == pid || (reaped < 0 && errno == ECHILD) { break }
                }
                Thread.sleep(forTimeInterval: 0.01)
            }
        }
    }

    deinit {
        shutdown(timeoutSeconds: 0.5)
    }

    func request(method: String, fields: [String: Any] = [:], credentials: Credentials? = nil, timeout: TimeInterval? = nil) throws -> Any {
        sawMutatingEvent = false
        let id = UUID().uuidString
        var request = fields; request["id"] = id; request["method"] = method
        if let credentials { request["username"] = credentials.username; request["password"] = credentials.password }
        let payload = try JSONSerialization.data(withJSONObject: request) + Data([10])
        try posixWriteAll(input.fileHandleForWriting.fileDescriptor, data: payload)
        let deadline = timeout.map { Date().addingTimeInterval($0) }
        while true {
            let frame = try next(deadline: deadline)
            if frame["type"] as? String == "event", let name = frame["step"] as? String, let step = InstallStep(rawValue: name) {
                if Self.mutatingSteps.contains(step) { sawMutatingEvent = true }
                events(InstallEvent(step, fraction: frame["fraction"] as? Double, detail: frame["detail"] as? String, command: frame["command"] as? String, help: frame["help"] as? String, title: frame["title"] as? String))
                continue
            }
            guard frame["id"] as? String == id else { continue }
            if frame["type"] as? String == "error" {
                let mutated = (frame["didBeginMutation"] as? Bool) ?? sawMutatingEvent
                throw InstallerError(frame["message"] as? String ?? "The privileged installer failed.", didBeginMutation: mutated)
            }
            return frame["result"] ?? [:]
        }
    }

    private func next(deadline: Date? = nil) throws -> [String: Any] {
        let outFD = output.fileHandleForReading.fileDescriptor
        let errFD = errors.fileHandleForReading.fileDescriptor
        while true {
            if let end = buffer.firstIndex(of: 10) {
                let line = buffer.prefix(upTo: end); buffer.removeSubrange(...end)
                guard let frame = try JSONSerialization.jsonObject(with: line) as? [String: Any] else {
                    throw InstallerError("Invalid privileged installer response.", didBeginMutation: sawMutatingEvent)
                }
                return frame
            }
            var waitMs: Int32 = 100
            if let deadline {
                // Not Date() >= deadline: that operator is back-deployed and missing from macOS 27.2.
                let remaining = deadline.timeIntervalSinceNow
                if remaining <= 0 {
                    throw InstallerError("macOS authorization timed out. Try your administrator login again.", didBeginMutation: sawMutatingEvent)
                }
                waitMs = Int32(max(1, min(100, ceil(remaining * 1000))))
            }
            var outReady: Int32 = 0
            var errReady: Int32 = 0
            let pollResult = gravity_poll_fds(outFD, errorsEOF ? -1 : errFD, waitMs, &outReady, &errReady)
            if pollResult < 0 {
                throw InstallerError("Failed waiting for privileged installer response.", didBeginMutation: sawMutatingEvent)
            }
            if !errorsEOF && errReady != 0 {
                if let chunk = try posixRead(errFD, maxBytes: 4096) {
                    if chunk.isEmpty {
                        errorsEOF = true
                    } else {
                        diagnostic.append(chunk)
                        if diagnostic.count > 8192 { diagnostic = Data(diagnostic.suffix(8192)) }
                        let text = String(decoding: diagnostic, as: UTF8.self)
                        if text.contains("not in the sudoers") || text.contains("not allowed to execute") {
                            throw InstallerError("Your macOS account (\(NSUserName())) does not have administrator (sudo) privileges.")
                        }
                        if text.contains("Sorry, try again") {
                            throw InstallerError("Incorrect macOS administrator password for \(NSUserName()). Check your password and try again.")
                        }
                    }
                }
            }
            if outReady != 0 {
                if let data = try posixRead(outFD, maxBytes: 65536) {
                    if data.isEmpty {
                        throw InstallerError("The privileged installer session ended. " + String(decoding: diagnostic, as: UTF8.self), didBeginMutation: sawMutatingEvent)
                    }
                    buffer.append(data)
                    if buffer.count > 1_000_000 {
                        throw InstallerError("Privileged installer response exceeds its size limit.", didBeginMutation: sawMutatingEvent)
                    }
                }
            } else if !process.isRunning && (errorsEOF || errReady == 0) {
                throw InstallerError("The privileged installer session ended. " + String(decoding: diagnostic, as: UTF8.self), didBeginMutation: sawMutatingEvent)
            }
        }
    }
}

public struct APIRequest: Decodable, Sendable {
    public let id: String, method: String
    public let selection: InstallSelection?
    public let reviewedPlan: InstallPlan?
    public let reviewedMaintenance: MaintenancePlan?
    public let planID: String?, username: String?, password: String?, installationID: String?, operation: String?
}

public enum InstallerAPIServer {
    public static func encodeEvent(_ event: InstallEvent) -> [String: Any] {
        var result: [String: Any] = ["type": "event", "version": 1, "step": event.step.rawValue, "title": event.title, "help": event.help]
        if let fraction = event.fraction { result["fraction"] = fraction }
        if let detail = event.detail { result["detail"] = detail }
        if let command = event.command { result["command"] = command }
        return result
    }

    public static func encodeValue<T: Encodable>(_ value: T) throws -> Any {
        try JSONSerialization.jsonObject(with: JSONEncoder().encode(value))
    }

    public static func serve(session: InstallerSession, writeLine: @escaping @Sendable ([String: Any]) -> Void) async {
        writeLine(["type": "hello", "version": 1])
        var sessionCredentials: Credentials?
        defer { sessionCredentials = nil }

        let lines = AsyncStream<String> { continuation in
            DispatchQueue(label: "org.gravitylinux.installer.api-stdin").async {
                while let line = readLine() {
                    continuation.yield(line)
                }
                continuation.finish()
            }
        }

        for await line in lines {
            var id = ""
            do {
                let request = try JSONDecoder().decode(APIRequest.self, from: Data(line.utf8)); id = request.id
                func auth() throws -> Credentials {
                    if let user = request.username, let password = request.password {
                        sessionCredentials = Credentials(username: user, password: password)
                    }
                    guard let credentials = sessionCredentials else {
                        throw InstallerError("username and password are required on stdin")
                    }
                    return credentials
                }
                func planID() throws -> String {
                    guard let id = request.planID else { throw InstallerError("planID is required") }
                    return id
                }
                let result: Any
                switch request.method {
                case "authorize": result = ["pid": try await session.authorize(credentials: auth()), "authorized": true]
                case "privilegedSession": result = ["pid": try await session.authorizationStatus()]
                case "checkBoardSupport": result = try encodeValue(await session.checkBoardSupport())
                case "inspect": result = try encodeValue(await session.inspect())
                case "listSoftware": result = try encodeValue(await session.availableSoftware())
                case "plan":
                    guard let selection = request.selection else { throw InstallerError("selection is required") }
                    result = try encodeValue(await session.plan(selection))
                case "installReviewed":
                    guard let plan = request.reviewedPlan else { throw InstallerError("reviewedPlan is required") }
                    try await session.installReviewed(plan, credentials: auth())
                    result = ["status": "restartRequired"]
                case "maintainReviewed":
                    guard let plan = request.reviewedMaintenance else { throw InstallerError("reviewedMaintenance is required") }
                    try await session.maintainReviewed(plan, credentials: auth())
                    result = ["status": "done"]
                case "install":
                    try await session.install(planID: planID(), credentials: auth())
                    result = ["status": "restartRequired"]
                case "stage2Status": result = try encodeValue(await session.stage2Status())
                case "finalize":
                    try await session.finalize(credentials: auth())
                    result = ["status": "complete"]
                case "planMaintenance":
                    guard let installation = request.installationID, let operation = request.operation else {
                        throw InstallerError("installationID and operation are required")
                    }
                    result = try encodeValue(await session.planMaintenance(installationID: installation, operation: operation))
                case "maintain":
                    try await session.maintain(planID: planID(), credentials: auth())
                    result = ["status": "done"]
                case "shutdown":
                    try await session.powerOff(restart: false)
                    result = ["status": "done"]
                case "reboot":
                    try await session.powerOff(restart: true)
                    result = ["status": "done"]
                default:
                    throw InstallerError("Unknown API method")
                }
                writeLine(["type": "result", "version": 1, "id": id, "result": result])
                if ["install", "installReviewed", "maintain", "maintainReviewed", "finalize"].contains(request.method) {
                    sessionCredentials = nil
                }
            } catch {
                let mutated = (error as? InstallerError)?.didBeginMutation ?? false
                var response: [String: Any] = ["type": "error", "version": 1, "id": id, "message": error.localizedDescription, "didBeginMutation": mutated]
                if let issue = error as? BoardSupportError { response["boardSupport"] = try? encodeValue(issue) }
                writeLine(response)
            }
        }
    }
}
