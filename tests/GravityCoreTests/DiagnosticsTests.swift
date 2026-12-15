// SPDX-License-Identifier: GPL-2.0-only
import Foundation
import Testing
@testable import GravityCore

private func demoPlan() async throws -> (InstallerEngine, InstallPlan) {
    let engine = InstallerEngine(configuration: EngineConfiguration(resourceDirectory: URL(fileURLWithPath: "/unused"), demo: true))
    var info = try await engine.inspect(); info.software = try await engine.availableSoftware()
    let plan = try await engine.plan(InstallSelection(targetID: info.targets[0].id, softwareID: info.software[0].id, bytes: 120_000_000_000))
    return (engine, plan)
}

private func temporaryLog() -> URL {
    FileManager.default.temporaryDirectory.appendingPathComponent("gravity-diagnostics-\(UUID().uuidString)/installer.log")
}

@Test func reviewDifferencesNameEveryChangedFieldAndIgnoreFreeSpaceDrift() async throws {
    let (_, reviewed) = try await demoPlan()
    #expect(reviewed.reviewDifferences(from: reviewed).isEmpty)

    let t = reviewed.target
    let grown = StorageTarget(id: t.id, name: t.name, kind: t.kind, totalBytes: t.totalBytes + 4096,
        freeBytes: t.freeBytes - 1, maximumBytes: t.maximumBytes - 1)
    var current = InstallPlan(id: "fresh", selection: reviewed.selection, target: grown, software: reviewed.software,
        macOSAfterBytes: reviewed.macOSAfterBytes, changes: reviewed.changes, structuredChanges: reviewed.structuredChanges, fingerprint: "other-disk", policyFingerprint: reviewed.policyFingerprint)
    #expect(reviewed.reviewDifferences(from: current).map(\.field) == ["target.totalBytes", "fingerprint"])
    #expect(!reviewed.hasSameReview(as: current))

    let drifted = StorageTarget(id: t.id, name: t.name, kind: t.kind, totalBytes: t.totalBytes,
        freeBytes: t.freeBytes - 4096, maximumBytes: t.maximumBytes - 4096)
    current = InstallPlan(id: "fresh", selection: reviewed.selection, target: drifted, software: reviewed.software,
        macOSAfterBytes: reviewed.macOSAfterBytes, changes: reviewed.changes, structuredChanges: reviewed.structuredChanges, fingerprint: reviewed.fingerprint, policyFingerprint: reviewed.policyFingerprint)
    #expect(reviewed.hasSameReview(as: current))
}

/// Regression: the app and its sudo worker format sizes in different locales.
@Test func reviewIgnoresLocaleFormattingOfChangeSummaries() async throws {
    let (_, reviewed) = try await demoPlan()
    func rebuilt(_ structured: [PlanChange]) -> InstallPlan {
        InstallPlan(id: "worker", selection: reviewed.selection, target: reviewed.target, software: reviewed.software,
            macOSAfterBytes: reviewed.macOSAfterBytes, changes: structured.map(\.summary), structuredChanges: structured,
            fingerprint: reviewed.fingerprint, policyFingerprint: reviewed.policyFingerprint)
    }
    let otherLocale = reviewed.structuredChanges.map { PlanChange(kind: $0.kind, summary: $0.summary.replacingOccurrences(of: " GB", with: " Go")) }
    #expect(otherLocale.map(\.summary) != reviewed.changes)
    #expect(reviewed.hasSameReview(as: rebuilt(otherLocale)))

    let extraStep = reviewed.structuredChanges + [PlanChange(kind: .unallocatedGap, summary: "Leave space")]
    #expect(reviewed.reviewDifferences(from: rebuilt(extraStep)).map(\.field) == ["changes"])
}

@Test func maintenanceReviewDifferencesNameChangedFields() {
    let reviewed = MaintenancePlan(id: "a", installationID: "vg", operation: .repair, changes: ["Repair"], fingerprint: "disk")
    let current = MaintenancePlan(id: "b", installationID: "vg", operation: .upgrade, changes: ["Repair"], fingerprint: "disk2")
    #expect(reviewed.reviewDifferences(from: current).map(\.field) == ["operation", "fingerprint"])
    #expect(reviewed.hasSameReview(as: MaintenancePlan(id: "c", installationID: "vg", operation: .repair, changes: ["Repair"], fingerprint: "disk")))
}

@Test func rejectedReviewTellsTheUserWhatChanged() async throws {
    let (engine, reviewed) = try await demoPlan()
    var changed = reviewed; changed.fingerprint = "changed-after-review"
    do {
        try await engine.installReviewed(changed, credentials: Credentials(username: "demo", password: "demo"))
        Issue.record("A changed review must be rejected")
    } catch let error as InstallerError {
        #expect(error.message.contains("(fingerprint)"))
        #expect(error.message.hasSuffix("Review it again before installing."))
    }
}

@Test func diagnosticLogWritesSectionsAndCollapsesRepeats() throws {
    let url = temporaryLog()
    defer { try? FileManager.default.removeItem(at: url.deletingLastPathComponent()) }
    let log = DiagnosticLog(destination: url, role: "test", pid: 42)
    #expect(log.url == url)

    var section = DiagnosticSection("disk")
    section.add("internal disk", "disk0")
    section.row("partitions:")
    log.record(section, deduplicate: true)
    log.record(section, deduplicate: true)
    log.recordOnce("hardware") { DiagnosticSection("hardware") }
    log.recordOnce("hardware") { DiagnosticSection("hardware") }
    log.event(InstallEvent(.inspecting))
    log.event(InstallEvent(.inspecting))
    log.failure("first line\nsecond line")
    #expect(log.lastContext == InstallEvent(.inspecting).title)

    let text = try String(contentsOf: url, encoding: .utf8)
    #expect(text.contains("[pid 42 test] disk\n    internal disk : disk0\n    partitions:\n"))
    #expect(text.contains("disk: unchanged since the last check"))
    #expect(text.components(separatedBy: "] hardware").count == 2)
    #expect(text.components(separatedBy: "] step inspecting:").count == 2)
    #expect(text.contains("ERROR during step inspecting: first line second line"))
    let attributes = try FileManager.default.attributesOfItem(atPath: url.path)
    #expect((attributes[.posixPermissions] as? NSNumber)?.intValue == 0o600)
}

@Test func diagnosticLogDestinationRespectsDemoOverridesAndPrivilege() {
    var configuration = EngineConfiguration(resourceDirectory: URL(fileURLWithPath: "/unused"))
    #expect(DiagnosticLog.destination(for: configuration, effectiveUID: 501) == nil)
    #expect(DiagnosticLog.destination(for: configuration, effectiveUID: 0) == DiagnosticLog.privilegedLogURL)

    configuration.enableClientDiagnosticLog(effectiveUID: 501)
    #expect(configuration.diagnosticLogURL?.path.hasSuffix("Library/Logs/Gravity Installer/installer.log") == true)
    #expect(DiagnosticLog.destination(for: configuration, effectiveUID: 501) == configuration.diagnosticLogURL)

    var root = EngineConfiguration(resourceDirectory: URL(fileURLWithPath: "/unused"))
    root.enableClientDiagnosticLog(effectiveUID: 0)
    #expect(root.diagnosticLogURL == nil)

    configuration.demo = true
    #expect(DiagnosticLog.destination(for: configuration, effectiveUID: 0) == nil)
    #expect(DiagnosticLog(destination: nil).url == nil)
}

private final class CommandRecorder: @unchecked Sendable {
    private let lock = NSLock()
    private var items: [String] = []
    func append(_ value: String) { lock.lock(); items.append(value); lock.unlock() }
    var values: [String] { lock.lock(); defer { lock.unlock() }; return items }
}

private struct Stage2CommandSpy: CommandRunning {
    func run(_ executable: String, _ arguments: [String], input: Data?) throws -> Data {
        if executable == "/usr/bin/bputil" && arguments.first == "-d" {
            return Data("Current OS environment: one true recoveryOS\nVolume Group: Paired\n".utf8)
        }
        if executable == "/usr/sbin/nvram" && arguments == ["-xp"] {
            return try PropertyListSerialization.data(fromPropertyList: ["boot-args": "keepsyms=1"], format: .xml, options: 0)
        }
        return Data()
    }
    func authenticated(_ executable: String, _ arguments: [String], credentials: Credentials) throws {}
}

@Test func shellCommandFormattingAndStage2CommandLoggingWork() throws {
    #expect(ShellCommand.quote("") == "''")
    #expect(ShellCommand.quote("/usr/bin/bputil") == "/usr/bin/bputil")
    #expect(ShellCommand.quote("/Volumes/Gravity Linux") == "'/Volumes/Gravity Linux'")
    #expect(ShellCommand.quote("it's here") == "'it'\\''s here'")
    #expect(ShellCommand.format("/sbin/mount", ["-u", "-w", "/Volumes/Gravity Linux"]) == "/sbin/mount -u -w '/Volumes/Gravity Linux'")

    let root = FileManager.default.temporaryDirectory.appendingPathComponent("gravity-stage2-cmdlog-\(UUID().uuidString)")
    defer { try? FileManager.default.removeItem(at: root) }
    let systemDir = root.appendingPathComponent("Gravity Linux")
    let resources = systemDir.appendingPathComponent("Finish Installation.app/Contents/Resources")
    let coreServices = systemDir.appendingPathComponent("System/Library/CoreServices")
    try FileManager.default.createDirectory(at: resources, withIntermediateDirectories: true)
    try FileManager.default.createDirectory(at: coreServices, withIntermediateDirectories: true)
    try Data("boot".utf8).write(to: resources.appendingPathComponent("boot.bin"))
    try Data("sysver".utf8).write(to: coreServices.appendingPathComponent("SystemVersion-disabled.plist"))
    try Data("media".utf8).write(to: systemDir.appendingPathComponent(".IAPhysicalMedia"))

    let vgid = "11111111-2222-3333-4444-555555555555"
    let prebootUUID = "66666666-7777-8888-9999-AAAAAAAAAAAA"
    let stage2URL = resources.appendingPathComponent("stage2.json")
    let record: [String: Any] = [
        "version": 1,
        "vgid": vgid,
        "prebootUUID": prebootUUID,
        "name": "Gravity Linux",
        "macOSPartitionUUID": "macos-uuid",
        "partitions": [],
        "ready": true,
        "complete": false,
        "boardProfileID": "j773g",
        "developerMode": true,
        "administrator": "alice",
        "administrators": [
            ["username": "alice", "realName": "Alice Example", "uid": "AAAA", "volumeOwner": true]
        ]
    ]
    try JSONSerialization.data(withJSONObject: record).write(to: stage2URL)

    let context = try Stage2Context(stage2URL)
    let manual = context.manualCommands()
    #expect(manual.contains("/usr/bin/bputil -nc -v \(vgid)"))
    #expect(manual.contains { $0.hasPrefix("/usr/bin/kmutil configure-boot -c '") && $0.contains("Gravity Linux/Finish Installation.app/Contents/Resources/boot.bin'") })
    #expect(manual.contains("/usr/sbin/nvram boot-args=-v"))
    #expect(manual.contains { $0.hasPrefix("/sbin/mount -u -w '") && $0.hasSuffix("Gravity Linux'") })
    #expect(manual.contains { $0.hasPrefix("/bin/mv -f '") && $0.contains("SystemVersion-disabled.plist'") })
    #expect(manual.contains { $0.hasPrefix("/bin/mv '") && $0.contains(".IAPhysicalMedia'") })
    #expect(manual.last == "/sbin/reboot")

    // External Preboot copy resolves mount point dynamically via diskutil info and passes sh -n.
    let fakeISC = root.appendingPathComponent("fake-iSCPreboot")
    try FileManager.default.createDirectory(at: fakeISC.appendingPathComponent("\(vgid)/boot"), withIntermediateDirectories: true)
    let externalManual = context.manualCommands(iscPrebootRoot: fakeISC)
    #expect(externalManual.contains("/usr/sbin/diskutil mount \(prebootUUID)"))
    #expect(externalManual.contains { $0.hasPrefix("/bin/cp -R \"$(/usr/sbin/diskutil info \(prebootUUID) |") && $0.contains("/\(vgid)/var/.\"") })
    let syntaxCheck = Process()
    syntaxCheck.executableURL = URL(fileURLWithPath: "/bin/sh")
    syntaxCheck.arguments = ["-n", "-c", externalManual.joined(separator: "\n")]
    try syntaxCheck.run()
    syntaxCheck.waitUntilExit()
    #expect(syntaxCheck.terminationStatus == 0)

    let logURL = temporaryLog()
    defer { try? FileManager.default.removeItem(at: logURL.deletingLastPathComponent()) }
    let log = DiagnosticLog(destination: logURL, role: "stage2-test", pid: 77)
    let recorder = CommandRecorder()
    try context.finalize(
        commands: Stage2CommandSpy(),
        credentials: Credentials(username: "alice", password: "super-secret-password"),
        events: { event in
            log.event(event)
            if let command = event.command {
                recorder.append(command)
            }
        }
    )
    let emittedCommands = recorder.values

    #expect(emittedCommands.contains("/usr/bin/bputil -d -v \(vgid)"))
    #expect(emittedCommands.contains("/usr/bin/bputil -nc -v \(vgid)"))
    #expect(emittedCommands.contains { $0.hasPrefix("/usr/bin/kmutil configure-boot ") })
    #expect(emittedCommands.contains("/usr/sbin/nvram -xp"))
    #expect(emittedCommands.contains("/usr/sbin/nvram 'boot-args=keepsyms=1 -v'"))
    #expect(emittedCommands.contains { $0.hasPrefix("/sbin/mount -u -w ") })
    #expect(emittedCommands.contains { $0.hasPrefix("/bin/mv -f ") && $0.contains("SystemVersion-disabled.plist") })
    #expect(emittedCommands.contains { $0.hasPrefix("/bin/mv ") && $0.contains(".IAPhysicalMedia") })
    for cmd in emittedCommands {
        #expect(!cmd.contains("super-secret-password"))
        #expect(!cmd.contains("alice"))
    }

    let logText = try String(contentsOf: logURL, encoding: .utf8)
    #expect(logText.contains("cmd: /usr/bin/bputil -nc -v \(vgid)"))
    #expect(logText.contains("cmd: /usr/bin/kmutil configure-boot "))
    #expect(logText.contains("cmd: /usr/sbin/nvram 'boot-args=keepsyms=1 -v'"))
    #expect(!logText.contains("super-secret-password"))
    #expect(!logText.contains("alice"))

    // Verify Stage2Status decodes legacy JSON missing manualCommands and encodes command events.
    let legacyStatus = try JSONDecoder().decode(Stage2Status.self, from: Data(#"{"name":"Gravity Linux","ready":true,"in1TR":true,"paired":true,"complete":false}"#.utf8))
    #expect(legacyStatus.manualCommands.isEmpty)
    let encoded = InstallerAPIServer.encodeEvent(InstallEvent(.securityPolicy, command: "/usr/bin/bputil -nc -v \(vgid)"))
    #expect(encoded["command"] as? String == "/usr/bin/bputil -nc -v \(vgid)")
}
