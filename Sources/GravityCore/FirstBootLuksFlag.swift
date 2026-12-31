import Foundation

/// Writes or updates a 1024-byte GRUB environment block (`grubenv`) on the
/// FAT32 EFI System Partition so Gravity Linux triggers first-boot LUKS2
/// encryption on its initial boot without requiring ext4 or dm-crypt on macOS.
enum FirstBootLuksFlag {
    static let blockSize = 1024
    static let header = "# GRUB Environment Block\n"

    static func enableFirstBootEncryption(grubenvURL: URL) throws {
        var existing = ""
        if FileManager.default.fileExists(atPath: grubenvURL.path) {
            existing = try String(contentsOf: grubenvURL, encoding: .utf8)
        }

        var lines: [String] = []
        for rawLine in existing.split(separator: "\n", omittingEmptySubsequences: true) {
            let line = String(rawLine)
            if line.hasPrefix("#") || line.hasPrefix("gravity_encrypt_firstboot=") {
                continue
            }
            lines.append(line)
        }
        lines.append("gravity_encrypt_firstboot=1")

        let payload = header + lines.joined(separator: "\n") + "\n"
        guard let payloadData = payload.data(using: .utf8),
              payloadData.count <= blockSize else {
            throw NSError(domain: "GravityInstaller", code: 1, userInfo: [
                NSLocalizedDescriptionKey: "grubenv payload exceeds 1024 bytes"
            ])
        }

        var padded = Data(repeating: UInt8(ascii: "#"), count: blockSize)
        padded.replaceSubrange(0..<payloadData.count, with: payloadData)
        try padded.write(to: grubenvURL, options: .atomic)
    }
}
