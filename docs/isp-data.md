# ISP table extraction

`ISPData` is the shared Swift collector for validation, extraction, packaging,
and offline rebuilds. Each board declares its table format and qualified SHA-256
in its own board file. There are no executable offsets, disassembly, Python
runtime, Apple executables, or extracted Apple payloads in the app bundle.

The source is `usr/libexec/appleh16camerad` or `usr/sbin/appleh16camerad` on the
local macOS volume. The collector searches for the table marker, validates all
section boundaries and the total length, then enforces the compiled-in hash.
Identical copies in universal executables are accepted; conflicting copies,
malformed tables, and unknown contents are rejected before disk modification.
Offline rebuilds enforce the same pin, independently of the archive's checksum.

| Board | Firmware file | Bytes | Sections | SHA-256 |
| --- | --- | ---: | ---: | --- |
| J700 | `apple/isp_1925_03XX.dat` | 52,136 | 33 | `c3964989e62a1b55e6a348537c18c3b17fd0f645a362745a584c03729ebc65c9` |
| J616c | `apple/isp_2224_01XX.dat` | 28,660 | 32 | `1e25d89b7acc3b62fcb64c5102503ba289c3cb000ca6abe812c3249ac6349f77` |

Both were verified against `UniversalMac_26.6.2_25G83_Restore.ipsw`, the release
selected by the installer. Its BuildManifest lists both `j700ap` and `j616cap`.
The extracted `usr/libexec/appleh16camerad` is 9,130,288 bytes with SHA-256
`1b55f1f48e0ad79cb1c01a712be7e7522782b9a690fb013e0ee5f962452c6cef`.
It contains two identical copies of each qualified table. The source executable
hash records provenance; the table pins determine accepted contents, allowing
other macOS builds to carry the same qualified data.

J700 uses this collector from its production board loader. J616c, J616s,
J614c and J614s select the shared `2224_01XX` template explicitly in their board
profiles, preserving each board's own archive provenance. These Pro/Max device
trees share ISP `sensor-type: 5`; extending the J616c template to the other three
is an inference, and those boards remain marked Untested. This is a template
requiring per-module lens-shading calibration; extraction and packaging tests do not
qualify the camera hardware or implement that generation step.

## Archive compatibility

J700 retains `neo-board-data/apple/isp_1925_03XX.dat` and its existing board
`metadata.json`, including `camera_sha256`, for the Linux `gravity-fwextract`
consumer. The shared collector adds `neo-board-data/isp-metadata.json` without
replacing board metadata or duplicating the camera payload. It records the
source path and hash, board, table size and hash, extraction stage, and whether
module calibration is required. The executable itself is not archived.

New collectors default to `isp/<board>/` with the same provenance schema.
J700 can also rebuild older archives without `isp-metadata.json`, provided the
table still matches its compiled-in pin and existing board checksum. Present
but invalid provenance is always rejected. Generic collectors require provenance.

The runtime output keeps the usual names: `apple/isp_*.dat` in `firmware.tar`
and `vendorfw/apple/isp_*.dat` in `firmware.cpio`. No Linux scripts change is
needed for J700's added provenance file.

## Reproduce qualification without the device

Obtain the qualified Apple IPSW locally, then extract the camera executable
from its filesystem images. For example, the separate `ipsw` inspection tool
can do this; it is only a developer tool, not an installer dependency:

```sh
ipsw extract --files --pattern '(^|/)appleh16camerad$' \
  --output /tmp/gravity-isp-source \
  /path/to/UniversalMac_26.6.2_25G83_Restore.ipsw
GRAVITY_ISP_CAMERA_DAEMON=/tmp/gravity-isp-source/25G83__MacOS/usr/libexec/appleh16camerad \
GRAVITY_ISP_EXTRACT_OUTPUT=/tmp/gravity-isp-packages \
  ./test.sh --filter isp
```

The real-source test exercises both board specifications, extracts and packages
the tables, creates `all_firmware.tar.gz`, removes its temporary macOS source,
then rebuilds entirely from the archive. It compares `firmware.tar`,
`firmware.cpio`, and `manifest.txt` byte for byte, including J700's older archive
layout. Synthetic tests cover malformed records, false markers, conflicting
copies, tampered contents, and provenance. Keep all extracted Apple files and
test outputs outside the repository.
