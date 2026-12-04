// SPDX-License-Identifier: GPL-2.0-only
// Port of GravityLinux/installer air-j713, c2b67cd.
import Foundation

enum J713FirmwareCollectors {
    static let radio = BroadcomRadioFirmware(module: "garden", includeFallbacks: false)
    static let wifiAliases = radio.wifiAliases
    static let bluetoothNames = radio.bluetoothNames
    static func wifi(_ root: URL) throws -> [FirmwareFile] { try radio.wifi(root) }
    static func bluetooth(_ root: URL) throws -> [FirmwareFile] { try radio.bluetooth(root) }
}

struct J713Firmware: BoardFirmwareLoading {
    var loader: M4Firmware

    init(host: URL = URL(fileURLWithPath: "/"),
         camera: ISPSetfile? = J616cISPData.setfile.forBoard("j713")) {
        self.loader = M4Firmware(board: "j713", radio: J713FirmwareCollectors.radio,
                                 trackpad: true, camera: camera, host: host)
    }
    func validateRecovery(_ context: FirmwareValidationContext, events: EventSink) throws {
        try loader.validateRecovery(context, events: events)
    }
    func collect(_ context: FirmwareCollectionContext, into package: FirmwarePackage, events: EventSink) throws -> [FirmwareArchiveSource] {
        try loader.collect(context, into: package, events: events)
    }
    func rebuild(_ context: FirmwareRebuildContext, into package: FirmwarePackage, events: EventSink) throws {
        try loader.rebuild(context, into: package, events: events)
    }
}
