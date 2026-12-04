// SPDX-License-Identifier: GPL-2.0-only
import Foundation

/// Reusable collection mechanics. Hardware matches, radio module, trackpad
/// requirements and camera pins are selected only by a board's profile file.
struct M4Firmware: BoardFirmwareLoading {
    let board: String
    let radio: BroadcomRadioFirmware
    let trackpad: Bool
    var camera: ISPSetfile? = nil
    var collectFactoryCalibration = false
    var host = URL(fileURLWithPath: "/")
    var factory = URL(fileURLWithPath: RadioCalibration.factoryPath)

    func validateRecovery(_ context: FirmwareValidationContext, events: EventSink) throws {
        _ = try radio.wifi(J773gFirmwareCollectors.wifiSource(context.recovery))
        _ = try radio.bluetooth(context.recovery.appending("usr/share/firmware/bluetooth"))
        if let camera { try ISPData(setfile: camera).validateSource(in: host) }
        if collectFactoryCalibration {
            if let tree = context.deviceTree {
                for kind in RadioKind.allCases {
                    _ = try RadioCalibration.collect(kind, factory: factory, tree: tree, module: radio.module)
                }
            } else if context.requireHostAndRestoreInputs {
                throw InstallerError("\(board) firmware validation requires the live device tree")
            }
        }
        if let fud = context.fud {
            _ = try Multitouch.files(fud, requireTrackpadFor: trackpad ? board : nil)
        } else if context.requireHostAndRestoreInputs {
            throw InstallerError("Missing \(board) FUD firmware inputs")
        }
        if let kernel = context.kernel {
            _ = try J773gFirmwareCollectors.kernel(kernel)
        } else if context.requireHostAndRestoreInputs {
            throw InstallerError("Missing kernel cache for \(board) firmware extraction")
        }
    }
    func collect(_ context: FirmwareCollectionContext, into package: FirmwarePackage, events: EventSink) throws -> [FirmwareArchiveSource] {
        try require(context.hardware.productNumber == board, "Firmware collector does not match this board")
        let wifi = try J773gFirmwareCollectors.wifiSource(context.recovery)
        events(InstallEvent(.wifi, help: "Collecting \(radio.module) Wi-Fi firmware, signatures, regulatory data and antenna configurations for \(board)."))
        try package.add(radio.wifi(wifi))
        events(InstallEvent(.bluetooth, help: "Collecting \(radio.module) AMKOR and USI Bluetooth firmware and patch tables."))
        try package.add(radio.bluetooth(context.recovery.appending("usr/share/firmware/bluetooth")))
        if collectFactoryCalibration {
            events(InstallEvent(.calibration))
            for kind in RadioKind.allCases {
                if let calibration = try RadioCalibration.collect(kind, factory: factory, tree: context.deviceTree, module: radio.module) {
                    try calibration.writeRaw(to: context.raw); try package.add(calibration.file)
                }
            }
        }
        events(InstallEvent(.multitouch))
        try package.add(Multitouch.files(context.fud, requireTrackpadFor: trackpad ? board : nil))
        var additional: [FirmwareArchiveSource] = []
        if let camera {
            events(InstallEvent(.boardFirmware, help: "Extracting and verifying the \(board) ISP camera table from local macOS."))
            additional += try ISPData(setfile: camera).collect(from: host, raw: context.raw, into: package)
        }
        guard let kernel = context.kernel else { throw InstallerError("Missing kernel cache for \(board) firmware extraction") }
        events(InstallEvent(.kernel)); try package.add(J773gFirmwareCollectors.kernel(kernel))
        let apple = context.raw.appending("apple"); try mkdir(apple)
        return [FirmwareArchiveSource(source: context.recovery.appending("usr/share/firmware"), name: "firmware"),
                FirmwareArchiveSource(source: wifi, name: "apple_bcmwlan_firmware"),
                FirmwareArchiveSource(source: apple, name: "apple")] + additional
    }
    func rebuild(_ context: FirmwareRebuildContext, into package: FirmwarePackage, events: EventSink) throws {
        if let hardware = context.hardware { try require(hardware.productNumber == board, "Saved firmware belongs to another board") }
        let wifi = context.raw.appending("apple_bcmwlan_firmware")
        events(InstallEvent(.wifi)); try package.add(radio.wifi(fm.fileExists(atPath: wifi.path) ? wifi : context.raw.appending("firmware/wifi")))
        events(InstallEvent(.bluetooth)); try package.add(radio.bluetooth(context.raw.appending("firmware/bluetooth")))
        if collectFactoryCalibration {
            for kind in RadioKind.allCases {
                if let calibration = try RadioCalibration.fromArchive(kind, root: context.raw) { try package.add(calibration.file) }
            }
        }
        events(InstallEvent(.multitouch))
        try package.add(Multitouch.files(context.raw.appending("fud_firmware"), requireTrackpadFor: trackpad ? board : nil))
        if let camera { try ISPData(setfile: camera).rebuild(from: context.raw, into: package) }
        let kernels = try fm.contentsOfDirectory(at: context.installerData, includingPropertiesForKeys: nil)
            .filter { $0.lastPathComponent.hasPrefix("kernelcache") }
        try require(kernels.count == 1, "Missing or ambiguous saved kernel cache for \(board)")
        events(InstallEvent(.kernel)); try package.add(J773gFirmwareCollectors.kernel(kernels[0]))
    }
}
