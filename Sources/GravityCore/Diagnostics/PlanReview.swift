// SPDX-License-Identifier: GPL-2.0-only
import Foundation

/// One field that differs between the plan a user reviewed and the plan the
/// privileged worker rebuilt just before committing.
public struct ReviewDifference: Equatable, Sendable {
    public let field: String
    public let reviewed: String
    public let current: String
}

/// Collects field-by-field differences between two values of the same type.
private struct ReviewComparison<Value> {
    let reviewed: Value, current: Value
    private(set) var differences: [ReviewDifference] = []

    init(_ reviewed: Value, _ current: Value) { self.reviewed = reviewed; self.current = current }

    mutating func check<T: Equatable>(_ field: String, _ value: (Value) -> T, describe: (T) -> String = { "\($0)" }) {
        let a = value(reviewed), b = value(current)
        if a != b { differences.append(ReviewDifference(field: field, reviewed: describe(a), current: describe(b))) }
    }
}

extension InstallPlan {
    /// Every reviewed field that changed. Fields that may drift without changing
    /// what the user approved, such as free space, are deliberately not compared.
    public func reviewDifferences(from current: InstallPlan) -> [ReviewDifference] {
        var c = ReviewComparison(self, current)
        c.check("selection.targetID", \.selection.targetID)
        c.check("selection.softwareID", \.selection.softwareID)
        c.check("selection.bytes", \.selection.bytes)
        c.check("selection.name", \.selection.name)
        c.check("target.id", \.target.id)
        c.check("target.kind", \.target.kind)
        c.check("target.name", \.target.name)
        c.check("target.totalBytes", \.target.totalBytes)
        c.check("target.unallocatedBytes", \.target.unallocatedBytes)
        c.check("software.id", \.software.id)
        c.check("software.name", \.software.name)
        c.check("software.minimumBytes", \.software.minimumBytes)
        c.check("software.recommendedBytes", \.software.recommendedBytes)
        c.check("software.developer", \.software.developer)
        c.check("software.mode", \.software.mode, describe: \.rawValue)
        c.check("software.kind", \.software.kind)
        c.check("software.presentation", \.software.presentation)
        c.check("macOSAfterBytes", \.macOSAfterBytes, describe: { $0.map(String.init) ?? "nil" })
        // Change summaries embed sizes formatted for the process locale, and the
        // privileged worker runs under sudo with a different locale than the app
        // (for example "245,1 GB" versus "245.1 GB"). Compare what the plan does,
        // not its wording: the kinds here plus the exact byte counts above.
        c.check("changes", { $0.structuredChanges.map(\.kind) }, describe: { $0.map(\.rawValue).joined(separator: ", ") })
        c.check("fingerprint", \.fingerprint, describe: DiagnosticFormat.short)
        c.check("policyFingerprint", \.policyFingerprint, describe: DiagnosticFormat.short)
        return c.differences
    }

    public func hasSameReview(as other: InstallPlan) -> Bool { reviewDifferences(from: other).isEmpty }
}

extension MaintenancePlan {
    public func reviewDifferences(from current: MaintenancePlan) -> [ReviewDifference] {
        var c = ReviewComparison(self, current)
        c.check("installationID", \.installationID)
        c.check("operation", \.operation, describe: \.rawValue)
        c.check("changes", \.changes, describe: { $0.joined(separator: " | ") })
        c.check("fingerprint", \.fingerprint, describe: DiagnosticFormat.short)
        return c.differences
    }

    public func hasSameReview(as other: MaintenancePlan) -> Bool { reviewDifferences(from: other).isEmpty }
}

extension Array where Element == ReviewDifference {
    /// A short, user-facing list of the changed fields.
    var fieldSummary: String { map(\.field).joined(separator: ", ") }
}
