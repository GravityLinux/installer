// SPDX-License-Identifier: GPL-2.0-only
import Foundation
import IOKit.pwr_mgt
import IOKit.ps

final class PowerAssertion {
    private var id: IOPMAssertionID = 0
    init(reason: String = "Installing Gravity Linux") throws {
        let status = IOPMAssertionCreateWithName(
            kIOPMAssertionTypePreventUserIdleSystemSleep as CFString,
            IOPMAssertionLevel(kIOPMAssertionLevelOn),
            reason as CFString,
            &id
        )
        try require(status == kIOReturnSuccess && id != 0, "Could not prevent sleep during installation (IOKit error \(status))")
    }
    deinit { if id != 0 { IOPMAssertionRelease(id) } }
}

public struct PowerSourceStatus: Equatable, Sendable {
    public let onACPower: Bool
    public let hasInternalBattery: Bool
    public let batteryPercent: Int?
    public static let minimumBatteryPercent = 20

    public init(onACPower: Bool, hasInternalBattery: Bool, batteryPercent: Int?) {
        self.onACPower = onACPower
        self.hasInternalBattery = hasInternalBattery
        self.batteryPercent = batteryPercent
    }

    public func validate() throws {
        if onACPower || !hasInternalBattery { return }
        let percent = batteryPercent ?? 0
        try require(percent >= Self.minimumBatteryPercent,
            "Battery charge is \(percent)%. Connect your Mac to AC power (or charge to at least \(Self.minimumBatteryPercent)%) before continuing.")
    }

    public static func current() -> PowerSourceStatus {
        guard let info = IOPSCopyPowerSourcesInfo()?.takeRetainedValue(),
              let sources = IOPSCopyPowerSourcesList(info)?.takeRetainedValue() as? [CFTypeRef] else {
            return PowerSourceStatus(onACPower: true, hasInternalBattery: false, batteryPercent: nil)
        }
        let providingAC = (IOPSGetProvidingPowerSourceType(info)?.takeRetainedValue() as? String) == kIOPSACPowerValue
        var hasBattery = false
        var onAC = providingAC
        var minPercent: Int?
        for source in sources {
            guard let desc = IOPSGetPowerSourceDescription(info, source)?.takeUnretainedValue() as? [String: Any] else { continue }
            guard (desc[kIOPSTypeKey] as? String) == kIOPSInternalBatteryType else { continue }
            if (desc[kIOPSIsPresentKey] as? Bool) == false { continue }
            hasBattery = true
            if (desc[kIOPSPowerSourceStateKey] as? String) == kIOPSACPowerValue { onAC = true }
            if let current = desc[kIOPSCurrentCapacityKey] as? Int,
               let maximum = desc[kIOPSMaxCapacityKey] as? Int, maximum > 0 {
                let pct = min(100, max(0, (current * 100) / maximum))
                minPercent = minPercent.map { min($0, pct) } ?? pct
            }
        }
        return PowerSourceStatus(onACPower: hasBattery ? onAC : true, hasInternalBattery: hasBattery, batteryPercent: minPercent)
    }
}
