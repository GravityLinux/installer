// SPDX-License-Identifier: GPL-2.0-only
import Foundation

enum J813 {
    // Identity verified in the 26C62 Apple restore manifest and live J813AP
    // IODeviceTree. Camera template 2224_01XX verified against macOS 27.3
    // /usr/libexec/appleh16camerad (matches J616cISPData SHA-256).
    static let profile = BoardProfile(
        id: "j813", deviceClass: "j813ap", chipID: 0x8142, boardIDs: [0x24],
        minimumMacOS: "27.3", minimumSystemFirmware: "27.3", restore: QualifiedRestore.v27_3,
        firmwareMachine: "j813",
        firmware: M5Firmware(
            board: "j813",
            trackpad: true,
            camera: J616cISPData.setfile.forBoard("j813", firmwareName: "apple/isp/j813-imx958.dat")
        ),
        presentation: BoardPresentation(
            marketingName: "13-inch MacBook Air with M5", symbol: "laptopcomputer", status: "Alpha",
            notes: "",
            powerButtonHelp: "Hold the power button at the top-right of the keyboard until startup options appear.",
            postInstallNote: "This is an alpha release and has not been extensively tested yet. Expect rough edges and report any issues you run into."))
}
