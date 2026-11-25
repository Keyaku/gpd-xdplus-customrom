# scripts/

Two audiences live here.

## If you just want to install the ROM

Only one script matters, and it needs nothing but `adb`, `fastboot` and the release zip:

```sh
./scripts/install.sh lineage-18.1-<date>-UNOFFICIAL-xdplus.zip
```

It routes the device into TWRP, verifies the transfer by md5, installs, clears the boot control block and reboots. Read [`docs/INSTALL.md`](../docs/INSTALL.md) first — in particular, it cannot put TWRP onto a stock device, and it will drop Magisk unless you pass `--boot`.

**If the device has no TWRP, or does not boot at all**, that one cannot help you and `xdplus-preloader.sh` is where to go:

```sh
./scripts/xdplus-preloader.sh identify              # what is this device? read-only
./scripts/xdplus-preloader.sh backup ~/xdplus-backup
```

It talks to the MT8176 boot ROM, which answers on every power-up whether or not Android, TWRP, fastboot or the display work — **no SP Flash Tool, no Wine, no Windows drivers**, just [mtkclient](https://github.com/bkerler/mtkclient) and Python. Point `XDPL_MTKDIR` at a mtkclient checkout.

| Command | Does |
| --- | --- |
| `identify` | SoC, partition table, and whether the layout is `STOCK` or `XDPLUS`. `--board-check` also hashes `lk` to tell the new ("VR") board from the old one — which works on a device that cannot boot, unlike GPD's own build-number test. |
| `backup <dir>` | Dumps `proinfo`/`nvram`/`nvdata`/`protect1`/`protect2` plus `boot` and `recovery`. **Run this before anything else** — those five are unique to your unit and no download replaces them. |
| `restore <dir> <part>` | Writes one partition back. |
| `install <dir>` | Writes `boot`/`recovery`/`system`/`vendor` from a directory of images. |

⚠️ It never writes `preloader`, `seccfg` or the bootloader lock state, and there is no flag that makes it — those are the only writes on this device that cannot be undone.

⚠️ **Every session leaves the device parked in preloader mode**, which looks exactly like a brick: red LED, no adb, no fastboot, power button apparently dead. **Unplug the cable first**, then hold power ~10s. Budget one power cycle per operation.

✅ Reads and writes are both verified on hardware: a write landed byte-exactly and left every byte outside the written range untouched. ⚠️ `install --repartition` is the exception — writing the partition *table* is a different risk from writing a partition, and that one has not been executed.

| Flag | Effect |
| --- | --- |
| `--boot <img>` | `dd` this boot.img after the zip. Required to keep Magisk, since the zip writes `boot` itself. |
| `--wipe` | Factory reset before installing. Needed when coming from a different ROM or Android version. |
| `--keep-adb` | Stay in TWRP at the end instead of rebooting. |
| `--backup-dir <dir>` | Where a layout package's boot-chain copy goes (default `./xdplus-backup`). |
| `--restore-tee` | No zip: only put the stock TEE back (see below). |
| `--tee-backup <dir>` | The boot-chain copy to restore the TEE from. |
| `-y` | Skip the confirmation prompt. |

A partition-layout package (the release-4 installer from `mkinstall_r4.sh`, or the way back from `mkrestore_r3.sh`) is sent by ADB sideload rather than copied to internal storage, because it erases internal storage. It erases the whole device whatever `--wipe` says, refuses `--boot`, and if TWRP still sees the old partition table after the first pass, reboots to recovery and runs a second pass by itself.

Before sending a layout package it copies the device's boot chain to the PC: the partition table, the preloader, `tee1` and its stock mirror `tee2`, each hashed on the device and checked after the transfer. They go to `./xdplus-backup/<serial>/<time>/` (`--backup-dir` changes it), one folder per run, never overwritten, with `SHA256SUMS` and a `STATE` file saying whether `tee1` was stock. That copy is the way back to the stock TEE, so if it fails nothing is written.

After the way-back package, on a device that runs OP-TEE, it puts the stock TEE back before you install release 3, which needs it. `tee1` comes from the device's own stock mirror `tee2`, and the preloader from the oldest copy of this device's boot chain that was taken while its TEE was still stock. The script checks that the copy's `tee2` matches the device's. The writes run on the device by themselves, so a pulled cable cannot stop them halfway. Each one is read back, and if the preloader doesn't match, both are put back as they were. A device that was never switched is left alone. `--restore-tee` (no zip) does only this step, and `--tee-backup <dir>` picks the copy, for example the `xdplus-tee-backup-*` folder a TEE switch zip wrote.

## Optional: Widevine (Netflix and other DRM video)

The ROM ships no Widevine engine: it is a closed Google binary we cannot redistribute, so DRM-protected video apps report it as unsupported. If you want it, `widevine.py` fetches one from Microsoft's own servers (the arm64 vendor image of Windows Subsystem for Android, ~23 MB read out of the package), checks it against pinned hashes, and installs it. It needs `python3`, `7z` and KernelSU root on the device (`su` or adb as root): Android does not let the ROM's own security policy run code installed under `/data`, so `install` also adds a small KernelSU module (`xdplus_widevine`) holding just that one permission, and `remove` takes it out again.

```sh
./scripts/widevine.py fetch            # into ./widevine
./scripts/widevine.py install          # then reboot
./scripts/widevine.py remove           # to take it out again
```

It is L3 only: software decryption, so services stream at reduced resolution. The engine survives updates, since it lives on `/data`.

## If you want to build the ROM

These assume a full LineageOS 18.1 source tree. They read their paths from `env.sh`, which is **not** hardcoded to any machine — create `scripts/xdplus.env` (gitignored) and set at least:

```sh
XDROOT=/path/to/your/lineageos-18.1-tree
```

Other things worth setting there:
* `XDKSRC` (kernel tree).
* `XDBACKUPS` (where your boot/vendor images live; `env.sh` probes a couple of common layouts otherwise).
* `KOUT`/`TMPDIR` (kernel out-tree; must not be a small tmpfs).
* `NTFY_URL` / `NTFY_TOKEN`.

Those last two enable `xdnotify()`, defined in `env.sh` and called by `build.sh` on success and failure — handy for unattended builds. It is a **no-op unless `NTFY_URL` is set**, and it swallows its own errors so a dead notifier can never fail a build. Any ntfy-compatible endpoint works. Keep the URL and token in `xdplus.env`, never in a script.

| Script | Does |
| --- | --- |
| `env.sh` | Shared paths. Sourced by the others, never run directly. Picks the newest bacon zip automatically. |
| `build.sh` | Incremental `lunch` + `mka bacon`. Blocks until done; `BUILD-OK` / `BUILD-FAIL` in `$XDLOG`. Enables ccache when the host has one (`USE_CCACHE=0` opts out), and reports the DTB check on success. |
| `flash.sh` | Push the current zip to TWRP, install, clear BCB, reboot. Does not rebuild. **Refuses to flash if the built DTB differs from the shipped one** — the zip carries a boot.img and the MT8176 LK is unforgiving about the device tree. `XDDTB_FORCE=1` overrides when you mean it. |
| `bootcheck.sh` | Post-flash verdict: `BOOT-COMPLETED` / `FASTBOOT-FALLBACK` / `STUCK`, plus a diagnosis bundle on failure. On success it also prints `KERNEL-MATCH` / `KERNEL-MISMATCH` — `mka bacon` writes `boot.img` as well as `system`, and `build.prop` is not regenerated by every incremental build, so the kernel banner is the only trustworthy answer to "did my flash land". |
| `inject_vendor.sh` | Turn a plain bacon zip (system + boot only) into a vendor-writing distributable, then re-sign it. See the header comment for why `/vendor` cannot be built from source on this device. |
| `mkinstall_r4.sh` | Build the release-4 installer: one TWRP zip that rewrites the partition table from the release-3 layout (`system`, `vendor`, `cache`) to one `super`, then writes `super`, `boot` and `logo` (each checked) and formats `metadata`, `xdlog` and `userdata`. Given `--tee-zip` (a TEE switch zip built without vendor), it also moves the device from MediaTek's TEE to OP-TEE: the build's vendor has only the OP-TEE keymaster and gatekeeper. Every check runs before the first write, the TEE switch's included, so a preloader or `tee2` it doesn't know stops the install with nothing written. The switch itself runs after `super`, `boot` and `logo` read back. `--no-tee` is for units already switched. **Erases the device.** Flashing it again on the new layout installs the build without touching the table. |
| `mkrestore_r3.sh` | Build the way back: a TWRP zip that puts the release-3 partition table back and formats `cache` and `userdata`; a release-3 zip is flashed right after. On a unit switched to OP-TEE it says to run `install.sh --restore-tee` first (`install.sh` does that by itself after this zip). **Erases the device.** |
| `gpt_layout.sh` | What both zips use: reads the eMMC's partition table and rewrites it between the two layouts, keeping every GUID and other entry. Runs on a PC too: `gpt_layout.sh list <copy of the first 34 sectors>`. |
| `tee_switch_device.sh` | The update-binary of a TEE switch zip (MediaTek TEE → OP-TEE). It ships no MediaTek binary: the preloader is patched in place and `tee1` is built from the device's own `tee2`, each checked against hashes fixed when the zip was built. The release-4 installer runs it from `tee/switch.sh`. |

`env.sh` also exports `xddtb_check`, which compares the in-tree-built `wisky8176_tb_n.dtb` against the one extracted from the stock boot.img (`XDDTB_REF`). The reference is a private artifact and is not in this repo, so a missing one is a `DTB-SKIP`, never a failure.

`env.sh` exports `xdkernel_banner <image>`, which prints the `Linux version …` banner of any kernel image — an `Image.gz-dtb`, an `out/.../kernel`, or a whole `boot.img`. Useful on its own for identifying a pile of backup boot images.

| `ota_publish.sh` | Publish a built zip: `--github --dry-run` first, then `--github --push`. Uploads the zip as a release asset, merges the entry into `ota/xdplus.json` and commits it. ⚠️ **Refuses anything but a `user` build** — it reads the variant out of the zip's own `META-INF/com/android/metadata`, not out of the staging tree. ⚠️ **A/B: refuses a build without the `/data` guard**: its postinstall must refuse an update across the metadata-encryption line, read from the signed target-files beside the zip. |

`ota_publish.sh` writes the manifest the device actually fetches, the one named by `lineage.updater.uri` in the device tree's `system.prop`. Publishing to a different repo, branch or path is silent — no device will ever look there. The zip must also be signed with the key whose certificate is in the running device's `/system/etc/security/otacerts.zip`, or the Updater downloads it and then refuses to install it.

`inject_vendor.sh` needs a vendor image and the release signing keys. Neither is in this repo, and the keys never will be — point it at yours with `XDVENDOR_IMG` and keep `device/gpd/xdplus/keys/` gitignored.
