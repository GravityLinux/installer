// SPDX-License-Identifier: GPL-2.0-only
import Foundation

enum J813 {
    // Identity verified from t8142-j813.dts (apple,host-platform-id = 0x248142)
    // and live J813AP IODeviceTree. Camera template 2224_01XX verified against
    // macOS 27.3 /usr/libexec/appleh16camerad (matches J616cISPData SHA-256).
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
            marketingName: "13-inch MacBook Air with M5", symbol: "laptopcomputer", status: "Untested",
            notes: "WIP M5 bringup. Requires macOS 27.3 IPSW qualification.",
            powerButtonHelp: "Hold the power button at the top-right of the keyboard until startup options appear.",
            postInstallNote: "M5 support is under active bringup and requires developer mode until macOS 27.3 restore qualification completes."),
        availability: .developer)
}
