# Gravity Linux installer

WIP: Experimental Gravity Linux installer

This will become the default installer of the Gravity Linux project.

## Build and local testing

Build on macOS with Swift 6:

```sh
./test.sh
swift run gravity-installer --demo
PREVIEW=1 sh scripts/build-app.sh
```

Preview apps always run in demo mode. Real app archives require the Gravity
artwork submodule:

```sh
git submodule update --init artwork
./build.sh
```

Stage1 is downloaded from the selected CDN during installation or a bootloader
upgrade; it is not built or bundled with the app. The app archive, checksum,
version marker and generic bootstrap are written to
`releases/`. `VERSION` tracks the app version; archive IDs also identify the Git
revision. No remote publishing or deployment runs as part of this build.

For a full local test, serve these files from one directory:

```
releases/
  bootstrap.sh
  latest
  installer-<release>.tar.gz
  installer-<release>.tar.gz.sha256
```

Available OS images are queried live from the Gravity CDN. Image archive hosts
must support HEAD and HTTP byte ranges. One local app-artifact server option on
macOS is:

```sh
ruby -run -e httpd -- --bind-address=127.0.0.1 --port=5050 ./releases
```

On the Neo, either run that server locally or forward the server's port from
the build Mac in a separate Terminal window:

```sh
ssh -N -L 5050:127.0.0.1:5050 USER@BUILD_MAC
```

Then install/update the persistent app and launch the GUI:

```sh
curl -fsSL http://127.0.0.1:5050/bootstrap.sh | \
  INSTALLER_BASE=http://127.0.0.1:5050 INSTALLER_CHANNEL=development sh
```

For the TUI, replace the final `sh` with `sh -s -- --tui`. `--demo` previews the
interface, `--update` updates without launching, and `--version` prints the
installed version. The bootstrap saves its download configuration in the app;
later launches do not need the server's temporary files. Developer Options starts
disabled until explicitly enabled. Clicking Done saves the enable flag and every
option in the current user's macOS preferences at
`~/Library/Preferences/org.gravitylinux.installer.plist` (`developerSettings`).
They survive app restarts and reinstalls, and GUI/TUI/API launches read the same
settings. Explicit command-line flags override them for that launch. Demo and
preview runs do not read or write these preferences. Passwords are never saved.

`INSTALLER_BASE` selects the app-update artifacts. Available OS images and their
layouts are fetched from `https://cdn.gravitylinux.org/installer/installer_data.json`;
relative package filenames resolve under `https://cdn.gravitylinux.org/os/`.
Stage1 resolves under `https://cdn.gravitylinux.org/boot/`, using the image's
`boot_object` and any directory specified by the board profile. A custom CDN
also changes that bootloader source.
`INSTALLER_DATA` and `REPO_BASE` override those two OS sources during bootstrap,
and the app saves the values for subsequent launches. Direct app launches accept
`--catalog URL_OR_PATH --repository URL_OR_PATH` for local image testing. Local
HTTP is allowed on loopback; use an SSH tunnel or HTTPS for another computer.

The CDN is first queried when the user opens Choose your desktop, after local
inspection and partition selection. A custom CDN entered in Developer Options
therefore applies before the first image request. Publishing metadata alone
does not enable hardware absent from the compiled registry.

Hardware detection, developer gates, firmware loaders, restore qualification and
storage constraints are compiled into the installer. Adding board support needs
a new installer version; publishing a compatible image candidate needs only a
CDN metadata/image update. The CDN does not supply executable board plugins.

Only Gravity installer/OS artifacts belong on this server. Apple restore images
are downloaded directly from Apple. Per-device firmware and calibration are
collected on the target Mac, and the generated firmware bundle stays local.

The only GitHub automation is a macOS test and preview-packaging check.

## Credentials and design inventory

The original HTML design is preserved at `docs/design/reference.html`. The
screen-by-screen review is `docs/design/audit.csv`. Generate the native views
with `swift run gravity-installer --render-preview dist/design-review/current`.
The UI uses the design's Geist fonts, shipped under the bundled font license.
Preview rendering also checks the real Developer Options window for extra
title-bar space and verifies that Done leaves the installer open even when the
installer has keyboard focus. Developer Options sizes itself to its contents.
It also sends native mouse events to the partition divider and gray segment,
and exercises the slider control to verify all three update the same allocation.
`gravity-installer --check-window-close /tmp/window-close.json` runs a separate
demo process that verifies the red close button cannot hide an active install
and quits an idle installer even with Developer Options open. It must exit
naturally with status zero; a timeout reports a lingering process. Closing the
idle main window ends the app and releases its update lock.

Startup inspection and review use read-only queries and never mount volumes or
read privileged boot policy. Ask for credentials after Review. The GUI/TUI starts
one private privileged process for that install session; the supplied credentials
are held in memory for the Apple tools and are cleared after the stage completes.
The privileged process reconstructs and compares the reviewed plan before making
changes. Normal macOS uses the administrator account currently logged in;
recovery runs as root and accepts the paired macOS administrator's credentials.
1TR is a new boot session and asks once again. Passwords are never written to
arguments, environment variables, state files or logs.

During Gathering Information, j773g and j713 (M4), and j700 (A18 Pro), require system
firmware from macOS 26.6.2 or later. Inspection reads `ProductVersion` from
`/System/Volumes/iSCPreboot/SFR/current/SystemVersion.plist`, independently of
the running macOS version and the restore used for the stub. Older, missing or
unreadable firmware metadata stops the flow before disk discovery or downloads
and tells the user to update macOS, restart, and try again. Firmware minimums
are declared in each board profile and are rechecked before disk changes.

The first-stage startup handoff follows Asahi's device-mode `bless` and installer
marker ordering. It resolves the mounted System volume's current APFS group and
device, verifies that `boot-volume` selects that group after blessing, and logs
the expected/observed group identifiers without credentials. Failure stops before
reporting that the paired-Recovery handoff is ready. Log copies on the ESP include
this verification. Keep Gravity Linux as the default startup volume until 1TR
finalization: the default determines which paired Recovery supplies the next
power-button boot picker. Selecting another entry in an already-running picker
does not establish that its paired Recovery is running.

[The static boot-flow audit](docs/boot-flow-audit.csv) records upstream references,
confirmed matches, remaining differences and the limits of the investigation of
the reported macOS 26.7.2 versus stub 26.6.2 transition. The new checks diagnose an
incorrect startup selection; they do not establish or fix an unverified firmware
regression between those Recovery versions.
The embedded Recovery GUI tolerates system launch arguments, as the old Recovery
wrapper did; explicit TUI/API modes retain strict command-line validation.

[The exception-state inventory](docs/installer-exception-states.csv) lists every
identified error/alternate-flow family, its current UI surface, mutation state,
possible actions and design notes. Some rows identify states that still need a
dedicated presentation; the list is a design specification, not an assertion that
all variants already have finished UI. There is no separate Authorize screen.

In the JSON Lines API, `inspect` returns local hardware/storage information
without fetching image metadata; call `listSoftware` on entering software
selection, then `plan` and `install`. The privileged process checks the selected
CDN entry again before changing the disk. The TUI follows the same sequence.

Developer Options offers a custom CDN, Stable/Experimental image channels, explicit
experimental-board access, Linux-image CRC bypass, detailed logging and local
download retention. Apple recovery hashes, firmware validation, archive bounds
and board identity checks always apply. Retained archive ranges are private to
this Mac and reused only when the server validator and length still match.
Both image channels read the same live catalog: an `os_list` entry with
`"experimental": true` appears only on Experimental; an omitted or false flag
appears on Stable. Old saved Nightly selections are accepted as Experimental.
The TUI/API equivalent is `--developer --image-channel experimental`; the choice
is also passed to the privileged install worker. No extra CDN endpoint is needed.
The partition slider represents the macOS/Linux boundary across their combined
space. With no unallocated space it starts at the far right with Linux at zero.
With adjacent unallocated space it starts proportionally at the current macOS
boundary, initially giving Linux that free space. Dragging the gray divider or
the diagram also adjusts the slider. Moving left gives Linux more; moving right
restores any space being reclaimed from macOS, then leaves unused space between
macOS and Gravity Linux. macOS is never enlarged. The plan and review show that
gap explicitly. Startup partition creation temporarily reserves only this empty
prefix and releases it after placing the startup partition, without formatting
or resizing macOS.
There are no separate storage-choice rows. The default leaves **2 GB free inside macOS**,
subject to APFS's reported hard minimum. The preferred-size recommendation does
not impose an additional reserve. Selecting exactly the existing free extent does
not resize macOS. Continue is disabled for an undersized Linux allocation; a
separate capacity check reports when the maximum available space is insufficient.
These invalid-state presentations still need a design pass. UEFI/bootloader-only modes retain their stub/ESP-only layouts
and leave the rest free for a future OS.

The current developer-gated board screen is an unapproved placeholder awaiting a
design pass; its presentation and entry flow are tracked in the exception-state
inventory. Board gating remains in place pending that design work.

## Board support and firmware qualification

Boards use their product numbers throughout the app, API and source files.
All ten M4-family boards except the iMacs have installer profiles: `j575c`,
`j604`, `j614c`, `j614s`, `j616c`, `j616s`, `j713`, `j715`, `j773g` and
`j773s`. The existing `j700` Neo profile is retained. Only `j773g`, `j700`
and `j616c` retain the Alpha label; every other board is marked **Untested**
in the GUI, TUI and shared presentation data. This records the requested
hardware-testing status separately from successful IPSW extraction tests.
`j623` and `j624` (both M4 iMacs) remain unsupported, including in developer mode.
See [M4 board support](docs/m4-boards.md) for exact hardware identities, radio
modules, extraction coverage and qualification commands.
All M4 boards use the qualified 26.6.2 restore and require system firmware
26.6.2 or later. The minimum running macOS version remains 26.5.
The j700 hardware match is `j700ap`, chip `0x8140`, board `0x64`.
Enable Developer Options and select Allow unsupported Macs in the GUI, or pass
`--developer` in the TUI/CLI. This enables only compiled experimental profiles;
an unknown board still needs its own profile and firmware qualification.
`--no-developer` explicitly disables it, including on a development channel.

Unknown boards show a dedicated unsupported-board screen before authorization or
downloads. Developer-only boards show an explanation and a Developer Options
button. Developer mode never bypasses device, chip, board ID or firmware checks.
The JSON Lines API exposes the same read-only `checkBoardSupport` method, and
board errors include a structured `boardSupport` object with the reason, product
number, hardware identity and available boards.

To add a board, add **one or two files**:

1. `Sources/GravityCore/Boards/Profiles/J<number>.swift`, defining
   `enum J<number>` with `static let profile: BoardProfile`. Set the lowercase
   product number as `id`, exact hardware match, restore pins, boot assets,
   presentation details and any storage policy in that profile. Use
   `availability: .developer` until support is ready for normal users.
2. If its firmware needs different handling, add `Boards/J<number>Firmware.swift`
   implementing `BoardFirmwareLoading`. Existing loaders can be reused.

The SwiftPM `BoardDiscovery` plugin automatically registers every profile file.
There is no central board list or per-board change to the package manifest,
installer engine, GUI or TUI. Presentation gets its product number directly from
the profile ID. Shared restore definitions can be reused or a new restore can be
declared in the board's profile file. CDN image metadata and bundled boot assets
still need to match the board, and hardware support needs device qualification.
Developer selection is saved for recovery finalization, so the second stage
retains the choice made when installing.

The j713 firmware loader is ported from the Python `air-j713` branch
(`f54140e`). It includes all 22 Garden Wi-Fi firmware/configuration variants,
both AMKOR and USI Bluetooth binaries and patch tables, the j713 trackpad, and
the existing kernelcache ASMedia extraction. Its radio calibration is carried
through the Apple device tree; it does not use the j773g factory-calibration
collector or package ISP/ALS uploads or open firmware. Collection and saved
archive rebuilds must produce the same firmware outputs. The Linux scripts
consumer needs its matching `profiles/j713.py`, and CDN images must explicitly
list `j713` in `supported_boards` (or `j713ap` in `supported_devices`).
The port also preserves boot-variable extraction when the stage1 binary has
the appended Graviton (or legacy m1n1) boot logo, so repair and bootloader upgrades retain the EFI
identifiers.

The j700 collector packages MT7932 firmware, the MT793B B1 upload payload and
IMX558 camera setfile. It archives factory BWC2 data, AID44 audio tuning and
selected restore firmware for later rebuilds. Resident AOP/PMP/ISP/DCP/GPU
firmware is supplied by the selected restore and iBoot, not uploaded by the
installer firmware package.

ISP table extraction uses one shared Swift collector, with format and SHA-256
pins declared by each board. J700 reads `appleh16camerad` from local macOS and
keeps the existing `neo-board-data/apple/isp_1925_03XX.dat` archive path used by
the Linux scripts. The J616c template is also selected explicitly by the four Pro/Max laptop
profiles; module-specific camera calibration remains separate.
See [ISP extraction and qualification](docs/isp-data.md) for pins, provenance,
and the hardware-independent extraction/rebuild test.

The j700 loader reads its BWC2 factory record from
`/System/Volumes/Hardware/FactoryData/System/Library/Caches/com.apple.factorydata`
and its Wi-Fi MAC from the live device tree. It validates the OCA2 section table,
checks section checksums/bounds, and generates the Linux startup calibration and
operating precal caches locally. No captured files or calibration in the app
bundle are required. The current operating bank deliberately follows the Linux
driver's qualified 6 GHz group 28 policy; it does not claim general channel
coverage. The original factory record is saved in the private firmware archive
so rebuilds do not depend on macOS still being available.

The packaged executable can qualify collection without installing:

```sh
"Gravity Installer.app/Contents/MacOS/gravity-installer" \
  --developer \
  --handoff-bundle "$HOME/neo-handoff"
```

An optional `--ipsw URL_OR_PATH` selects a locally cached copy of the qualified
restore. The profile still enforces the restore identity and recovery hashes.
Only localhost HTTP is allowed for development; other downloads require HTTPS.

This command does not partition disks or register a boot object. It produces
`firmware.tar`, `firmware.cpio`, `all_firmware.tar.gz`, a manifest and handoff
metadata. Success requires an archive-only rebuild to reproduce all three
firmware outputs byte for byte. Do not confuse this with qualification of
native Linux boot, OS installation, suspend or all wireless operating modes.
OS choices come from the live CDN image metadata.

The Linux `gravity-fwextract` consumer and its update wrapper are maintained in
`GravityLinux/scripts`. The retired installer repository is not required.
j700 requires the version that understands `neo-wifi`, `neo-board-data` and
C1FE trackpad firmware; older j773g-only consumer RPMs cannot update its package.
The Linux consumer reuses the radio caches generated locally by Swift and
validates them against the saved factory record. macOS requires no Python.
The archive contract and paired integration-test instructions are documented
in that repository's `docs/swift-firmware-handoff.md`. Synthetic exports for
those tests can be generated with:

```sh
GRAVITY_FIRMWARE_COMPAT_FIXTURES=/tmp/gravity-firmware-fixtures \
  ./test.sh --filter exportLinuxFirmwareCompatibilityFixtures
```

## Legal

Licensed under the GPL 2.0. This is a from scratch rewrite, but the existing
Python/CLI based Asahi installer under the MIT license was used as a reference.
Upstream attribution is retained in the existing [LICENSE](LICENSE) file and
included in the app's copy of that file.

Artwork, the bootloader submodule, and embedded design fonts retain their own
licenses.

## Publishing stage1

Publish the qualified stage1 and its matching checksum at:

```
https://cdn.gravitylinux.org/boot/graviton.bin
https://cdn.gravitylinux.org/boot/graviton.bin.sha256
```

The checksum can be a bare SHA-256 or the output of `shasum -a 256 graviton.bin`.
These are separate CDN assets, outside the installer archive. Prepare them from
an existing qualified binary with:

```sh
GRAVITON_STAGE1=/absolute/path/to/qualified/graviton.bin sh tools/build-stage1.sh
```

Without `GRAVITON_STAGE1`, that tool builds the bootloader submodule with the existing
`RELEASE=1 CHAINLOADING=1 NO_DISPLAY=1` configuration and appends the Gravity logo.
It writes `releases/boot/graviton.bin` and its checksum for upload. It does not publish
anything. Keep the binary and checksum consistent when publishing; a mismatch
stops before any partition changes. Board-specific paths use
`/boot/<BoardBootAssets.directory>/<boot_object>` and the corresponding `.sha256`.

Stage1 is fetched only after installation is confirmed, before partition changes,
then its verified bytes are reused to build `boot.bin`. Bootloader upgrades fetch
and verify stage1 before changing the installed startup files, preserving the
existing boot variables. Repair keeps the existing object. 1TR uses the saved
`boot.bin` offline and never fetches stage1.

## Defining an OS release

Publish an entry in `os_list` in
[GravityLinux/installer-data](https://github.com/GravityLinux/installer-data),
then publish that JSON to `/installer/installer_data.json` on the CDN. GitHub
changes alone do not publish CDN objects. The existing format includes `name`,
`package`, `boot_object`, `next_object`, `supported_fw`, `partitions` and optional
`expert`. Set `install_mode` to `linux`, `uefi` or `bootloader` (omitting it means
`linux`). Relative packages resolve under the repository's `/os/`; absolute
HTTPS package URLs are also supported.

New images should set `supported_boards` to product numbers such as `["j700"]`,
or use `supported_devices` for exact device classes. All supplied selectors and
firmware constraints must match. Existing unscoped metadata is accepted only by
the original j773g profile, via its `acceptsUnscopedImages` compatibility setting.
It is never assumed compatible with j700 or another newly added board.

The installer validates image layouts before Review. Candidate IDs cover the
complete metadata and repository URL, so a changed image or layout requires a
new review when the privileged process checks the CDN again. Maintenance and
offline 1TR finalization do not depend on a live image listing. The generic
Bootloader only choice uses the bundled stage-1 binary and leaves the remaining
selected space free.
