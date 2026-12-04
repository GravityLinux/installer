// SPDX-License-Identifier: GPL-2.0-only
import Foundation

enum J616c {
    // Identity and radio module verified in the 25G83 Apple restore manifest/ADT.
    static let profile = BoardProfile(
        id: "j616c", deviceClass: "j616cap", chipID: 0x6041, boardIDs: [0x06],
        minimumMacOS: "26.5", minimumSystemFirmware: "26.6.2", restore: QualifiedRestore.v26_6_2,
        firmwareMachine: "j616c",
        firmware: M4Firmware(board: "j616c", radio: BroadcomRadioFirmware(module: "hostomel"), trackpad: true,
            camera: J616cISPData.setfile.forBoard("j616c")),
        presentation: BoardPresentation(marketingName: "16-inch MacBook Pro with M4 Max", symbol: "laptopcomputer", status: "Alpha",
            notes: "",
            powerButtonHelp: "Hold the power button at the top-right of the keyboard until startup options appear.",
            postInstallNote: "This is an alpha release and has not been extensively tested yet. Expect rough edges and report any issues you run into."))
}
