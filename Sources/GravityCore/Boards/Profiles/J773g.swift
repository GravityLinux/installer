// SPDX-License-Identifier: GPL-2.0-only
import Foundation

enum J773g {
    static let restore = QualifiedRestore.v26_6_2

    static let profile = BoardProfile(
        id: "j773g", deviceClass: "j773gap", chipID: 0x8132,
        minimumMacOS: "26.5", minimumSystemFirmware: "26.6.2", restore: restore, firmwareMachine: "j773g",
        firmware: J773gFirmware(),
        presentation: BoardPresentation(marketingName: "Mac mini with M4", symbol: "macmini", status: "Alpha",
            notes: "",
            powerButtonHelp: "On your Mac mini, the power button is on the bottom, near the back-left corner.",
            postInstallNote: "Good to know in this alpha: sleep doesn’t work yet, so shut down when you’re done."),
        acceptsUnscopedImages: true)
}
