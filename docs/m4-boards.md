# M4 board support

Board profiles are discovered from `Sources/GravityCore/Boards/Profiles/`.
Each added M4 board needs one configuration file selecting its exact identity,
radio module, trackpad requirement and optional ISP template. The engine, GUI,
TUI, recovery finalization and board registry contain no model switches.

The identities below were checked against Apple's 26.6.2/25G83 BuildManifest
and device trees. Model names agree with the
[Asahi device list](https://asahilinux.org/docs/hw/devices/device-list/).
Testing labels follow the requested device-testing status; successful extraction
from an IPSW alone does not change an Untested label.

| Board | Device | Chip / board ID | Radio | Status |
| --- | --- | --- | --- | --- |
| `j575c` | Studio, M4 Max | `0x6041 / 0x02` | Aruba | Untested |
| `j604` | 14-inch Pro, M4 | `0x8132 / 0x22` | Guam | Untested |
| `j614c` | 14-inch Pro, M4 Max | `0x6041 / 0x04` | Mriya | Untested |
| `j614s` | 14-inch Pro, M4 Pro | `0x6040 / 0x04` | Mriya | Untested |
| `j616c` | 16-inch Pro, M4 Max | `0x6041 / 0x06` | Hostomel | Alpha |
| `j616s` | 16-inch Pro, M4 Pro | `0x6040 / 0x06` | Hostomel | Untested |
| `j713` | 13-inch Air, M4 | `0x8132 / 0x2c` | Garden | Untested |
| `j715` | 15-inch Air, M4 | `0x8132 / 0x2e` | Kos | Untested |
| `j773g` | mini, M4 | `0x8132 / 0x2a` | Sakhalin | Alpha |
| `j773s` | mini, M4 Pro | `0x6040 / 0x02` | Sakhalin | Untested |

The existing A18 Pro Neo `j700` remains Alpha and retains its developer-mode
gate. Other listed profiles are available normally. Both M4 iMac codes, `j623`
and `j624`, remain unsupported even in developer mode. New profiles constrain
the device class, chip and board ID; the existing `j773g` identity matching and
legacy archive mapping remain unchanged.

All M4 profiles require system firmware 26.6.2 or later and running macOS 26.5
or later. Firmware validation still runs before disk changes. CDN Linux images
must explicitly list a new board in `supported_boards` or `supported_devices`.
Only the legacy `j773g` profile accepts older unscoped image metadata. Adding an
installer profile does not supply missing kernel, m1n1 or U-Boot device support.

## Firmware coverage

`BroadcomRadioFirmware` reads the selected module from recovery's BCM4388C2
firmware directory. It packages the base binary and signature, ID/X0/X2/X3
binaries, regulatory and TX-cap data, and AMKOR/USI NVRAM variants. New profiles
also include the module's generic regulatory/TX-cap and NVRAM fallback files.
It requires both AMKOR and USI Bluetooth binaries and patch tables and excludes
ambiguous-vendor and development files. The existing J713 package retains its
original 22 Wi-Fi outputs and names; J773g retains its existing package layout.

Every laptop requires its own `apple/tpmtfw-<board>.bin`, constructed from that
board's restore-manifest Multitouch payload. Desktop profiles do not require a
trackpad. All M4 profiles extract the existing ASMedia payload from the correct
manifest-selected `mac16g` or `mac16j` kernelcache. Firmware loaded by iBoot
continues to come from the board's selected restore identity.

The Pro mini uses the same optional Sakhalin factory-radio calibration path as
the M4 mini. Other new profiles retain the existing laptop approach of radio
calibration supplied through Apple's device tree.

J616c packages the locally extracted, pinned `2224_01XX` camera template.
J614c, J614s and J616s explicitly reuse it: their device trees declare the same
ISP sensor type, but this extrapolation still needs hardware validation. Its
per-module lens-shading calibration remains separate. J604 and the Air profiles
do not currently collect an ISP template; their camera paths remain unqualified.
See [ISP data](isp-data.md) for pins and provenance. No captured device uploads
or Apple binaries are distributed with the installer.

`all_firmware.tar.gz` uses PAX during creation and append so long Apple hard-link
names survive. Runtime TAR/CPIO formatting is unchanged. The matching per-board
Linux consumer modules are maintained in `GravityLinux/scripts`, using shared
M4 repackaging code and the same ISP pins. These scripts must be included in the
image for subsequent firmware rebuilds and updates on the new boards.

## Qualification without the devices

The opt-in real-source test uses the qualified Apple IPSW, its decoded recovery
filesystem mounted read-only, and a local macOS source containing
`appleh16camerad`. The latter can also be extracted from that IPSW using the
instructions in [ISP data](isp-data.md).

```sh
GRAVITY_M4_IPSW=/path/to/UniversalMac_26.6.2_25G83_Restore.ipsw \
GRAVITY_M4_RECOVERY=/path/to/read-only/BaseSystem-mount \
GRAVITY_M4_MACOS=/path/to/extracted/macos-root \
GRAVITY_M4_QUALIFY_OUTPUT=/tmp/gravity-m4-real-fixtures \
  ./test.sh --filter m4RealIPSWCollectionsRebuildIdentically
```

For all ten M4 profiles it selects the exact restore identity, validates the
recovery radio files, extracts board-specific FUD payloads and the correct
kernelcache, packages firmware, and rebuilds from saved inputs without probing
the source Mac. TAR, CPIO and manifest outputs must match byte for byte.
Factory calibration is tested separately with synthetic records, since it is
device-specific and cannot be obtained from an IPSW.

To export the synthetic fixtures for all eleven profiles, including J700:

```sh
GRAVITY_FIRMWARE_COMPAT_FIXTURES=/tmp/gravity-m4-synthetic-fixtures \
  ./test.sh --filter 'm4BoardFirmwareArchiveRoundTrips|exportLinuxFirmwareCompatibilityFixtures'
```

Then, in the matching `GravityLinux/scripts` checkout:

```sh
GRAVITY_FIRMWARE_COMPAT_FIXTURES=/tmp/gravity-m4-synthetic-fixtures \
GRAVITY_M4_REAL_FIXTURES=/tmp/gravity-m4-real-fixtures \
  make check
```

The Linux integration tests compare firmware payloads, CPIO entries, manifests
and hardlinks with Swift's outputs. Synthetic ISP pins are substituted only
inside the synthetic test; the real-IPSW test uses production pins. Keep all
Apple payloads and qualification outputs outside Git.
