// SPDX-License-Identifier: GPL-2.0-only
import Foundation

enum J713 {
    static let profile = BoardProfile(
        id: "j713", deviceClass: "j713ap", chipID: 0x8132, boardIDs: [0x2c],
        minimumMacOS: "26.5", minimumSystemFirmware: "26.6.2", restore: QualifiedRestore.v26_6_2,
        firmwareMachine: "j713", firmware: J713Firmware(),
        presentation: BoardPresentation(marketingName: "13-inch MacBook Air with M4", symbol: "laptopcomputer", status: "Alpha",
            notes: "",
            powerButtonHelp: "Hold the power button at the top-right of the keyboard until startup options appear.",
            postInstallNote: "This board’s installation and hardware support still require device qualification."))
}
