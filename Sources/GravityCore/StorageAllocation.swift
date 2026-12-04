// SPDX-License-Identifier: GPL-2.0-only
import Foundation

public struct PartitionLayout: Codable, Equatable, Sendable {
    public let target: StorageTarget
    public let linuxBytes: Int64
    public let macOSBytes: Int64
    public let macOSUsedBytes: Int64
    public let macOSFreeBytes: Int64
    public let unusedBytes: Int64
    public let shrinkBytes: Int64

    public var diagramTotalBytes: Int64 { target.diagramTotalBytes }
    public var diagramTotalGB: Double { Double(diagramTotalBytes) / 1e9 }
    public var linuxGB: Double { Double(linuxBytes) / 1e9 }
    public var macOSGB: Double { Double(macOSBytes) / 1e9 }
    public var boundaryGB: Double { diagramTotalGB - linuxGB }
    public var maximumGB: Double { Double(target.maximumBytes) / 1e9 }

    public init(target: StorageTarget, requestedBytes: Int64) {
        self.target = target
        let clamped = target.boundedAllocation(requestedBytes)
        self.linuxBytes = clamped
        let shrink = target.shrinkBytes(for: clamped)
        self.shrinkBytes = shrink
        let macTotal = target.isResizable ? max(0, target.totalBytes - shrink) : 0
        self.macOSBytes = macTotal
        let used = target.isResizable ? max(0, target.totalBytes - target.freeBytes) : 0
        self.macOSUsedBytes = used
        self.macOSFreeBytes = max(0, macTotal - used)
        self.unusedBytes = target.unusedBytes(for: clamped)
    }

    public init(target: StorageTarget, sizeGB: Double) {
        self.init(target: target, requestedBytes: Int64((sizeGB * 1e9).rounded()))
    }

    public func isValid(requiredBytes: Int64) -> Bool {
        target.canAllocate(linuxBytes, minimumBytes: requiredBytes)
    }
}

public enum StorageAllocation {
    public static func defaultTarget(in inspection: Inspection, minimumBytes: Int64? = nil) -> StorageTarget? {
        let required = minimumBytes ?? inspection.minimumInstallBytes
        return inspection.targets.first(where: { $0.unavailableReason == nil && $0.maximumBytes >= alignDown(required) })
            ?? inspection.targets.first(where: { $0.unavailableReason == nil })
            ?? inspection.targets.first
    }

    public static func compatibleSoftware(_ software: [Software], for target: StorageTarget) -> [Software] {
        software.filter { target.canHost($0) }
    }

    public static func initialAllocationBytes(for target: StorageTarget?) -> Int64 {
        target?.unallocatedBytes ?? 0
    }

    public static func suggestedAllocationBytes(for target: StorageTarget, software: Software) -> Int64 {
        let suggested = target.unallocatedBytes > 0
            ? max(target.unallocatedBytes, software.minimumBytes)
            : max(120_000_000_000, software.recommendedBytes)
        return target.boundedAllocation(suggested)
    }

    public static func isValidAllocation(_ bytes: Int64, on target: StorageTarget?, requiredBytes: Int64) -> Bool {
        target?.canAllocate(bytes, minimumBytes: requiredBytes) == true
    }

    public static func hasInsufficientCapacity(on target: StorageTarget?, requiredBytes: Int64) -> Bool {
        target.map { !$0.canAllocate($0.maximumBytes, minimumBytes: requiredBytes) } ?? true
    }

    public static func clampedAllocationBytes(_ bytes: Int64, for target: StorageTarget?) -> Int64 {
        target?.boundedAllocation(bytes) ?? max(0, alignDown(bytes))
    }

    public static func allocationBytes(forBoundaryGB boundaryGB: Double, target: StorageTarget, snapToDisplayStep: Bool = false) -> Int64 {
        let totalGB = Double(target.diagramTotalBytes) / 1e9
        let requested = (totalGB - boundaryGB) * 1e9
        guard snapToDisplayStep else {
            return target.boundedAllocation(Int64(requested.rounded()))
        }
        let maxBytes = target.maximumBytes
        guard maxBytes > 0 else { return 0 }
        if maxBytes < 1_000_000_000 || target.diagramTotalBytes < 2_000_000_000 {
            let threshold = Double(maxBytes) * 0.02
            if requested <= threshold { return 0 }
            if requested >= Double(maxBytes) - threshold { return maxBytes }
            let step: Double = maxBytes >= 100_000_000 ? 10_000_000 : 1_048_576
            let snapped = (requested / step).rounded() * step
            return target.boundedAllocation(Int64(snapped.rounded()))
        }
        if requested <= 250_000_000 { return 0 }
        if requested >= Double(maxBytes) - 250_000_000 { return maxBytes }
        let snappedGB = (requested / 1e9).rounded()
        return target.boundedAllocation(Int64((snappedGB * 1e9).rounded()))
    }

    public static func steppedAllocationBytes(currentBytes: Int64, increase: Bool, target: StorageTarget) -> Int64 {
        let maxBytes = target.maximumBytes
        guard maxBytes > 0 else { return 0 }
        if maxBytes < 1_000_000_000 {
            let step = max(Int64(1_048_576), alignDown(maxBytes / 10))
            let next = currentBytes + (increase ? step : -step)
            return target.boundedAllocation(increase ? min(maxBytes, next) : max(0, next))
        }
        let currentGB = (Double(currentBytes) / 1e9).rounded()
        let nextGB = max(0, currentGB + (increase ? 1 : -1))
        var next = target.boundedAllocation(Int64((nextGB * 1e9).rounded()))
        if increase && next == currentBytes && currentBytes < maxBytes {
            next = maxBytes
        } else if !increase && next == currentBytes && currentBytes > 0 {
            next = target.boundedAllocation(max(0, currentBytes - 1_000_000_000))
        }
        return next
    }
}
