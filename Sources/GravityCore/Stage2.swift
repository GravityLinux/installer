// SPDX-License-Identifier: GPL-2.0-only
import Foundation

struct SavedPartition: Codable, Sendable {
    let uuid: String, type: String, bytes: Int64
    init(_ p: DiskPartition) { uuid = p.uuid; type = p.type; bytes = p.size }
}
struct Stage2Record: Codable, Sendable {
    let version: Int
    let vgid: String, prebootUUID: String, name: String
    let macOSPartitionUUID: String
    var partitions: [SavedPartition]
    var ready: Bool
    var complete: Bool
    var managedLayout = true
    var boardProfileID: String? = nil
    var hardware: HardwareIdentity? = nil
    var developerMode: Bool? = nil
    var administrator: String? = nil
    var administrators: [AdministratorAccount]? = nil

    private enum CodingKeys: String, CodingKey {
        case version, vgid, prebootUUID, name, macOSPartitionUUID, partitions, ready, complete, managedLayout, boardProfileID, hardware, developerMode, administrator, administrators
    }

    init(
        version: Int,
        vgid: String,
        prebootUUID: String,
        name: String,
        macOSPartitionUUID: String,
        partitions: [SavedPartition],
        ready: Bool,
        complete: Bool,
        managedLayout: Bool = true,
        boardProfileID: String? = nil,
        hardware: HardwareIdentity? = nil,
        developerMode: Bool? = nil,
        administrator: String? = nil,
        administrators: [AdministratorAccount]? = nil
    ) {
        self.version = version
        self.vgid = vgid
        self.prebootUUID = prebootUUID
        self.name = name
        self.macOSPartitionUUID = macOSPartitionUUID
        self.partitions = partitions
        self.ready = ready
        self.complete = complete
        self.managedLayout = managedLayout
        self.boardProfileID = boardProfileID
        self.hardware = hardware
        self.developerMode = developerMode
        self.administrator = administrator
        self.administrators = administrators
    }

    init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        version = try c.decode(Int.self, forKey: .version)
        vgid = try c.decode(String.self, forKey: .vgid)
        prebootUUID = try c.decode(String.self, forKey: .prebootUUID)
        name = try c.decode(String.self, forKey: .name)
        macOSPartitionUUID = try c.decode(String.self, forKey: .macOSPartitionUUID)
        partitions = try c.decode([SavedPartition].self, forKey: .partitions)
        ready = try c.decode(Bool.self, forKey: .ready)
        complete = try c.decode(Bool.self, forKey: .complete)
        managedLayout = try c.decodeIfPresent(Bool.self, forKey: .managedLayout) ?? true
        boardProfileID = try c.decodeIfPresent(String.self, forKey: .boardProfileID)
        hardware = try c.decodeIfPresent(HardwareIdentity.self, forKey: .hardware)
        developerMode = try c.decodeIfPresent(Bool.self, forKey: .developerMode)
        administrator = try c.decodeIfPresent(String.self, forKey: .administrator)
        administrators = try c.decodeIfPresent([AdministratorAccount].self, forKey: .administrators)
    }
}
enum Stage2BootArgs {
    static func existingBootArgs(in nvram: [String: Any]) -> String {
        let value: String
        if let bytes = nvram["boot-args"] as? Data {
            value = String(decoding: bytes.prefix { $0 != 0 }, as: UTF8.self)
        } else {
            value = string(nvram["boot-args"])
        }
        return value.trimmingCharacters(in: .whitespacesAndNewlines)
    }

    /// Returns the updated `boot-args` string with `-v` appended, or `nil` if
    /// `-v` is already present as a whitespace-delimited token.
    static func addingVerbose(to existing: String) -> String? {
        let trimmed = existing.trimmingCharacters(in: .whitespacesAndNewlines)
        let tokens = trimmed.split(whereSeparator: \.isWhitespace)
        if tokens.contains("-v") { return nil }
        return tokens.isEmpty ? "-v" : "\(trimmed) -v"
    }

    /// Ensures `-v` is present in NVRAM `boot-args` without modifying any other
    /// arguments or NVRAM variables. If reading NVRAM fails, leaves NVRAM untouched
    /// rather than risking clobbering existing `boot-args`.
    static func ensureVerbose(commands: CommandRunning) {
        guard let raw = try? commands.run("/usr/sbin/nvram", ["-xp"], input: nil),
              let nvram = try? plist(raw) else { return }
        guard let updated = addingVerbose(to: existingBootArgs(in: nvram)) else { return }
        _ = try? commands.run("/usr/sbin/nvram", ["boot-args=\(updated)"], input: nil)
    }
}

struct Stage2Context {
    let record: Stage2Record
    let configURL: URL
    let system: URL
    let board: BoardProfile
    let developerMode: Bool
    var resources: URL { configURL.deletingLastPathComponent() }
    init(_ config: URL, boards: BoardRegistry = .builtIn, developer: Bool = false) throws {
        configURL = config.standardizedFileURL
        record = try JSONDecoder().decode(Stage2Record.self, from: Data(contentsOf: configURL))
        developerMode = developer || record.developerMode == true
        board = try boards.savedProfile(id: record.boardProfileID, hardware: record.hardware, developer: developerMode)
        try require(record.version == 1 && UUID(uuidString: record.vgid) != nil && UUID(uuidString: record.prebootUUID) != nil, "Invalid stage2 volume identifiers")
        let resources = configURL.deletingLastPathComponent()
        try require(configURL.lastPathComponent == "stage2.json" && resources.lastPathComponent == "Resources" && resources.deletingLastPathComponent().lastPathComponent == "Contents", "Stage2 configuration must be inside the installed app bundle")
        system = configURL.deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()
        try require(fm.fileExists(atPath: resources.appending("boot.bin").path), "The installed boot object is missing; run Repair from macOS")
    }
    func status(commands: CommandRunning) throws -> String {
        String(decoding: try commands.run("/usr/bin/bputil", ["-d", "-v", record.vgid], input: nil), as: UTF8.self)
    }
    func ownerAccounts(commands: CommandRunning) -> [AdministratorAccount] {
        ownerAccountsWithSource(commands: commands).accounts
    }
    func ownerAccountsWithSource(commands: CommandRunning) -> (accounts: [AdministratorAccount], source: String) {
        if let saved = record.administrators, !saved.isEmpty { return (saved, "stage2.json") }
        let directPreboot = URL(fileURLWithPath: "/System/Volumes/Preboot/\(record.vgid)/var/db/AdminUserRecoveryInfo.plist")
        if let info = try? plist(directPreboot) {
            let parsed = MachineOwner.parseRecoveryInfo(info, volumeOwnerUUIDs: nil)
            if !parsed.isEmpty { return (parsed, "preboot-direct") }
        }
        if let raw = try? commands.run("/usr/sbin/diskutil", ["info", "-plist", record.prebootUUID], input: nil),
           let infoPlist = try? plist(raw) {
            let mountPoint = string(infoPlist["MountPoint"])
            if !mountPoint.isEmpty {
                let url = URL(fileURLWithPath: mountPoint).appending("\(record.vgid)/var/db/AdminUserRecoveryInfo.plist")
                if let info = try? plist(url) {
                    let parsed = MachineOwner.parseRecoveryInfo(info, volumeOwnerUUIDs: nil)
                    if !parsed.isEmpty { return (parsed, "preboot-mount") }
                }
            }
        }
        if let admin = record.administrator, !admin.isEmpty {
            return ([AdministratorAccount(username: admin)], "legacy-admin")
        }
        return ([], "none")
    }
    func defaultAdministrator(accounts: [AdministratorAccount]) -> String {
        let validOwners = accounts.filter(\.volumeOwner)
        if let saved = record.administrator, validOwners.contains(where: { $0.username == saved }) {
            return saved
        }
        return validOwners.first?.username ?? record.administrator ?? ""
    }
    func manualCommands(iscPrebootRoot: URL = URL(fileURLWithPath: "/System/Volumes/iSCPreboot")) -> [String] {
        var result: [String] = [
            ShellCommand.format("/usr/bin/bputil", ["-nc", "-v", record.vgid])
        ]
        let isc = iscPrebootRoot.appending(record.vgid)
        if fm.fileExists(atPath: isc.appending("boot").path) {
            result.append(ShellCommand.format("/usr/sbin/diskutil", ["mount", record.prebootUUID]))
            let prebootMount = "$(/usr/sbin/diskutil info \(ShellCommand.quote(record.prebootUUID)) | /usr/bin/awk -F': *' '/Mount Point:/{print $2; exit}')"
            result.append("/bin/cp -R \"\(prebootMount)/\(record.vgid)/var/.\" \(ShellCommand.quote(isc.appending("var").path + "/"))")
        }
        let kmutilArgs = board.boot.registration.arguments(bootObject: resources.appending("boot.bin"), system: system)
        result.append(ShellCommand.format("/usr/bin/kmutil", kmutilArgs))
        if developerMode {
            result.append(ShellCommand.format("/usr/sbin/nvram", ["boot-args=-v"]))
        }
        result.append(ShellCommand.format("/sbin/mount", ["-u", "-w", system.path]))
        let disabled = system.appending("System/Library/CoreServices/SystemVersion-disabled.plist")
        let enabled = system.appending("System/Library/CoreServices/SystemVersion.plist")
        if fm.fileExists(atPath: disabled.path) || !fm.fileExists(atPath: enabled.path) {
            result.append(ShellCommand.format("/bin/mv", ["-f", disabled.path, enabled.path]))
        }
        let media = system.appending(".IAPhysicalMedia")
        let disabledMedia = system.appending("IAPhysicalMedia-disabled.plist")
        if fm.fileExists(atPath: media.path) || !fm.fileExists(atPath: disabledMedia.path) {
            result.append(ShellCommand.format("/bin/mv", [media.path, disabledMedia.path]))
        }
        result.append("/sbin/reboot")
        return result
    }
    func validate(commands: CommandRunning) throws {
        try require(record.ready, "The first installation stage is incomplete; finalization cannot continue")
        let policy = try status(commands: commands)
        try require(policy.contains(": Paired"), "Start the recovery environment paired with \(record.name). Shut down and choose \(record.name) in startup options.")
        try require(MacSystem.environment(policy) == "one true recoveryOS", "Hold the power button continuously from power off until startup options appear. Finalization requires One True Recovery (1TR).")
    }
    func finalize(commands: CommandRunning, credentials: Credentials, events: @escaping EventSink, note: ((String, [(String, String)]) -> Void)? = nil) throws {
        let observed = ObservingCommands(base: commands, initialStep: .check1TR) { step, command in
            events(InstallEvent(step, command: command))
        }
        func beginStep(_ step: InstallStep) {
            observed.setStep(step)
            events(InstallEvent(step))
        }
        beginStep(.check1TR); try validate(commands: observed)
        let (accounts, source) = ownerAccountsWithSource(commands: observed)
        let validOwners = accounts.filter(\.volumeOwner).count
        note?("stage2-auth-preflight", [("source", source), ("records", "\(accounts.count)"), ("owners", "\(validOwners)")])
        try MachineOwner.validateCredentials(credentials, accounts: accounts, stage2: true)
        try InstallPreflight.validateISCPrebootFreeSpace()
        InstallPreflight.pruneInactiveBootObjects(prebootVolume: URL(fileURLWithPath: "/System/Volumes/Preboot"), vgid: record.vgid)
        beginStep(.securityPolicy)
        let bputilStart = Date()
        try observed.authenticated("/usr/bin/bputil", ["-nc", "-v", record.vgid], credentials: credentials)
        note?("stage2-bputil", [("result", "ok"), ("ms", "\(Int(Date().timeIntervalSince(bputilStart) * 1000))")])
        // Only mark mutation once bputil -nc succeeds; wrong administrator logins
        // rejected by bputil leave the startup policy unchanged.
        do {
            let isc = URL(fileURLWithPath: "/System/Volumes/iSCPreboot/\(record.vgid)")
            if fm.fileExists(atPath: isc.appending("boot").path) {
                beginStep(.externalPreboot)
                let disk = DiskManager(commands: observed); let preboot = try disk.mount(record.prebootUUID)
                let prebootVar = preboot.appending("\(record.vgid)/var")
                let iscVar = isc.appending("var")
                observed.record("/bin/cp", ["-R", prebootVar.path + "/.", iscVar.path + "/"])
                try copyMergingDirectory(prebootVar, iscVar)
            }
            beginStep(.registerBoot)
            let args = board.boot.registration.arguments(bootObject: resources.appending("boot.bin"), system: system)
            let kmutilStart = Date()
            try observed.authenticated("/usr/bin/kmutil", args, credentials: credentials)
            note?("stage2-kmutil", [("result", "ok"), ("ms", "\(Int(Date().timeIntervalSince(kmutilStart) * 1000))")])
            beginStep(.finish)
            if developerMode {
                Stage2BootArgs.ensureVerbose(commands: observed)
            }
            _ = try observed.run("/sbin/mount", ["-u", "-w", system.path], input: nil)
            // Restore SystemVersion.plist BEFORE removing .IAPhysicalMedia so a
            // failure between the two never leaves a stub missing both markers.
            let disabled = system.appending("System/Library/CoreServices/SystemVersion-disabled.plist")
            if fm.fileExists(atPath: disabled.path) {
                let enabled = system.appending("System/Library/CoreServices/SystemVersion.plist")
                observed.record("/bin/mv", ["-f", disabled.path, enabled.path])
                try copy(disabled, enabled); try fm.removeItem(at: disabled)
            }
            let media = system.appending(".IAPhysicalMedia")
            if fm.fileExists(atPath: media.path) {
                let disabledMedia = system.appending("IAPhysicalMedia-disabled.plist")
                observed.record("/bin/mv", [media.path, disabledMedia.path])
                try copy(media, disabledMedia); try fm.removeItem(at: media)
            }
            var finished = record; finished.complete = true
            try write(JSONEncoder().encode(finished), to: configURL)
            events(InstallEvent(.complete, fraction: 1))
        } catch {
            throw InstallerError(error.localizedDescription, didBeginMutation: true)
        }
    }
}

/// Configures the embedded Recovery `Finish Installation.app` and `.IAPhysicalMedia`
/// for Apple Silicon 1TR handoff. macOS Recovery validates `.IAPhysicalMedia`'s
/// `ProductVersion` against the Mac's minimum supported macOS version and requires
/// the minimal `Info.plist` + `en.lproj/InfoPlist.strings` bundle metadata so
/// `Recovery Springboard` launches the `/bin/sh` wrapper (`stage2-launcher`).
/// The wrapper dismisses `Installer Progress` defensively, launches the native
/// SwiftUI installer when AMFI permits, and otherwise falls back cleanly to
/// Apple's `Terminal.app` with a pure-shell finalizer using only platform binaries.
enum Stage2Launcher {
    static let executableName = "stage2-launcher"
    static let fallbackScriptName = "step2-fallback.sh"

    static func physicalMediaPlist(systemVersion: [String: Any]) -> [String: Any] {
        let productVersion = string(systemVersion["ProductVersion"])
        let productBuildVersion = string(systemVersion["ProductBuildVersion"])
        return [
            "AppName": "Finish Installation.app",
            "ProductBuildVersion": productBuildVersion.isEmpty ? "25G83" : productBuildVersion,
            "ProductVersion": productVersion.isEmpty ? "26.6.2" : productVersion
        ]
    }

    static func refreshPhysicalMedia(systemVolume: URL) throws {
        let core = systemVolume.appending("System/Library/CoreServices")
        let enabledVersion = core.appending("SystemVersion.plist")
        let disabledVersion = core.appending("SystemVersion-disabled.plist")
        let versionURL = fm.fileExists(atPath: enabledVersion.path) ? enabledVersion : disabledVersion
        guard fm.fileExists(atPath: versionURL.path) else { return }
        let sysver = try plist(versionURL)
        let updated = physicalMediaPlist(systemVersion: sysver)
        let activeMedia = systemVolume.appending(".IAPhysicalMedia")
        let disabledMedia = systemVolume.appending("IAPhysicalMedia-disabled.plist")
        if fm.fileExists(atPath: activeMedia.path) {
            try writePlist(updated, activeMedia)
        } else if fm.fileExists(atPath: disabledMedia.path) {
            try writePlist(updated, disabledMedia)
        } else {
            try writePlist(updated, activeMedia)
        }
    }

    static func configure(app: URL, record: Stage2Record, board: BoardProfile) throws {
        let macosDir = app.appending("Contents/MacOS")
        let resourcesDir = app.appending("Contents/Resources")
        let launcherURL = macosDir.appending(executableName)
        let fallbackURL = resourcesDir.appending(fallbackScriptName)

        let launcherScript = """
        #!/bin/sh
        # SPDX-License-Identifier: GPL-2.0-only
        set -u
        dir="$(cd "$(dirname "$0")" && pwd)"
        res="$(cd "$dir/../Resources" && pwd)"
        env_name="$(/usr/sbin/sysctl -n hw.osenvironment 2>/dev/null || true)"
        if [ "$env_name" = "recoveryos" ]; then
            log="/var/log/gravity-stage2-launch.log"
            {
                echo "=== Gravity Stage 2 launch $(/bin/date -u) ==="
                echo "env=$env_name trustcache=$(/usr/sbin/sysctl -n security.mac.amfi.exec_requires_trustcache 2>/dev/null || echo unknown)"
            } >>"$log" 2>/dev/null || true
            # Defensively dismiss Installer Progress if Recovery skipped Springboard.
            /bin/launchctl stop com.apple.InstallerProgress >/dev/null 2>&1 || true
            /usr/bin/killall "Installer Progress" launchprogresswindow >/dev/null 2>&1 || true
            rc=0
            "$dir/gravity-installer" --version >/dev/null 2>&1 || rc=$?
            if [ "$rc" -eq 0 ]; then
                echo "Launching native gravity-installer GUI" >>"$log" 2>/dev/null || true
                exec "$dir/gravity-installer"
            fi
            echo "Native gravity-installer blocked or failed (rc=$rc); falling back to Terminal" >>"$log" 2>/dev/null || true
            exec /System/Applications/Utilities/Terminal.app/Contents/MacOS/Terminal "$res/\(fallbackScriptName)"
        fi
        exec "$dir/gravity-installer" "$@"
        """
        try write(Data(launcherScript.utf8), to: launcherURL)
        try fm.setAttributes([.posixPermissions: 0o755], ofItemAtPath: launcherURL.path)

        let reg = board.boot.registration
        let ownerHint = record.administrators.map { accounts in
            let valid = accounts.filter(\.volumeOwner)
            return valid.isEmpty ? "" : MachineOwner.formatList(valid)
        } ?? (record.administrator ?? "")
        let ownerHintLine = ownerHint.isEmpty ? "" : "\n        echo \"Use your Mac owner (Volume Owner) short username: \(ownerHint.replacingOccurrences(of: "\"", with: ""))\""
        let kmutilFallbackCommand = reg.raw
            ? "/usr/bin/kmutil configure-boot -c \"$res/boot.bin\" --raw --entry-point \"\(reg.entryPoint)\" --lowest-virtual-address \"\(reg.lowestVirtualAddress)\" -v \"$system_dir\""
            : "/usr/bin/kmutil configure-boot -c \"$res/boot.bin\" -v \"$system_dir\""
        let fallbackScript = """
        #!/bin/sh
        # SPDX-License-Identifier: GPL-2.0-only
        set -e

        VGID="\(record.vgid)"
        PREBOOT_UUID="\(record.prebootUUID)"
        DEVELOPER_MODE="\(record.developerMode == true ? "1" : "0")"

        res="$(cd "$(dirname "$0")" && pwd)"
        system_dir="$(cd "$res/../../.." && pwd)"
        os_name="$(basename "$system_dir")"

        printf '\\033[2J\\033[H'
        echo "Gravity Linux installer (stage 2)"
        echo
        echo "Volume: $os_name ($VGID)"
        echo

        /usr/bin/bputil -d -v "$VGID" >/tmp/gravity-bp.txt

        if ! /usr/bin/grep -q ': Paired' /tmp/gravity-bp.txt; then
            echo "This Mac did not start up in the recovery environment paired with $os_name."
            echo "Press Enter to select $os_name as the default startup volume and shut down."
            read _
            while ! /usr/sbin/bless --setBoot --mount "$system_dir"; do
                echo "bless failed. Check your password and press Enter to try again."
                read _
            done
            echo "Shutting down. Wait 20 seconds, then hold the power button until Startup Options appears and choose $os_name."
            echo "Press Enter to shut down."
            read _
            /sbin/shutdown -h now
            exit 1
        fi

        if ! /usr/bin/grep -q 'one true recoveryOS' /tmp/gravity-bp.txt; then
            echo "Finalization requires One True Recovery (1TR)."
            echo "Shut down, wait 20 seconds, then press and hold the power button continuously until Startup Options appears."
            echo "Press Enter to shut down."
            read _
            /sbin/shutdown -h now
            exit 1
        fi

        echo "You will be prompted for your macOS administrator credentials twice."\(ownerHintLine)
        echo "Press Enter to continue."
        read _

        while ! /usr/bin/bputil -nc -v "$VGID"; do
            echo
            echo "bputil failed. Check your password and press Enter to try again."
            read _
        done

        isc_dir="/System/Volumes/iSCPreboot/$VGID"
        if [ -d "$isc_dir/boot" ]; then
            /usr/sbin/diskutil mount "$PREBOOT_UUID" >/dev/null 2>&1 || true
            preboot_mnt="$(/usr/sbin/diskutil info "$PREBOOT_UUID" | /usr/bin/awk -F': *' '/Mount Point:/{print $2; exit}')"
            if [ -n "$preboot_mnt" ] && [ -d "$preboot_mnt/$VGID/var" ]; then
                /bin/cp -Rn "$preboot_mnt/$VGID/var/." "$isc_dir/var/" 2>/dev/null || /bin/cp -R "$preboot_mnt/$VGID/var/." "$isc_dir/var/"
            fi
        fi

        echo
        while ! \(kmutilFallbackCommand); do
            echo
            echo "kmutil failed. Check your password and press Enter to try again."
            read _
        done

        echo
        echo "Wrapping up..."
        if [ "$DEVELOPER_MODE" = "1" ]; then
            nvram_status=0
            nvram_out="$(/usr/sbin/nvram boot-args 2>&1)" || nvram_status=$?
            if [ "$nvram_status" -eq 0 ]; then
                cur_args="${nvram_out#boot-args	}"
                cur_args="$(printf '%s' "$cur_args" | /usr/bin/tr -d '\\r\\n')"
                has_v=0
                for tok in $cur_args; do
                    if [ "$tok" = "-v" ]; then
                        has_v=1
                        break
                    fi
                done
                if [ "$has_v" -eq 0 ]; then
                    if [ -n "$cur_args" ]; then
                        /usr/sbin/nvram "boot-args=$cur_args -v" >/dev/null 2>&1 || true
                    else
                        /usr/sbin/nvram "boot-args=-v" >/dev/null 2>&1 || true
                    fi
                fi
            elif printf '%s' "$nvram_out" | /usr/bin/grep -q 'data was not found'; then
                /usr/sbin/nvram "boot-args=-v" >/dev/null 2>&1 || true
            fi
        fi
        /sbin/mount -u -w "$system_dir"
        if [ -e "$system_dir/System/Library/CoreServices/SystemVersion-disabled.plist" ]; then
            /bin/mv -f "$system_dir/System/Library/CoreServices/SystemVersion-disabled.plist" "$system_dir/System/Library/CoreServices/SystemVersion.plist"
        fi
        if [ -e "$system_dir/.IAPhysicalMedia" ]; then
            /bin/mv "$system_dir/.IAPhysicalMedia" "$system_dir/IAPhysicalMedia-disabled.plist"
        fi

        echo
        echo "Gravity Linux installation is complete! Press Enter to restart."
        read _
        /sbin/reboot
        """
        try write(Data(fallbackScript.utf8), to: fallbackURL)
        try fm.setAttributes([.posixPermissions: 0o755], ofItemAtPath: fallbackURL.path)

        let lprojDir = resourcesDir.appending("en.lproj")
        try mkdir(lprojDir)
        try write(Data("\"CFBundleDisplayName\" = \"Finish Installation\";\n".utf8), to: lprojDir.appending("InfoPlist.strings"))

        let infoURL = app.appending("Contents/Info.plist")
        let info: [String: Any] = [
            "CFBundleDisplayName": "Finish Installation",
            "CFBundleExecutable": executableName
        ]
        try writePlist(info, infoURL)
    }
}
