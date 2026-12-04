// SPDX-License-Identifier: GPL-2.0-only
import Foundation

/// The BCM4388C2 data layout shared by the M4 radio modules. Board files
/// select the module; adding a board never adds a switch to this collector.
struct BroadcomRadioFirmware: Sendable {
    let module: String
    var includeFallbacks = true

    var wifiAliases: [String: String] {
        let input = "C-4388__s-C2/"
        var aliases: [String: String] = [:]
        // Emit both 4388c2 (Linux >= 7.3 bits/080-wifi rev 6) and 4388c0
        // (legacy compatibility). FirmwarePackage hardlinks identical payloads.
        for stepping in ["4388c0", "4388c2"] {
            let output = "brcm/brcmfmac\(stepping)-pcie.apple,\(module)"
            aliases[output + ".bin"] = input + module + ".trx"
            aliases[output + ".sig"] = input + module + ".sig"
            for sku in ["ID", "X0", "X2", "X3"] {
                for (ext, source) in [("bin", "trx"), ("clm_blob", "clmb"), ("txcap_blob", "txcb")] {
                    aliases[output + "-\(sku).\(ext)"] = input + "\(module)-\(sku).\(source)"
                }
                for vendor in ["a", "u"] {
                    aliases[output + "-WLMT-\(vendor)-4.9-\(sku).txt"] = input + "P-\(module)-\(sku)_M-WLMT_V-\(vendor)__m-4.9.txt"
                }
            }
            if includeFallbacks {
                for (ext, source) in [("clm_blob", "clmb"), ("txcap_blob", "txcb")] {
                    aliases[output + ".\(ext)"] = input + "\(module).\(source)"
                }
                for vendor in ["a", "u"] {
                    aliases[output + "-WLMT-\(vendor)-4.9.txt"] = input + "P-\(module)_M-WLMT_V-\(vendor)__m-4.9.txt"
                }
            }
        }
        return aliases
    }
    var bluetoothNames: Set<String> {
        Set(["a", "u"].flatMap { vendor in
            ["bin", "ptb"].map { "brcm/brcmbt4388c2-apple,\(module)-\(vendor).\($0)" }
        })
    }
    func wifi(_ root: URL) throws -> [FirmwareFile] {
        try wifiAliases.sorted { $0.key < $1.key }.map { name, path in
            var data = try Data(contentsOf: root.appending(path))
            try require(!data.isEmpty, "Empty \(module) Wi-Fi firmware: \(path)")
            if name.hasSuffix(".txt") {
                guard let text = String(data: data, encoding: .ascii) else { throw InstallerError("Invalid \(module) Wi-Fi NVRAM") }
                var result = ""
                for line in text.components(separatedBy: "\n") where !line.isEmpty {
                    guard let split = line.firstIndex(of: "=") else { throw InstallerError("Invalid \(module) NVRAM entry") }
                    result += line[..<split].trimmingCharacters(in: .whitespaces) + "=" + line[line.index(after: split)...] + "\n"
                }
                data = Data(result.utf8)
            }
            return FirmwareFile(name: name, data: data)
        }
    }
    func bluetooth(_ root: URL) throws -> [FirmwareFile] {
        var result: [String: Data] = [:]
        for url in try fm.contentsOfDirectory(at: root, includingPropertiesForKeys: nil).sorted(by: { $0.path < $1.path }) {
            guard ["bin", "ptb"].contains(url.pathExtension) else { continue }
            let name = url.deletingPathExtension().lastPathComponent
            if name.contains("_DEV") { continue }
            let parts = name.components(separatedBy: "_")
            guard parts.first?.lowercased() == "bcm4388c2", let index = parts.firstIndex(of: "PCIE") else { continue }
            var board = index + 1
            if board < parts.count && parts[board] == "macOS" { board += 1 }
            if board < parts.count && parts[board] == "Willamette" { board += 1 }
            guard board < parts.count, parts[board].replacingOccurrences(of: "ES2", with: "").lowercased() == module else { continue }
            let vendors = ["AMKOR", "MUR", "USI", "GEN"].filter { parts.contains($0) }
            guard vendors.count == 1, let vendor = ["AMKOR": "a", "USI": "u"][vendors[0]] else { continue }
            let destination = "brcm/brcmbt4388c2-apple,\(module)-\(vendor).\(url.pathExtension)"
            if result[destination] == nil {
                let data = try Data(contentsOf: url)
                try require(!data.isEmpty, "Empty \(module) Bluetooth firmware")
                result[destination] = data
            }
        }
        for name in bluetoothNames.sorted() { try require(result[name] != nil, "Missing Bluetooth firmware: \(name)") }
        return result.sorted { $0.key < $1.key }.map { FirmwareFile(name: $0.key, data: $0.value) }
    }
}
