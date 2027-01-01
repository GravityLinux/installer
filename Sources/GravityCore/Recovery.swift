// SPDX-License-Identifier: GPL-2.0-only
import Foundation
import Compression
import CryptoKit
import CInstallerSupport

final class MountedRecovery {
    let temporary: TemporaryDirectory
    let commands: CommandRunning
    var url: URL { temporary.url }
    init(image: URL, commands: CommandRunning) throws {
        self.commands = commands; temporary = try TemporaryDirectory(prefix: "gravity-mount")
        TemporaryDirectoryRegistry.registerMount(url.path)
        do {
            _ = try commands.run("/usr/bin/hdiutil", ["attach", "-readonly", "-nobrowse", "-mountpoint", url.path, image.path], input: nil)
        } catch {
            TemporaryDirectoryRegistry.unregisterMount(url.path)
            throw error
        }
    }
    func detach() throws {
        if !detached {
            var lastError: Error?
            for attempt in 0..<3 {
                do {
                    _ = try commands.run("/usr/bin/hdiutil", ["detach", url.path], input: nil)
                    lastError = nil
                    break
                } catch {
                    lastError = error
                    if attempt < 2 { Thread.sleep(forTimeInterval: 0.5) }
                }
            }
            if lastError != nil {
                _ = try commands.run("/usr/bin/hdiutil", ["detach", "-force", url.path], input: nil)
            }
            TemporaryDirectoryRegistry.unregisterMount(url.path)
            detached = true
        }
    }
    private var detached = false
    deinit {
        if !detached {
            if (try? commands.run("/usr/bin/hdiutil", ["detach", url.path], input: nil)) == nil {
                _ = try? commands.run("/usr/bin/hdiutil", ["detach", "-force", url.path], input: nil)
            }
            TemporaryDirectoryRegistry.unregisterMount(url.path)
        }
    }
}
extension RestoreProfile {
    var temporaryWorkingSpaceBytes: Int64 {
        switch encoding {
        case .aea: return 5 * 1024 * 1024 * 1024
        case .dmg: return 3 * 1024 * 1024 * 1024
        }
    }
}
final class RecoveryImage {
    let temporary: TemporaryDirectory
    let url: URL
    let crc: UInt32
    let size: Int64
    init(archive: ZIPArchive, member: String, profile: RestoreProfile, commands: CommandRunning,
         validateFirmware: (URL) throws -> Void, events: @escaping EventSink) throws {
        try require(member == profile.member, "Unqualified recovery image: \(profile.version): \(member)")
        let required = profile.temporaryWorkingSpaceBytes
        try InstallPreflight.validateTemporaryFreeSpace(requiredBytes: required)
        temporary = try TemporaryDirectory(prefix: "gravity-recovery"); url = temporary.url.appending("BaseSystem.dmg")
        events(InstallEvent(.validateRecovery))
        switch profile.encoding {
        case let .aea(encryptedSHA256, releaseKey):
            let encrypted = temporary.url.appending("BaseSystem.dmg.aea"), key = temporary.url.appending("aea.key")
            try archive.extract(member, to: encrypted) { events(InstallEvent(.validateRecovery, fraction: $0)) }
            try require(try checksums(encrypted).sha256 == encryptedSHA256, "AEA recovery SHA-256 mismatch")
            try write(Data(releaseKey.utf8), to: key); try fm.setAttributes([.posixPermissions: 0o600], ofItemAtPath: key.path)
            events(InstallEvent(.decodeRecovery))
            _ = try commands.run("/usr/bin/aea", ["decrypt", "-i", encrypted.path, "-o", url.path, "-key", key.path], input: nil)
            try fm.removeItem(at: encrypted); try fm.removeItem(at: key)
        case .dmg:
            try archive.extract(member, to: url) { events(InstallEvent(.validateRecovery, fraction: $0)) }
        }
        events(InstallEvent(.verifyRecovery))
        let sums = try checksums(url); crc = sums.crc; size = sums.size
        try require(sums.sha256 == profile.decodedSHA256, "Decoded recovery DMG SHA-256 mismatch")
        _ = try commands.run("/usr/bin/hdiutil", ["verify", url.path], input: nil)
        let mount = try MountedRecovery(image: url, commands: commands)
        let sysver = try plist(mount.url.appending("System/Library/CoreServices/SystemVersion.plist"))
        try require(string(sysver["ProductVersion"]) == profile.version, "Unexpected recovery version")
        try validateFirmware(mount.url)
        try mount.detach()
    }
}

enum APFSCompression {
    private static func operation<T>(_ name: String, _ action: () throws -> T) throws -> T {
        do { return try action() }
        catch { throw InstallerError("APFS recovery compression, \(name): \(error)") }
    }
    static func compress(source: URL, destination: URL, crc: UInt32, events: @escaping EventSink) throws {
        let input = try FileHandle(forReadingFrom: source); defer { try? input.close() }
        let size = Int64(try input.seekToEnd()); try input.seek(toOffset: 0)
        try require(size > 0, "Empty recovery image")
        try mkdir(destination.deletingLastPathComponent()); fm.createFile(atPath: destination.path, contents: nil)
        let chunks = (size + 65535) / 65536; var position = UInt64((chunks + 1) * 4); var offsets: [UInt64] = []
        let fd = open(destination.path + "/..namedfork/rsrc", O_WRONLY | O_CREAT | O_TRUNC, 0o600)
        try require(fd >= 0, "Could not create the recovery resource fork (errno \(errno))")
        let resource = FileHandle(fileDescriptor: fd, closeOnDealloc: true)
        defer { try? resource.close() }
        try operation("writing the resource fork header") { try resource.write(contentsOf: Data(count: Int(position))) }
        var scratch = Data(count: compression_encode_scratch_buffer_size(COMPRESSION_LZFSE))
        for i in 0..<chunks {
            let data = try input.read(upToCount: 65536) ?? Data(); try require(!data.isEmpty, "Truncated recovery image")
            var compressed = Data(count: 131072)
            let n = scratch.withUnsafeMutableBytes { workspace in
                compressed.withUnsafeMutableBytes { output in data.withUnsafeBytes { input in
                    compression_encode_buffer(output.bindMemory(to: UInt8.self).baseAddress!, 131072, input.bindMemory(to: UInt8.self).baseAddress!, data.count, workspace.baseAddress, COMPRESSION_LZFSE)
                } }
            }
            try require(n > 0 && position + UInt64(n) <= UInt32.max, "Recovery resource fork compression failed")
            offsets.append(position); compressed.count = n
            try operation("writing compressed chunk \(i)") { try resource.write(contentsOf: compressed) }
            position += UInt64(n)
            events(InstallEvent(.compressRecovery, fraction: Double(i + 1) / Double(chunks)))
        }
        offsets.append(position)
        try operation("seeking to the resource fork table") { try resource.seek(toOffset: 0) }
        var table = Data(); for offset in offsets { table.appendLE(offset) }
        try operation("writing the resource fork table") { try resource.write(contentsOf: table) }
        try operation("synchronizing the resource fork") { try resource.synchronize() }
        try operation("closing the resource fork") { try resource.close() }
        let result = destination.path.withCString { gravity_set_compressed($0, UInt64(size)) }
        try require(result == 0, "Could not enable APFS compression (\(result))")
        try operation("verifying compressed readback") { try require(try checksums(destination).crc == crc, "Compressed recovery readback CRC mismatch") }
    }
}

public enum BootObject {
    private static let machoMagic64: UInt32 = 0xfeed_facf
    private static let machoPageSize = 0x4000
    private static let machoPreferredBase: UInt64 = 0xffff_fe00_0700_4000
    private static let machoRawEntry: UInt64 = 0x800
    private static let lcSegment64: UInt32 = 0x19
    private static let lcUUID: UInt32 = 0x1b
    private static let lcUnixThread: UInt32 = 0x5

    public static func isMachO(_ data: Data) -> Bool {
        data.count >= 32 && readLE32(data, at: 0) == machoMagic64
    }

    public static func chainloadTarget(in variables: [String]) -> (uuid: String, path: String)? {
        for entry in variables where entry.hasPrefix("chainload=") {
            let spec = String(entry.dropFirst("chainload=".count)).trimmingCharacters(in: .whitespacesAndNewlines)
            let parts = spec.split(separator: ";", maxSplits: 1, omittingEmptySubsequences: false)
            guard parts.count == 2 else { continue }
            let uuid = String(parts[0]).trimmingCharacters(in: .whitespacesAndNewlines)
            let path = String(parts[1]).trimmingCharacters(in: .whitespacesAndNewlines)
            guard UUID(uuidString: uuid) != nil,
                  !path.isEmpty,
                  !path.hasPrefix("/"),
                  !path.split(separator: "/").contains("..") else { continue }
            return (uuid, path)
        }
        return nil
    }

    /// Stage 2 images built with nosptm Mach-O / CTXR-D support (`v2.0`+) publish
    /// the `restricted-exec-pool` reserved-memory node; older Stage 2 images crash
    /// before display initialization when booted by a Mach-O Stage 1.
    public static func stage2SupportsMachO(_ data: Data) -> Bool {
        data.range(of: Data("restricted-exec-pool".utf8)) != nil
    }

    public static func build(_ data: Data, variables: [String], alignment: Int = 65536) throws -> Data {
        try require(variables.allSatisfy { $0.canBeConverted(to: .ascii) && !$0.contains("\n") && !$0.contains("\0") }, "Invalid Graviton variables")
        let trailer = Data((variables.map { $0 + "\n" }.joined()).utf8) + Data(count: 4)
        if isMachO(data) {
            return try rebuildMachO(data, appending: trailer)
        }
        var result = data + trailer
        try require(alignment > 0 && alignment <= 16 * 1024 * 1024 && alignment & (alignment - 1) == 0, "Invalid boot object alignment")
        result.pad(to: alignment); return result
    }

    private static func readLE32(_ data: Data, at offset: Int) -> UInt32 {
        var value: UInt32 = 0
        _ = withUnsafeMutableBytes(of: &value) { dst in
            data.copyBytes(to: dst, from: offset..<(offset + 4))
        }
        return UInt32(littleEndian: value)
    }

    private static func readLE64(_ data: Data, at offset: Int) -> UInt64 {
        var value: UInt64 = 0
        _ = withUnsafeMutableBytes(of: &value) { dst in
            data.copyBytes(to: dst, from: offset..<(offset + 8))
        }
        return UInt64(littleEndian: value)
    }

    private static func readFixedName(_ data: Data, at offset: Int) -> String {
        let slice = data[offset..<(offset + 16)]
        let end = slice.firstIndex(of: 0) ?? slice.endIndex
        return String(decoding: slice[slice.startIndex..<end], as: UTF8.self)
    }

    private static func fixedName(_ name: String) -> Data {
        var bytes = Data(name.utf8.prefix(16))
        if bytes.count < 16 { bytes.append(Data(count: 16 - bytes.count)) }
        return bytes
    }

    private static func appendLE32(_ data: inout Data, _ value: UInt32) {
        var le = value.littleEndian
        withUnsafeBytes(of: &le) { data.append(contentsOf: $0) }
    }

    private static func appendLE64(_ data: inout Data, _ value: UInt64) {
        var le = value.littleEndian
        withUnsafeBytes(of: &le) { data.append(contentsOf: $0) }
    }

    private static func machoSegment(name: String, vmOffset: UInt64, vmSize: UInt64, fileOffset: UInt64,
                                     fileSize: UInt64, protection: UInt32,
                                     sections: [(name: String, vmOffset: UInt64, size: UInt64, fileOffset: UInt32, flags: UInt32)] = []) -> Data {
        var sectBytes = Data()
        for sect in sections {
            sectBytes.append(fixedName(sect.name))
            sectBytes.append(fixedName(name))
            appendLE64(&sectBytes, machoPreferredBase + sect.vmOffset)
            appendLE64(&sectBytes, sect.size)
            appendLE32(&sectBytes, sect.fileOffset)
            appendLE32(&sectBytes, 14)
            appendLE32(&sectBytes, 0)
            appendLE32(&sectBytes, 0)
            appendLE32(&sectBytes, sect.flags)
            appendLE32(&sectBytes, 0)
            appendLE32(&sectBytes, 0)
            appendLE32(&sectBytes, 0)
        }
        var cmd = Data()
        appendLE32(&cmd, lcSegment64)
        appendLE32(&cmd, UInt32(72 + sectBytes.count))
        cmd.append(fixedName(name))
        appendLE64(&cmd, machoPreferredBase + vmOffset)
        appendLE64(&cmd, vmSize)
        appendLE64(&cmd, fileOffset)
        appendLE64(&cmd, fileSize)
        appendLE32(&cmd, protection)
        appendLE32(&cmd, protection)
        appendLE32(&cmd, UInt32(sections.count))
        appendLE32(&cmd, 0)
        cmd.append(sectBytes)
        return cmd
    }

    /// Re-wraps a nosptm Mach-O stage1 image with boot variables placed inside
    /// `__TEXT_EXEC`/`__text` (before `__exec_pool` and `__PRELINK_INFO`) so
    /// iBoot loads them into the executable region and updates `LC_UUID` / `_PrelinkKCID`.
    private static func rebuildMachO(_ data: Data, appending trailer: Data) throws -> Data {
        let ncmds = Int(readLE32(data, at: 16))
        let sizeofcmds = Int(readLE32(data, at: 20))
        try require(sizeofcmds >= 0 && 32 + sizeofcmds <= data.count, "Truncated Graviton Mach-O header")

        var cursor = 32
        var textExecVMSize: UInt64?
        var textOffset: Int?
        var textSize: Int?

        for _ in 0..<ncmds {
            try require(cursor + 8 <= 32 + sizeofcmds, "Truncated Graviton Mach-O load command")
            let cmd = readLE32(data, at: cursor)
            let cmdsize = Int(readLE32(data, at: cursor + 4))
            try require(cmdsize >= 8 && cursor + cmdsize <= 32 + sizeofcmds, "Invalid Graviton Mach-O load command size")
            if cmd == lcSegment64 && cmdsize >= 72 {
                let segname = readFixedName(data, at: cursor + 8)
                if segname == "__TEXT_EXEC" {
                    textExecVMSize = readLE64(data, at: cursor + 32)
                    let nsects = Int(readLE32(data, at: cursor + 64))
                    try require(72 + nsects * 80 <= cmdsize, "Truncated __TEXT_EXEC section table")
                    for i in 0..<nsects {
                        let s = cursor + 72 + i * 80
                        if readFixedName(data, at: s) == "__text" {
                            textSize = Int(readLE64(data, at: s + 40))
                            textOffset = Int(readLE32(data, at: s + 48))
                            break
                        }
                    }
                }
            }
            cursor += cmdsize
        }

        guard let origVMSize = textExecVMSize, let rawOffset = textOffset, let rawLen = textSize,
              rawOffset >= machoPageSize, rawLen >= Int(machoRawEntry) + 4, rawOffset + rawLen <= data.count else {
            throw InstallerError("Invalid Graviton Mach-O __TEXT_EXEC/__text layout")
        }

        let updatedRaw = data[rawOffset..<(rawOffset + rawLen)] + trailer
        let page = UInt64(machoPageSize)
        let rawSize = (UInt64(updatedRaw.count) + page - 1) & ~(page - 1)
        let textExecSize = (max(rawSize, origVMSize) + page - 1) & ~(page - 1)
        try require(textExecSize <= UInt64(UInt32.max) - 5 * page, "Graviton Mach-O image exceeds section offset limits")

        // iBoot locks CTXR-D over __TEXT_EXEC's file-backed bytes (ignoring S_ZEROFILL),
        // so __exec_pool must be file-backed zeros inside __TEXT_EXEC.
        let infoOffset = page + textExecSize
        let dataOffset = infoOffset + page
        let linkOffset = dataOffset + page

        let identity = Data(SHA256.hash(data: updatedRaw).prefix(16))
        let prelinkDict: [String: Any] = [
            "_PrelinkInfoDictionary": [Any](),
            "_PrelinkKCID": identity,
        ]
        var info = try PropertyListSerialization.data(fromPropertyList: prelinkDict, format: .xml, options: 0)
        info.append(0)
        try require(info.count <= machoPageSize, "Prelink information exceeds its reserved page")

        var textSections: [(name: String, vmOffset: UInt64, size: UInt64, fileOffset: UInt32, flags: UInt32)] = [
            ("__text", page, UInt64(updatedRaw.count), UInt32(page), 0x8000_0400),
        ]
        if textExecSize > rawSize {
            textSections.append(("__exec_pool", page + rawSize, textExecSize - rawSize, UInt32(page + rawSize), 0x8000_0400))
        }

        var uuidCmd = Data()
        appendLE32(&uuidCmd, lcUUID)
        appendLE32(&uuidCmd, 24)
        uuidCmd.append(identity)

        var threadCmd = Data()
        appendLE32(&threadCmd, lcUnixThread)
        appendLE32(&threadCmd, 288)
        appendLE32(&threadCmd, 6)
        appendLE32(&threadCmd, 68)
        for i in 0..<34 {
            let reg: UInt64 = switch i {
            case 16: machoPreferredBase + page
            case 32: machoPreferredBase + page + machoRawEntry
            default: 0
            }
            appendLE64(&threadCmd, reg)
        }

        let commands: [Data] = [
            machoSegment(name: "__TEXT", vmOffset: 0, vmSize: page, fileOffset: 0, fileSize: page, protection: 1),
            machoSegment(name: "__TEXT_EXEC", vmOffset: page, vmSize: textExecSize, fileOffset: page, fileSize: textExecSize, protection: 5, sections: textSections),
            machoSegment(name: "__PRELINK_INFO", vmOffset: infoOffset, vmSize: page, fileOffset: infoOffset, fileSize: page, protection: 3,
                         sections: [("__info", infoOffset, UInt64(info.count), UInt32(infoOffset), 0)]),
            machoSegment(name: "__DATA", vmOffset: dataOffset, vmSize: page, fileOffset: dataOffset, fileSize: page, protection: 3),
            machoSegment(name: "__LINKEDIT", vmOffset: linkOffset, vmSize: page, fileOffset: linkOffset, fileSize: page, protection: 1),
            uuidCmd,
            threadCmd,
        ]
        let commandBytes = commands.reduce(into: Data()) { $0.append($1) }
        var header = Data()
        appendLE32(&header, machoMagic64)
        appendLE32(&header, 0x0100_000c)
        appendLE32(&header, 0)
        appendLE32(&header, 2)
        appendLE32(&header, UInt32(commands.count))
        appendLE32(&header, UInt32(commandBytes.count))
        appendLE32(&header, 0)
        appendLE32(&header, 0)
        header.append(commandBytes)
        try require(header.count <= machoPageSize, "Graviton Mach-O header exceeds its reserved page")

        var image = Data(count: Int(linkOffset + page))
        image.replaceSubrange(0..<header.count, with: header)
        image.replaceSubrange(machoPageSize..<(machoPageSize + updatedRaw.count), with: updatedRaw)
        let infoOff = Int(infoOffset)
        image.replaceSubrange(infoOff..<(infoOff + info.count), with: info)
        return image
    }
    public static func variables(_ data: Data) throws -> [String] {
        guard let marker = data.range(of: Data("STACKBOT".utf8), options: .backwards) else {
            throw InstallerError("Could not read the installed Graviton variables")
        }
        var start = marker.upperBound
        // Accept both graviton_logo_256128 and legacy m1n1_logo_256128 for existing installs.
        for logoMagic in [Data("graviton_logo_256128".utf8), Data("m1n1_logo_256128".utf8)] {
            if data[start...].starts(with: logoMagic) {
                let logoSize = (256 * 256 + 128 * 128) * 4
                try require(data.count - start > logoMagic.count + logoSize, "Truncated Graviton boot logo or missing boot variables")
                start += logoMagic.count + logoSize
                break
            }
        }
        guard let end = data[start...].firstIndex(of: 0), let text = String(data: data.subdata(in: start..<end), encoding: .ascii) else {
            throw InstallerError("Could not read the installed Graviton variables")
        }
        return text.components(separatedBy: "\n").filter { !$0.isEmpty }
    }
}
