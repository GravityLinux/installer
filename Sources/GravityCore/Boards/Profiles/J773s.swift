// SPDX-License-Identifier: GPL-2.0-only
import Foundation

enum J773s {
    // Identity and radio module verified in the 25G83 Apple restore manifest/ADT.
    static let profile = BoardProfile(
        id: "j773s", deviceClass: "j773sap", chipID: 0x6040, boardIDs: [0x02],
        minimumMacOS: "26.5", minimumSystemFirmware: "26.6.2", restore: QualifiedRestore.v26_6_2,
        firmwareMachine: "j773s",
        firmware: M4Firmware(board: "j773s", radio: BroadcomRadioFirmware(module: "sakhalin"), trackpad: false, collectFactoryCalibration: true),
        presentation: BoardPresentation(marketingName: "Mac mini with M4 Pro", symbol: "macmini", status: "Alpha",
            notes: "",
            powerButtonHelp: "On your Mac mini, the power button is on the bottom, near the back-left corner.",
            postInstallNote: "This is an alpha release and has not been extensively tested yet. Expect rough edges and report any issues you run into."))
}
