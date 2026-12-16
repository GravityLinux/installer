// SPDX-License-Identifier: GPL-2.0-only
import Foundation

/// Reusable M5 / M5 Pro (Centauri N1) board firmware collector.
/// Collects the prepared Centauri FTAB (Wi-Fi + Bluetooth), optional laptop
/// trackpad firmware (`apple/tpmtfw-<board>.bin`), and optional ISP setfile.
/// Unlike M4 boards, Centauri systems do not use Broadcom radio firmware or
/// ASMedia kernelcache payloads.
struct M5Firmware: BoardFirmwareLoading {
    static let defaultFirmwareName = "apple/centauri/experimental-prepared.ftab"
    static let defaultVendorFTABPaths = [
        "Firmware/t2026macG1/Release/ftab.bin",
        "Firmware/t2026macG2/Release/ftab.bin",
        "Centauri/ftab.bin",
        "centauri-ftab.bin"
    ]
    static let archiveDirectoryName = "centauri"
    static let metadataName = "metadata.json"

    let board: String
    let trackpad: Bool
    var camera: ISPSetfile? = nil
    var firmwareName: String = M5Firmware.defaultFirmwareName
    var apPolicyRecord4: Data = CentauriAPPolicy.neutralRecord4
    var host = URL(fileURLWithPath: "/")
    var factory = URL(fileURLWithPath: RadioCalibration.factoryPath)
    var prebootRestoreOverride: URL? = nil

    private struct ArchiveMetadata: Codable {
        let version: Int
        let board: String
        let deviceClass: String
        let firmwareName: String
        let antennaSKU: String
        let apPolicy: CentauriAPPolicy.Properties
        let apPolicyRecord4Hex: String
        let vendorFTABSHA256: String
        let manifestName: String
        let manifestSHA256: String
        let factoryRecordName: String
        let factoryRecordSHA256: String
        let preparedSHA256: String
    }

    private func manifestFTABPaths(from restoreIdentity: [String: Any]) -> [String] {
        var paths: [String] = []
        for (_, value) in dict(restoreIdentity["Manifest"]).sorted(by: { $0.key < $1.key }) {
            let info = dict(dict(value)["Info"])
            let path = string(info["Path"])
            if info["IsFTAB"] as? Bool == true,
               info["IsLoadedByiBoot"] as? Bool != true,
               info["IsLoadedByiBootStage1"] as? Bool != true,
               path.hasSuffix(".bin"),
               !path.hasPrefix("/"),
               !path.split(separator: "/").contains(".."),
               !paths.contains(path) {
                paths.append(path)
            }
        }
        return paths
    }

    private func locateVendorFTAB(fud: URL?, restore: URL?, hostPrebootRestore: URL?,
                                  restoreIdentity: [String: Any]) throws -> Data {
        let relativePaths = manifestFTABPaths(from: restoreIdentity) + Self.defaultVendorFTABPaths
        let roots = [restore, fud, prebootRestoreOverride ?? hostPrebootRestore].compactMap { $0 }
        for root in roots {
            for relative in relativePaths {
                let candidate = root.appending(relative)
                if fm.fileExists(atPath: candidate.path) {
                    let attrs = try fm.attributesOfItem(atPath: candidate.path)
                    try require(int(attrs[.size]) <= CentauriFTAB.maxImageBytes, "Centauri vendor FTAB exceeds size limit")
                    let data = try Data(contentsOf: candidate)
                    _ = try CentauriFTAB.Directory.parse(data, layout: false)
                    return data
                }
            }
        }
        throw InstallerError("Missing Centauri vendor ftab.bin for \(board)")
    }

    private func locateSignedManifest(deviceClass: String, hostPrebootRestore: URL?) throws -> (name: String, data: Data) {
        let filename = "centauri.\(deviceClass).im4m"
        guard let preboot = prebootRestoreOverride ?? hostPrebootRestore else {
            throw InstallerError("Missing host Preboot restore directory for \(filename)")
        }
        for relative in ["centauri/\(filename)", filename] {
            let candidate = preboot.appending(relative)
            if fm.fileExists(atPath: candidate.path) {
                let attrs = try fm.attributesOfItem(atPath: candidate.path)
                try require((1...1_048_576).contains(int(attrs[.size])), "Invalid Centauri signed manifest size")
                return (filename, try Data(contentsOf: candidate))
            }
        }
        throw InstallerError("Missing personalized Centauri manifest \(filename) in Preboot")
    }

    private static func decodeHex4Bytes(_ hex: String) throws -> Data {
        try require(hex.count == 8 && hex.allSatisfy { "0123456789abcdef".contains($0) },
                    "Invalid saved Centauri AP policy record4 hex")
        var result = Data()
        for offset in stride(from: 0, to: 8, by: 2) {
            let start = hex.index(hex.startIndex, offsetBy: offset)
            let end = hex.index(start, offsetBy: 2)
            guard let byte = UInt8(hex[start..<end], radix: 16) else {
                throw InstallerError("Invalid saved Centauri AP policy record4 byte")
            }
            result.append(byte)
        }
        return result
    }

    func validateRecovery(_ context: FirmwareValidationContext, events: EventSink) throws {
        try require(context.hardware.productNumber == board, "Firmware validator does not match this board")
        if let camera { try ISPData(setfile: camera).validateSource(in: host) }
        if let fud = context.fud {
            _ = try Multitouch.files(fud, requireTrackpadFor: trackpad ? board : nil)
        } else if context.requireHostAndRestoreInputs {
            throw InstallerError("Missing \(board) FUD firmware inputs")
        }

        let effectivePreboot = prebootRestoreOverride ?? context.hostPrebootRestore
        let shouldValidateCentauri = context.requireHostAndRestoreInputs ||
            (context.deviceTree != nil && effectivePreboot != nil)
        if shouldValidateCentauri {
            guard let tree = context.deviceTree else {
                throw InstallerError("\(board) firmware validation requires the live device tree")
            }
            let sku = try CentauriNVRAM.antennaSKU(in: tree)
            let nvram = try CentauriNVRAM.makeAntennaNVRAM(sku: sku)
            let policyProps = try CentauriAPPolicy.extractProperties(in: tree)
            let apPolicy = try CentauriAPPolicy.makeAPPolicy(policyProps, record4: apPolicyRecord4)
            let factoryRecord = try CentauriCalibration.findFactoryRecord(in: factory)
            let calibration = try CentauriCalibration.extractCalibration(from: factoryRecord.data)
            let vendor = try locateVendorFTAB(fud: context.fud, restore: nil,
                                              hostPrebootRestore: effectivePreboot, restoreIdentity: [:])
            let manifest = try locateSignedManifest(deviceClass: context.hardware.deviceClass,
                                                    hostPrebootRestore: effectivePreboot)
            _ = try CentauriFTAB.prepareImage(vendor: vendor, manifest: manifest.data,
                                              nvram: nvram, calibration: calibration, apPolicy: apPolicy)
        }
    }

    func collect(_ context: FirmwareCollectionContext, into package: FirmwarePackage, events: EventSink) throws -> [FirmwareArchiveSource] {
        try require(context.hardware.productNumber == board, "Firmware collector does not match this board")
        events(InstallEvent(.boardFirmware))

        let sku = try CentauriNVRAM.antennaSKU(in: context.deviceTree)
        let nvram = try CentauriNVRAM.makeAntennaNVRAM(sku: sku)
        let policyProps = try CentauriAPPolicy.extractProperties(in: context.deviceTree)
        let apPolicy = try CentauriAPPolicy.makeAPPolicy(policyProps, record4: apPolicyRecord4)
        let factoryRecord = try CentauriCalibration.findFactoryRecord(in: factory)
        let calibration = try CentauriCalibration.extractCalibration(from: factoryRecord.data)
        let vendor = try locateVendorFTAB(fud: context.fud, restore: context.restore,
                                          hostPrebootRestore: context.hostPrebootRestore,
                                          restoreIdentity: context.restoreIdentity)
        let manifest = try locateSignedManifest(deviceClass: context.hardware.deviceClass,
                                                hostPrebootRestore: context.hostPrebootRestore)
        let prepared = try CentauriFTAB.prepareImage(vendor: vendor, manifest: manifest.data,
                                                     nvram: nvram, calibration: calibration, apPolicy: apPolicy)

        try package.add(FirmwareFile(name: firmwareName, data: prepared))
        try package.add(Multitouch.files(context.fud, requireTrackpadFor: trackpad ? board : nil))

        let saved = context.raw.appending(Self.archiveDirectoryName)
        try write(vendor, to: saved.appending("ftab.bin"))
        try write(manifest.data, to: saved.appending(manifest.name))
        try write(factoryRecord.data, to: saved.appending("factory/" + factoryRecord.url.lastPathComponent))
        let metadata = ArchiveMetadata(
            version: 1,
            board: board,
            deviceClass: context.hardware.deviceClass,
            firmwareName: firmwareName,
            antennaSKU: sku,
            apPolicy: policyProps,
            apPolicyRecord4Hex: apPolicyRecord4.hex,
            vendorFTABSHA256: vendor.sha256,
            manifestName: manifest.name,
            manifestSHA256: manifest.data.sha256,
            factoryRecordName: factoryRecord.url.lastPathComponent,
            factoryRecordSHA256: factoryRecord.data.sha256,
            preparedSHA256: prepared.sha256
        )
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.prettyPrinted, .sortedKeys]
        try write(encoder.encode(metadata), to: saved.appending(Self.metadataName))

        var additional = [FirmwareArchiveSource(source: saved, name: Self.archiveDirectoryName)]
        if let camera {
            additional += try ISPData(setfile: camera).collect(from: host, raw: context.raw, into: package)
        }
        return additional
    }

    func rebuild(_ context: FirmwareRebuildContext, into package: FirmwarePackage, events: EventSink) throws {
        if let hardware = context.hardware {
            try require(hardware.productNumber == board, "Saved firmware belongs to another board")
        }
        events(InstallEvent(.boardFirmware))

        let saved = context.raw.appending(Self.archiveDirectoryName)
        let metadata = try JSONDecoder().decode(ArchiveMetadata.self, from: Data(contentsOf: saved.appending(Self.metadataName)))
        try require(metadata.version == 1 && metadata.board == board && metadata.firmwareName == firmwareName,
                    "Saved Centauri metadata does not match this board")
        if let hardware = context.hardware {
            try require(metadata.deviceClass == hardware.deviceClass, "Saved Centauri manifest device class mismatch")
        }
        try require(metadata.manifestName == "centauri.\(metadata.deviceClass).im4m",
                    "Unexpected saved Centauri manifest name")
        try require(!metadata.factoryRecordName.contains("/") &&
                    metadata.factoryRecordName.hasPrefix("BWC3-"),
                    "Invalid saved Centauri factory record name")

        let vendor = try Data(contentsOf: saved.appending("ftab.bin"))
        try require(vendor.sha256 == metadata.vendorFTABSHA256, "Saved Centauri vendor FTAB checksum mismatch")
        let manifest = try Data(contentsOf: saved.appending(metadata.manifestName))
        try require(manifest.sha256 == metadata.manifestSHA256, "Saved Centauri manifest checksum mismatch")
        let factoryData = try Data(contentsOf: saved.appending("factory/" + metadata.factoryRecordName))
        try require(factoryData.sha256 == metadata.factoryRecordSHA256, "Saved Centauri factory calibration checksum mismatch")

        let nvram = try CentauriNVRAM.makeAntennaNVRAM(sku: metadata.antennaSKU)
        let calibration = try CentauriCalibration.extractCalibration(from: factoryData)
        let record4 = try Self.decodeHex4Bytes(metadata.apPolicyRecord4Hex)
        let apPolicy = try CentauriAPPolicy.makeAPPolicy(metadata.apPolicy, record4: record4)
        let prepared = try CentauriFTAB.prepareImage(vendor: vendor, manifest: manifest,
                                                     nvram: nvram, calibration: calibration, apPolicy: apPolicy)
        try require(prepared.sha256 == metadata.preparedSHA256, "Rebuilt Centauri prepared FTAB checksum mismatch")

        try package.add(FirmwareFile(name: firmwareName, data: prepared))
        try package.add(Multitouch.files(context.raw.appending("fud_firmware"), requireTrackpadFor: trackpad ? board : nil))
        if let camera {
            try ISPData(setfile: camera).rebuild(from: context.raw, into: package)
        }
    }
}
