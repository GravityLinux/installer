// SPDX-License-Identifier: GPL-2.0-only
import Foundation

enum J575c {
    // Identity and radio module verified in the 25G83 Apple restore manifest/ADT.
    static let profile = BoardProfile(
        id: "j575c", deviceClass: "j575cap", chipID: 0x6041, boardIDs: [0x02],
        minimumMacOS: "26.5", minimumSystemFirmware: "26.6.2", restore: QualifiedRestore.v26_6_2,
        firmwareMachine: "j575c",
        firmware: M4Firmware(board: "j575c", radio: BroadcomRadioFirmware(module: "aruba"), trackpad: false),
        presentation: BoardPresentation(marketingName: "Mac Studio with M4 Max", symbol: "desktopcomputer", status: "Untested",
            notes: "Untested on hardware.",
            powerButtonHelp: "Hold the power button on the back of your Mac Studio until startup options appear.",
            postInstallNote: "Installation and hardware behavior have not been tested on this board."),
        availability: .developer)
}
