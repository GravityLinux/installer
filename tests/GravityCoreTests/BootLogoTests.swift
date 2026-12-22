// SPDX-License-Identifier: GPL-2.0-only
import Foundation
import Testing
@testable import GravityCore

@Test(arguments: [nil, "graviton_logo_256128", "m1n1_logo_256128"]) func bootVariablesRoundTripWithOrWithoutBootLogo(logoMagic: String?) throws {
    let variables = ["chosen.gravity,efi-system-partition=fixture", "chainload=fixture;graviton/boot.bin"]
    var stage1 = Data("code-STACKBOT".utf8)
    if let logoMagic {
        stage1.append(Data(logoMagic.utf8))
        stage1.append(Data(repeating: 0xff, count: (256 * 256 + 128 * 128) * 4))
    }
    let object = try BootObject.build(stage1, variables: variables)
    #expect(object.count % 65536 == 0)
    #expect(try BootObject.variables(object) == variables)
}

@Test func bootVariablesRejectTruncatedLogoAndMissingTerminator() throws {
    for data in [Data("code-STACKBOTgraviton_logo_256128".utf8) + Data(count: 16), Data("code-STACKBOTm1n1_logo_256128".utf8) + Data(count: 16), Data("code-STACKBOTvariable-without-terminator".utf8)] {
        #expect(throws: (any Error).self) { try BootObject.variables(data) }
    }
}

@Test func logoBuilderWorksWithBothImageMagickCommandNames() throws {
    let repository = URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()
    for converter in ["magick", "convert"] {
        let temp = try TemporaryDirectory(), bin = temp.url.appending("bin"), boot = temp.url.appending("graviton.bin")
        let command = bin.appending(converter), artwork = temp.url.appending("artwork")
        try write(Data("#!/bin/sh\nfor argument in \"$@\"; do output=$argument; done\nprintf RGBA > \"${output#rgba:}\"\n".utf8), to: command)
        try fm.setAttributes([.posixPermissions: 0o755], ofItemAtPath: command.path)
        try write(Data("BOOT".utf8), to: boot)
        _ = try SystemCommands().run("/usr/bin/env", ["PATH=\(bin.path):/usr/bin:/bin", "/bin/sh", repository.appending("tools/append-boot-logo.sh").path, boot.path, artwork.path], input: nil)
        #expect(try Data(contentsOf: boot) == Data("BOOTgraviton_logo_256128RGBARGBA".utf8))
        // A conversion failure must leave the bootloader unchanged.
        try write(Data("#!/bin/sh\nexit 1\n".utf8), to: command)
        let before = try Data(contentsOf: boot)
        #expect(throws: (any Error).self) {
            try SystemCommands().run("/usr/bin/env", ["PATH=\(bin.path):/usr/bin:/bin", "/bin/sh", repository.appending("tools/append-boot-logo.sh").path, boot.path, artwork.path], input: nil)
        }
        #expect(try Data(contentsOf: boot) == before)
    }
}
