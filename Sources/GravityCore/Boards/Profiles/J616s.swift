// SPDX-License-Identifier: GPL-2.0-only
import Foundation

enum J616s {
    // Identity and radio module verified in the 25G83 Apple restore manifest/ADT.
    static let profile = BoardProfile(
        id: "j616s", deviceClass: "j616sap", chipID: 0x6040, boardIDs: [0x06],
        minimumMacOS: "26.5", minimumSystemFirmware: "26.6.2", restore: QualifiedRestore.v26_6_2,
        firmwareMachine: "j616s",
        firmware: M4Firmware(board: "j616s", radio: BroadcomRadioFirmware(module: "hostomel"), trackpad: true,
            camera: J616cISPData.setfile.forBoard("j616s")),
        presentation: BoardPresentation(marketingName: "16-inch MacBook Pro with M4 Pro", symbol: "laptopcomputer", status: "Untested",
            notes: "Untested on hardware.",
            powerButtonHelp: "Hold the power button at the top-right of the keyboard until startup options appear.",
            postInstallNote: "Installation and hardware behavior have not been tested on this board."),
        availability: .developer)
}
