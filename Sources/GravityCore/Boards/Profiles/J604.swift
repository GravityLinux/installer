// SPDX-License-Identifier: GPL-2.0-only
import Foundation

enum J604 {
    // Identity and radio module verified in the 25G83 Apple restore manifest/ADT.
    static let profile = BoardProfile(
        id: "j604", deviceClass: "j604ap", chipID: 0x8132, boardIDs: [0x22],
        minimumMacOS: "26.5", minimumSystemFirmware: "26.6.2", restore: QualifiedRestore.v26_6_2,
        firmwareMachine: "j604",
        firmware: M4Firmware(board: "j604", radio: BroadcomRadioFirmware(module: "guam"), trackpad: true,
            camera: J616cISPData.setfile.forBoard("j604")),
        presentation: BoardPresentation(marketingName: "14-inch MacBook Pro with M4", symbol: "laptopcomputer", status: "Untested",
            notes: "Untested on hardware.",
            powerButtonHelp: "Hold the power button at the top-right of the keyboard until startup options appear.",
            postInstallNote: "Installation and hardware behavior have not been tested on this board."),
        availability: .developer)
}
