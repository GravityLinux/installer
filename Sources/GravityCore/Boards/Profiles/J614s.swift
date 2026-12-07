// SPDX-License-Identifier: GPL-2.0-only
import Foundation

enum J614s {
    // Identity and radio module verified in the 25G83 Apple restore manifest/ADT.
    static let profile = BoardProfile(
        id: "j614s", deviceClass: "j614sap", chipID: 0x6040, boardIDs: [0x04],
        minimumMacOS: "26.5", minimumSystemFirmware: "26.6.2", restore: QualifiedRestore.v26_6_2,
        firmwareMachine: "j614s",
        firmware: M4Firmware(board: "j614s", radio: BroadcomRadioFirmware(module: "mriya"), trackpad: true,
            camera: J616cISPData.setfile.forBoard("j614s")),
        presentation: BoardPresentation(marketingName: "14-inch MacBook Pro with M4 Pro", symbol: "laptopcomputer", status: "Untested",
            notes: "Untested on hardware.",
            powerButtonHelp: "Hold the power button at the top-right of the keyboard until startup options appear.",
            postInstallNote: "Installation and hardware behavior have not been tested on this board."),
        availability: .developer)
}
