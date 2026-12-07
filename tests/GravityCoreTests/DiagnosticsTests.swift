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
