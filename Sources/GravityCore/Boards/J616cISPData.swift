// SPDX-License-Identifier: GPL-2.0-only
import Foundation

/// Qualified against appleh16camerad in macOS 26.6.2 (25G83).
/// All M4, M4 Pro, and M4 Max laptop profiles (j604, j614s/c, j616s/c, j713,
/// j715) reuse this IMX958 sensor template explicitly.
enum J616cISPData {
    static let setfile = ISPSetfile(board: "j616c", name: "2224_01XX", magic: 0x22240106,
        size: 0x6ff4, sections: 32,
        sha256: "1e25d89b7acc3b62fcb64c5102503ba289c3cb000ca6abe812c3249ac6349f77",
        requiresModuleCalibration: true)
}
