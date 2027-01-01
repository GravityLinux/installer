// SPDX-License-Identifier: GPL-2.0-only
import Foundation

enum J815 {
    // Identity verified in the 26C62 Apple restore manifest and J815AP ADT
    // (Mac17,4: chip-id 0x8142, board-id 0x26). Camera setfile left nil until
    // verified against macOS 27.3 /usr/libexec/appleh16camerad on J815 hardware.
    static let profile = BoardProfile(
        id: "j815", deviceClass: "j815ap", chipID: 0x8142, boardIDs: [0x26],
        minimumMacOS: "27.3", minimumSystemFirmware: "27.3", restore: QualifiedRestore.v27_3,
        firmwareMachine: "j815",
        firmware: M5Firmware(board: "j815", trackpad: true),
        presentation: BoardPresentation(
            marketingName: "15-inch MacBook Air with M5", symbol: "laptopcomputer", status: "Untested",
            notes: "WIP M5 bringup. End-to-end installation has not been tested on hardware yet.",
            powerButtonHelp: "Hold the power button at the top-right of the keyboard until startup options appear.",
            postInstallNote: "M5 support is under active bringup and requires developer mode until end-to-end hardware installation testing completes."),
        availability: .developer)
}
