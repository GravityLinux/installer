// SPDX-License-Identifier: GPL-2.0-only
import Foundation

enum J614c {
    // Identity and radio module verified in the 25G83 Apple restore manifest/ADT.
    static let profile = BoardProfile(
        id: "j614c", deviceClass: "j614cap", chipID: 0x6041, boardIDs: [0x04],
        minimumMacOS: "26.5", minimumSystemFirmware: "26.6.2", restore: QualifiedRestore.v26_6_2,
        firmwareMachine: "j614c",
        firmware: M4Firmware(board: "j614c", radio: BroadcomRadioFirmware(module: "mriya"), trackpad: true,
            camera: J616cISPData.setfile.forBoard("j614c")),
        presentation: BoardPresentation(marketingName: "14-inch MacBook Pro with M4 Max", symbol: "laptopcomputer", status: "Untested",
            notes: "Untested on hardware.",
            powerButtonHelp: "Hold the power button at the top-right of the keyboard until startup options appear.",
            postInstallNote: "Installation and hardware behavior have not been tested on this board."),
        availability: .developer)
}
