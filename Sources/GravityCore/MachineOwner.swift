// SPDX-License-Identifier: GPL-2.0-only
import Foundation

/// Machine-owner (APFS Volume Owner / LocalPolicy owner) discovery and credential
/// validation shared between Stage 1 (macOS) and Stage 2 (1TR Recovery).
public enum MachineOwner {
    /// Parses `AdminUserRecoveryInfo.plist` into structured administrator accounts,
    /// excluding Apple's internal `_mbsetupuser` account.
    ///
    /// When `volumeOwnerUUIDs` (from `diskutil apfs listUsers <vol> -plist`) is
    /// provided, `volumeOwner` reflects whether the account's `GeneratedUID` is
    /// recorded as an APFS Volume Owner. When `volumeOwnerUUIDs` is `nil`
    /// (unavailable, e.g. on an unmounted stub or minimal fixture), `volumeOwner`
    /// falls back to `AuthenticationAuthority` SecureToken presence if that field
    /// exists, or `true` otherwise.
    public static func parseRecoveryInfo(
        _ plist: [String: Any],
        volumeOwnerUUIDs: Set<String>?
    ) -> [AdministratorAccount] {
        var accounts: [AdministratorAccount] = []
        for username in plist.keys.sorted() where username != "_mbsetupuser" {
            let entry = dict(plist[username])
            let realName = string(entry["RealName"]).trimmingCharacters(in: .whitespacesAndNewlines)
            let uid = string(entry["GeneratedUID"]).trimmingCharacters(in: .whitespacesAndNewlines)
            let isOwner: Bool
            if let volumeOwnerUUIDs {
                isOwner = !uid.isEmpty && volumeOwnerUUIDs.contains(uid.uppercased())
            } else if let authorities = entry["AuthenticationAuthority"] as? [String], !authorities.isEmpty {
                isOwner = authorities.contains { $0.localizedCaseInsensitiveContains("SecureToken") }
            } else {
                isOwner = true
            }
            accounts.append(AdministratorAccount(username: username, realName: realName, uid: uid, volumeOwner: isOwner))
        }
        return accounts
    }

    /// Parses `diskutil apfs listUsers <target> -plist`, returning the uppercase
    /// UUIDs of cryptographic users with `VolumeOwner == true`.
    /// Returns `nil` if the plist does not contain a `Users` array.
    public static func parseAPFSVolumeOwners(_ plist: [String: Any]) -> Set<String>? {
        guard let users = plist["Users"] as? [[String: Any]] else { return nil }
        var owners: Set<String> = []
        for user in users {
            guard user["VolumeOwner"] as? Bool == true else { continue }
            let uuid = string(user["APFSCryptoUserUUID"]).trimmingCharacters(in: .whitespacesAndNewlines)
            if !uuid.isEmpty { owners.insert(uuid.uppercased()) }
        }
        return owners
    }

    /// Queries APFS Volume Owner UUIDs for a device or mount point (read-only, no root needed).
    static func loadAPFSVolumeOwners(target: String, commands: CommandRunning) -> Set<String>? {
        guard !target.isEmpty,
              let data = try? commands.run("/usr/sbin/diskutil", ["apfs", "listUsers", target, "-plist"], input: nil),
              let parsed = try? plist(data) else { return nil }
        return parseAPFSVolumeOwners(parsed)
    }

    /// Formats accounts as `Full Name (shortname)` (or `shortname` when identical/empty).
    public static func formatList(_ accounts: [AdministratorAccount]) -> String {
        accounts.map(\.displayLabel).joined(separator: ", ")
    }

    /// Validates that the macOS volume has at least one Machine Owner (Volume Owner)
    /// and, when running inside macOS, that the active console session belongs to one.
    public static func validateSessionOwners(
        accounts: [AdministratorAccount],
        volumeOwnerUUIDs: Set<String>?,
        loginUser: String,
        bootMode: String
    ) throws {
        let validOwners = accounts.filter(\.volumeOwner)
        if accounts.isEmpty {
            if let volumeOwnerUUIDs, !volumeOwnerUUIDs.isEmpty {
                throw InstallerError(
                    "No Mac owner (Volume Owner) records were found in macOS Preboot, even though this volume has an APFS Volume Owner. Open Terminal in macOS, run `sudo diskutil apfs updatePreboot /`, then check this Mac again."
                )
            }
            if let volumeOwnerUUIDs, volumeOwnerUUIDs.isEmpty {
                throw InstallerError(
                    "This macOS volume has no Mac owner (Volume Owner) account configured. Apple requires a Volume Owner account to authorize Linux startup security changes. Repair or assign a Volume Owner in macOS before installing."
                )
            }
            throw InstallerError(
                "No Mac owner (Volume Owner) records found. Open Terminal in macOS, run `sudo diskutil apfs updatePreboot /`, then check this Mac again."
            )
        }
        if validOwners.isEmpty {
            if let volumeOwnerUUIDs, !volumeOwnerUUIDs.isEmpty {
                throw InstallerError(
                    "None of the administrator accounts in macOS Preboot (\(formatList(accounts))) are APFS Volume Owners. Open Terminal in macOS, run `sudo diskutil apfs updatePreboot /`, or sign in as a Mac owner (Volume Owner) account and try again."
                )
            }
            throw InstallerError(
                "None of the local administrator accounts (\(formatList(accounts))) are Mac owners (Volume Owners). Apple requires a Volume Owner to authorize startup security changes. Grant Volume Ownership to an administrator account in macOS before installing."
            )
        }
        if bootMode == "macOS" && !validOwners.contains(where: { $0.username == loginUser }) {
            if accounts.contains(where: { $0.username == loginUser }) {
                throw InstallerError(
                    "Your current macOS account ‘\(loginUser)’ is an administrator, but it is not a Mac owner (Volume Owner). Apple requires a Volume Owner account to authorize Linux startup changes. Log out and sign in as \(formatList(validOwners)), or grant ‘\(loginUser)’ Volume Ownership (SecureToken) from one of those accounts first."
                )
            }
            throw InstallerError(
                "Your current macOS account ‘\(loginUser)’ is not a Mac owner (Volume Owner). Log out of macOS and sign in as \(formatList(validOwners)), then run Gravity Installer again."
            )
        }
    }

    /// Validates user-entered credentials against known Machine Owner accounts before
    /// invoking `dscl`, `bputil`, or `kmutil`. Provides targeted recovery instructions
    /// for common mistakes (full name vs short username, wrong case, Apple ID email,
    /// non-owner administrator, blank password).
    public static func validateCredentials(
        _ credentials: Credentials,
        accounts: [AdministratorAccount],
        stage2: Bool
    ) throws {
        let rawUser = credentials.username
        let trimmedUser = rawUser.trimmingCharacters(in: .whitespacesAndNewlines)
        let validOwners = accounts.filter(\.volumeOwner)

        if trimmedUser.isEmpty {
            if let first = validOwners.first {
                throw InstallerError("Enter your macOS short username (for example, ‘\(first.username)’).")
            }
            throw InstallerError("Enter a valid macOS Mac owner (Volume Owner) username.")
        }
        if rawUser != trimmedUser {
            throw InstallerError("Remove extra spaces around the username ‘\(trimmedUser)’ and try again.")
        }
        if rawUser.contains("\n") || rawUser.contains("\0") || credentials.password.contains("\n") || credentials.password.contains("\0") {
            throw InstallerError("Invalid administrator credentials")
        }

        if !accounts.isEmpty {
            if validOwners.isEmpty {
                throw InstallerError(
                    "None of the accounts recorded for this installation (\(formatList(accounts))) are Mac owners (Volume Owners). Return to macOS, verify Volume Ownership, and run Repair from Gravity Installer."
                )
            }
            if !validOwners.contains(where: { $0.username == rawUser }) {
                if let nonOwner = accounts.first(where: { $0.username == rawUser && !$0.volumeOwner }) {
                    throw InstallerError(
                        "‘\(nonOwner.username)’ is a macOS administrator, but it is not a Mac owner (Volume Owner). Apple only lets Volume Owners authorize startup security changes. Use \(formatList(validOwners)) instead (or grant ‘\(nonOwner.username)’ Volume Ownership in macOS first)."
                    )
                }
                if let caseMatch = validOwners.first(where: { $0.username.caseInsensitiveCompare(rawUser) == .orderedSame }) {
                    throw InstallerError("macOS usernames are case-sensitive. Use ‘\(caseMatch.username)’ instead of ‘\(rawUser)’.")
                }
                if let nameMatch = validOwners.first(where: { !$0.realName.isEmpty && $0.realName.caseInsensitiveCompare(rawUser) == .orderedSame }) {
                    throw InstallerError("Use your macOS short username ‘\(nameMatch.username)’ instead of your full name ‘\(nameMatch.realName)’.")
                }
                if let nonOwnerMatch = accounts.first(where: {
                    !$0.volumeOwner && (
                        $0.username.caseInsensitiveCompare(rawUser) == .orderedSame ||
                        (!$0.realName.isEmpty && $0.realName.caseInsensitiveCompare(rawUser) == .orderedSame)
                    )
                }) {
                    throw InstallerError(
                        "‘\(nonOwnerMatch.displayLabel)’ is not a Mac owner (Volume Owner). Use \(formatList(validOwners)) instead."
                    )
                }
                if rawUser.contains("@") {
                    throw InstallerError(
                        "Enter your local macOS short username, not your Apple ID email. Valid Mac owner account(s): \(formatList(validOwners))."
                    )
                }
                let listPrompt = validOwners.count == 1 ? "this Mac owner account" : "one of these Mac owner accounts"
                let hint = stage2 ? " (the same account used in Stage 1)" : ""
                throw InstallerError(
                    "‘\(rawUser)’ is not a Mac owner (Volume Owner) account for this Mac. Enter the short username of \(listPrompt)\(hint): \(formatList(validOwners))."
                )
            }
        }

        if credentials.password.isEmpty {
            throw InstallerError(
                "Enter the password for ‘\(rawUser)’. Apple does not allow a blank password to authorize startup security changes — if this account has no password, set one in System Settings → Users & Groups first."
            )
        }
    }

    /// Returns a password-redacted summary of the last few non-empty lines of a PTY transcript.
    public static func sanitizedSummary(from transcript: String, redacting password: String) -> String {
        let lines = transcript
            .replacingOccurrences(of: "\r", with: "\n")
            .components(separatedBy: .newlines)
            .map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }
            .filter { !$0.isEmpty && (password.isEmpty || !$0.contains(password)) }
        return lines.suffix(4).joined(separator: " | ")
    }

    /// Detects explicit authentication rejection lines emitted by `bputil`, `kmutil`, or `dscl`
    /// so `authenticated()` can fail immediately instead of re-sending the same bad password
    /// or waiting out a 120-second timeout.
    static func detectRejection(in loweredTranscript: String) -> AuthRejectionKind? {
        let unauthorizedPatterns = [
            "not a volume owner",
            "not a machine owner",
            "not an owner",
            "missing secure token",
            "no secure token",
            "lacks secure token",
            "not authorized",
            "user is not authorized",
            "not an admin",
            "user not found",
            "no such user",
            "unknown user",
            "invalid user",
            "does not exist",
            "could not find user",
        ]
        if unauthorizedPatterns.contains(where: { loweredTranscript.contains($0) }) {
            return .notAuthorizedOwner
        }
        let passwordPatterns = [
            "incorrect password",
            "invalid password",
            "wrong password",
            "bad password",
            "password is incorrect",
            "authentication failed",
            "failed to authenticate",
            "unable to authenticate",
            "could not authenticate",
            "invalid credentials",
            "credentials are invalid",
            "edsauthfailed",
            "-14090",
            "failed to verify password",
            "incorrect username or password",
            "authentication error",
        ]
        if passwordPatterns.contains(where: { loweredTranscript.contains($0) }) {
            return .incorrectPassword
        }
        let lockedPatterns = [
            "filevault",
            "recovery key",
            "volume is locked",
        ]
        if lockedPatterns.contains(where: { loweredTranscript.contains($0) }) {
            return .volumeLocked
        }
        return nil
    }

    enum AuthRejectionKind {
        case incorrectPassword
        case notAuthorizedOwner
        case volumeLocked
    }

    /// Translates a `bputil` / `kmutil` / `dscl` PTY failure or timeout into an actionable
    /// user-facing message while preserving sanitized diagnostics (never passwords).
    static func classifyAuthFailure(
        tool: String,
        username: String,
        transcript: String,
        password: String,
        exitCode: Int32?,
        timedOut: Bool,
        repeatedPasswordPrompt: Bool = false
    ) -> String {
        let summary = sanitizedSummary(from: transcript, redacting: password)
        let detail = summary.isEmpty ? "" : " (\(summary))"
        let lowered = summary.lowercased()

        if let rejection = detectRejection(in: lowered) {
            switch rejection {
            case .notAuthorizedOwner:
                return "Apple rejected ‘\(username)’ as not authorized to change startup security. Make sure you are using a Mac owner (Volume Owner) administrator account’s short username and password\(detail)."
            case .incorrectPassword:
                return "Incorrect password for Mac owner account ‘\(username)’. Check your password (including Caps Lock and keyboard layout) and try again\(detail)."
            case .volumeLocked:
                return "Apple could not authorize ‘\(username)’ because FileVault or the macOS volume is locked. Unlock macOS in Recovery or verify Volume Ownership in macOS, then try again\(detail)."
            }
        }
        if repeatedPasswordPrompt {
            return "Incorrect password for Mac owner account ‘\(username)’. Apple asked for the password again after rejecting it. Check your password (including Caps Lock and keyboard layout) and try again\(detail)."
        }
        if timedOut {
            return "Apple authentication (\(tool)) timed out waiting for a response\(detail). Try again, or open Utilities → Terminal to check what \(tool) reported."
        }
        let code = exitCode ?? -1
        let suffix = summary.isEmpty ? "" : ": \(summary)"
        return "\(tool) authentication or boot registration failed (\(code))\(suffix)"
    }
}
