// SPDX-License-Identifier: GPL-2.0-only
import Foundation
import Testing
@testable import GravityCore

@Test func machineOwnerParsesAPFSListUsersAndRecoveryInfo() {
    let apfsPlist: [String: Any] = [
        "Users": [
            ["APFSCryptoUserType": "LocalOpenDirectory", "APFSCryptoUserUUID": "aaaa-1111", "VolumeOwner": true],
            ["APFSCryptoUserType": "LocalOpenDirectory", "APFSCryptoUserUUID": "bbbb-2222", "VolumeOwner": false],
            ["APFSCryptoUserType": "PersonalRecoveryKey", "APFSCryptoUserUUID": "cccc-3333", "VolumeOwner": false],
        ]
    ]
    let owners = MachineOwner.parseAPFSVolumeOwners(apfsPlist)
    #expect(owners == ["AAAA-1111"])

    let recoveryPlist: [String: Any] = [
        "_mbsetupuser": ["GeneratedUID": "0000-0000", "RealName": "Setup User"],
        "alice": [
            "GeneratedUID": "AAAA-1111",
            "RealName": "Alice Example",
            "AuthenticationAuthority": [";ShadowHash;", ";SecureToken;"]
        ],
        "bob": [
            "GeneratedUID": "BBBB-2222",
            "RealName": "Bob Admin",
            "AuthenticationAuthority": [";ShadowHash;"]
        ],
    ]
    let parsed = MachineOwner.parseRecoveryInfo(recoveryPlist, volumeOwnerUUIDs: owners)
    #expect(parsed.count == 2)
    #expect(parsed[0] == AdministratorAccount(username: "alice", realName: "Alice Example", uid: "AAAA-1111", volumeOwner: true))
    #expect(parsed[1] == AdministratorAccount(username: "bob", realName: "Bob Admin", uid: "BBBB-2222", volumeOwner: false))

    // When APFS listUsers is unavailable (nil), fall back to AuthenticationAuthority SecureToken.
    let fallback = MachineOwner.parseRecoveryInfo(recoveryPlist, volumeOwnerUUIDs: nil)
    #expect(fallback[0].volumeOwner == true)
    #expect(fallback[1].volumeOwner == false)

    // When APFS listUsers succeeds with zero owners, nobody is marked as a volume owner.
    let zeroOwners = MachineOwner.parseAPFSVolumeOwners(["Users": []])
    #expect(zeroOwners == Set<String>())
    let none = MachineOwner.parseRecoveryInfo(recoveryPlist, volumeOwnerUUIDs: zeroOwners)
    #expect(none.allSatisfy { !$0.volumeOwner })
}

@Test func machineOwnerSessionValidationExplainsEveryFailureCase() {
    let alice = AdministratorAccount(username: "alice", realName: "Alice Example", uid: "AAAA", volumeOwner: true)
    let bob = AdministratorAccount(username: "bob", realName: "Bob Admin", uid: "BBBB", volumeOwner: false)

    // Valid owner session passes.
    #expect(throws: Never.self) {
        try MachineOwner.validateSessionOwners(accounts: [alice, bob], volumeOwnerUUIDs: ["AAAA"], loginUser: "alice", bootMode: "macOS")
    }

    // Stale Preboot when APFS has a Volume Owner -> instructs `sudo diskutil apfs updatePreboot /`.
    do {
        try MachineOwner.validateSessionOwners(accounts: [], volumeOwnerUUIDs: ["AAAA"], loginUser: "alice", bootMode: "macOS")
        Issue.record("Expected stale Preboot failure")
    } catch let error as InstallerError {
        #expect(error.message.contains("updatePreboot"))
    } catch { Issue.record("Unexpected error: \(error)") }

    // Zero APFS Volume Owners -> explains Volume Ownership is missing.
    do {
        try MachineOwner.validateSessionOwners(accounts: [], volumeOwnerUUIDs: [], loginUser: "alice", bootMode: "macOS")
        Issue.record("Expected missing Volume Owner failure")
    } catch let error as InstallerError {
        #expect(error.message.contains("no Mac owner (Volume Owner)"))
    } catch { Issue.record("Unexpected error: \(error)") }

    // Logged-in user is an admin without Volume Ownership -> names valid owner(s) and SecureToken fix.
    do {
        try MachineOwner.validateSessionOwners(accounts: [alice, bob], volumeOwnerUUIDs: ["AAAA"], loginUser: "bob", bootMode: "macOS")
        Issue.record("Expected non-owner admin failure")
    } catch let error as InstallerError {
        #expect(error.message.contains("‘bob’"))
        #expect(error.message.contains("not a Mac owner"))
        #expect(error.message.contains("Alice Example (alice)"))
    } catch { Issue.record("Unexpected error: \(error)") }

    // Logged-in user is not in recovery info at all -> names valid owner(s).
    do {
        try MachineOwner.validateSessionOwners(accounts: [alice], volumeOwnerUUIDs: ["AAAA"], loginUser: "guest", bootMode: "macOS")
        Issue.record("Expected non-owner standard user failure")
    } catch let error as InstallerError {
        #expect(error.message.contains("‘guest’"))
        #expect(error.message.contains("Alice Example (alice)"))
    } catch { Issue.record("Unexpected error: \(error)") }
}

@Test func machineOwnerCredentialValidationCatchesAllCommonMistakes() {
    let alice = AdministratorAccount(username: "alice", realName: "Alice Example", uid: "AAAA", volumeOwner: true)
    let bob = AdministratorAccount(username: "bob", realName: "Bob Admin", uid: "BBBB", volumeOwner: false)
    let accounts = [alice, bob]

    #expect(throws: Never.self) {
        try MachineOwner.validateCredentials(Credentials(username: "alice", password: "secret"), accounts: accounts, stage2: true)
    }

    // Full name instead of short username.
    do {
        try MachineOwner.validateCredentials(Credentials(username: "Alice Example", password: "secret"), accounts: accounts, stage2: true)
        Issue.record("Expected full-name rejection")
    } catch let error as InstallerError {
        #expect(error.message.contains("short username ‘alice’"))
        #expect(error.message.contains("full name ‘Alice Example’"))
    } catch { Issue.record("Unexpected error: \(error)") }

    // Wrong capitalization.
    do {
        try MachineOwner.validateCredentials(Credentials(username: "Alice", password: "secret"), accounts: accounts, stage2: true)
        Issue.record("Expected case-sensitivity rejection")
    } catch let error as InstallerError {
        #expect(error.message.contains("case-sensitive"))
        #expect(error.message.contains("‘alice’"))
    } catch { Issue.record("Unexpected error: \(error)") }

    // Apple ID email.
    do {
        try MachineOwner.validateCredentials(Credentials(username: "alice@icloud.com", password: "secret"), accounts: accounts, stage2: true)
        Issue.record("Expected Apple ID email rejection")
    } catch let error as InstallerError {
        #expect(error.message.contains("Apple ID email"))
        #expect(error.message.contains("Alice Example (alice)"))
    } catch { Issue.record("Unexpected error: \(error)") }

    // Non-owner admin.
    do {
        try MachineOwner.validateCredentials(Credentials(username: "bob", password: "secret"), accounts: accounts, stage2: true)
        Issue.record("Expected non-owner admin rejection")
    } catch let error as InstallerError {
        #expect(error.message.contains("not a Mac owner"))
        #expect(error.message.contains("Alice Example (alice)"))
    } catch { Issue.record("Unexpected error: \(error)") }

    // Unknown user.
    do {
        try MachineOwner.validateCredentials(Credentials(username: "charlie", password: "secret"), accounts: accounts, stage2: true)
        Issue.record("Expected unknown user rejection")
    } catch let error as InstallerError {
        #expect(error.message.contains("‘charlie’"))
        #expect(error.message.contains("Alice Example (alice)"))
    } catch { Issue.record("Unexpected error: \(error)") }

    // Leading/trailing whitespace.
    do {
        try MachineOwner.validateCredentials(Credentials(username: " alice ", password: "secret"), accounts: accounts, stage2: true)
        Issue.record("Expected whitespace rejection")
    } catch let error as InstallerError {
        #expect(error.message.contains("extra spaces"))
    } catch { Issue.record("Unexpected error: \(error)") }

    // Blank password.
    do {
        try MachineOwner.validateCredentials(Credentials(username: "alice", password: ""), accounts: accounts, stage2: true)
        Issue.record("Expected blank password rejection")
    } catch let error as InstallerError {
        #expect(error.message.contains("blank password"))
    } catch { Issue.record("Unexpected error: \(error)") }
}

private final class Stage2MOKGuardCommands: CommandRunning, @unchecked Sendable {
    var bputilAuthCalls = 0
    func run(_ executable: String, _ arguments: [String], input: Data?) throws -> Data {
        if executable.hasSuffix("bputil") && arguments.first == "-d" {
            return Data("Current OS environment: one true recoveryOS\nPairing: Paired\n".utf8)
        }
        return Data()
    }
    func authenticated(_ executable: String, _ arguments: [String], credentials: Credentials) throws {
        if executable.hasSuffix("bputil") && arguments.first == "-nc" {
            bputilAuthCalls += 1
        }
    }
}

@Test func stage2RejectsWrongOrNonOwnerUsernameBeforeInvokingBputil() throws {
    let temp = try TemporaryDirectory()
    let resources = temp.url.appending("Gravity Linux/Finish Installation.app/Contents/Resources")
    try mkdir(resources)
    try write(Data("boot".utf8), to: resources.appending("boot.bin"))
    let record = Stage2Record(
        version: 1,
        vgid: "00000000-1111-2222-3333-444444444444",
        prebootUUID: "00000000-1111-2222-3333-555555555555",
        name: "Gravity Linux",
        macOSPartitionUUID: "macos-uuid",
        partitions: [],
        ready: true,
        complete: false,
        boardProfileID: "j773g",
        administrator: "alice",
        administrators: [
            AdministratorAccount(username: "alice", realName: "Alice Example", uid: "AAAA", volumeOwner: true),
            AdministratorAccount(username: "bob", realName: "Bob Admin", uid: "BBBB", volumeOwner: false),
        ]
    )
    let configURL = resources.appending("stage2.json")
    try write(JSONEncoder().encode(record), to: configURL)

    let context = try Stage2Context(configURL)
    let commands = Stage2MOKGuardCommands()
    #expect(context.defaultAdministrator(accounts: context.ownerAccounts(commands: commands)) == "alice")

    // Full name rejected BEFORE bputil -nc is ever called.
    do {
        try context.finalize(commands: commands, credentials: Credentials(username: "Alice Example", password: "secret"), events: { _ in })
        Issue.record("Expected Stage 2 full-name rejection")
    } catch let error as InstallerError {
        #expect(!error.didBeginMutation)
        #expect(error.message.contains("short username ‘alice’"))
    }
    #expect(commands.bputilAuthCalls == 0)

    // Non-owner admin rejected BEFORE bputil -nc is ever called.
    do {
        try context.finalize(commands: commands, credentials: Credentials(username: "bob", password: "secret"), events: { _ in })
        Issue.record("Expected Stage 2 non-owner rejection")
    } catch let error as InstallerError {
        #expect(!error.didBeginMutation)
        #expect(error.message.contains("not a Mac owner"))
    }
    #expect(commands.bputilAuthCalls == 0)
}

@Test func realPTYHandlesBputilPromptVariantsAndIgnoresStatusHeaders() throws {
    let temp = try TemporaryDirectory(), script = temp.url.appending("bputil-variants.sh")
    let body = """
    #!/bin/sh
    printf 'Checking user permissions:\\n'
    printf 'Enter username for an admin user: '
    read -r user
    [ "$user" = 'alice' ] || exit 11
    printf 'Enter password for user '\''alice'\'': '
    stty -echo
    read -r pw
    stty echo
    [ "$pw" = 'correct-horse' ] || exit 12
    printf '\\nUpdated local policy.\\n'
    """
    try write(Data(body.utf8), to: script)
    try fm.setAttributes([.posixPermissions: 0o700], ofItemAtPath: script.path)
    try SystemCommands().authenticated(script.path, [], credentials: Credentials(username: "alice", password: "correct-horse"), timeoutSeconds: 5)
}

@Test func realPTYFailsFastOnWrongPasswordRepromptWithoutHanging() throws {
    let temp = try TemporaryDirectory(), script = temp.url.appending("bputil-wrongpw.sh")
    let body = """
    #!/bin/sh
    printf 'Please enter username: '
    read -r user
    stty -echo
    printf 'Enter password for user '\''alice'\'': '
    read -r pw1
    printf '\\nIncorrect password.\\nEnter password for user '\''alice'\'': '
    read -r pw2
    stty echo
    exit 1
    """
    try write(Data(body.utf8), to: script)
    try fm.setAttributes([.posixPermissions: 0o700], ofItemAtPath: script.path)
    let start = Date()
    do {
        try SystemCommands().authenticated(script.path, [], credentials: Credentials(username: "alice", password: "WrongSecretPassword!"), timeoutSeconds: 10)
        Issue.record("Expected wrong-password failure")
    } catch let error as InstallerError {
        let elapsed = Date().timeIntervalSince(start)
        #expect(elapsed < 4.0)
        #expect(error.message.contains("Incorrect password for Mac owner account ‘alice’"))
        #expect(!error.message.contains("WrongSecretPassword!"))
    }
}

@Test func realPTYTerminatesSigtermIgnoringChildAndReportsTimeoutTranscript() throws {
    let temp = try TemporaryDirectory(), script = temp.url.appending("stuck-bputil.sh")
    let body = """
    #!/bin/sh
    trap '' TERM HUP
    printf 'Unexpected Apple prompt waiting forever> '
    sleep 30
    """
    try write(Data(body.utf8), to: script)
    try fm.setAttributes([.posixPermissions: 0o700], ofItemAtPath: script.path)
    let start = Date()
    do {
        try SystemCommands().authenticated(script.path, [], credentials: Credentials(username: "alice", password: "TopSecretPassword!"), timeoutSeconds: 0.5)
        Issue.record("Expected timeout error")
    } catch let error as InstallerError {
        let elapsed = Date().timeIntervalSince(start)
        // Timeout (0.5s) + SIGTERM grace (1.5s) + SIGKILL reap must complete well under 5s, never hang 30s.
        #expect(elapsed < 5.0)
        #expect(error.message.contains("timed out"))
        #expect(error.message.contains("Unexpected Apple prompt waiting forever>"))
        #expect(!error.message.contains("TopSecretPassword!"))
    }
}

@Test func macSystemConsoleUserParserHandlesMultiSessionScutilOutput() {
    let multiSession = """
    <dictionary> {
      GID : 20
      Name : alice
      SessionInfo : <array> {
        0 : <dictionary> {
          kCGSSessionOnConsoleKey : FALSE
          kCGSSessionUserIDKey : 502
          kCGSSessionUserNameKey : service_user
        }
        1 : <dictionary> {
          kCGSSessionOnConsoleKey : TRUE
          kCGSSessionUserIDKey : 501
          kCGSSessionUserNameKey : alice
        }
      }
      UID : 501
    }
    """
    #expect(MacSystem.consoleUser(from: multiSession) == "alice")

    // Without top-level Name, select the session where kCGSSessionOnConsoleKey is TRUE.
    let withoutTopLevelName = """
    <dictionary> {
      SessionInfo : <array> {
        0 : <dictionary> {
          kCGSSessionOnConsoleKey : FALSE
          kCGSSessionUserNameKey : service_user
        }
        1 : <dictionary> {
          kCGSSessionOnConsoleKey : TRUE
          kCGSSessionUserNameKey : alice
        }
      }
    }
    """
    #expect(MacSystem.consoleUser(from: withoutTopLevelName) == "alice")

    // At loginwindow with a background session still running, return empty string.
    let atLoginWindow = """
    <dictionary> {
      Name : loginwindow
      SessionInfo : <array> {
        0 : <dictionary> {
          kCGSSessionOnConsoleKey : FALSE
          kCGSSessionUserNameKey : service_user
        }
      }
    }
    """
    #expect(MacSystem.consoleUser(from: atLoginWindow) == "")

    // If all sessions are explicitly off-console and Name is absent, return empty string.
    let allOffConsole = """
    <dictionary> {
      SessionInfo : <array> {
        0 : <dictionary> {
          kCGSSessionOnConsoleKey : FALSE
          kCGSSessionUserNameKey : service_user
        }
      }
    }
    """
    #expect(MacSystem.consoleUser(from: allOffConsole) == "")

    // Legacy / simplified single-line output.
    #expect(MacSystem.consoleUser(from: "kCGSSessionUserNameKey : testadmin\n") == "testadmin")
    #expect(MacSystem.consoleUser(from: "kCGSSessionUserNameKey : loginwindow\n") == "")
    #expect(MacSystem.consoleUser(from: "  No such key\n") == "")
}
