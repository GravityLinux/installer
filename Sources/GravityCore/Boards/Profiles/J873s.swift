// SPDX-License-Identifier: GPL-2.0-only
import Foundation

enum J873s {
    // Identity verified in the 26C62 Apple restore manifest and J873sAP
    // (Mac17,16) ADT: chip-id 0x6050, board-id 0x02.
    static let profile = BoardProfile(
        id: "j873s", deviceClass: "j873sap", chipID: 0x6050, boardIDs: [0x02],
        minimumMacOS: "27.3", minimumSystemFirmware: "27.3", restore: QualifiedRestore.v27_3,
        firmwareMachine: "j873s",
        firmware: M5Firmware(board: "j873s", trackpad: false),
        presentation: BoardPresentation(
            marketingName: "Mac mini with M5 Pro", symbol: "macmini", status: "Untested",
            notes: "WIP M5 Pro bringup. End-to-end installation has not been tested on hardware yet.",
            powerButtonHelp: "On your Mac mini, the power button is on the bottom, near the back-left corner.",
            postInstallNote: "M5 Pro support is under active bringup and requires developer mode until end-to-end hardware installation testing completes."),
        availability: .developer)
}
