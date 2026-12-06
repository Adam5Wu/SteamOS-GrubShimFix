# SteamOS-GrubShimFix

Standalone patched SteamOS GRUB (`grubx64.efi` + matching `x86_64-efi` modules including `steamenv.mod`) that fixes boot failures when chainloading SteamOS from `shimx64.efi` with MOK Secure Boot validation disabled (`mokutil --disable-validation` / `MokSBState = 1`) on a Secure Boot-enabled UEFI system.

## Background & Root Cause

* **Regression in GRUB 2.14:** Upstream commit [`ed7e053a`](https://gitlab.freedesktop.org/gnu-grub/grub/-/commit/ed7e053a362afa9b563f26d9009097fa732c10b1) (*"efi/sb: Add support for the shim loader protocol"*) moved shim protocol probing (`shim_loader` / `shim_lock`) inside `grub_shim_lock_verifier_setup()`, which returns early when `grub_efi_get_secureboot()` sees `MokSBState == 1`. As a result, GRUB leaves both shim protocols `NULL` and falls through to UEFI firmware's raw `BootServices->LoadImage()` when booting the Linux kernel — and the firmware (which still has hardware Secure Boot enabled) rejects the unsigned SteamOS kernel with `error: cannot load image`.
* **Upstream Fix:** Fixed in upstream GNU GRUB commit [`089d0567`](https://gitlab.freedesktop.org/gnu-grub/grub/-/commit/089d0567cee02464268cfc1c29830ab12dd17e68) ([MR !16](https://gitlab.freedesktop.org/gnu-grub/grub/-/merge_requests/16), *"efi/sb: Fix boot failure when shim validation is disabled"*, released in GRUB 2.16).
* **SteamOS Status:** SteamOS 3.9 (`grub 2:2.14-1.6`) and SteamOS 3.10 / `holo-main` (`grub 2:2.14-1.8`) ship GRUB 2.14 without commit `089d0567`. This repository builds Valve's official `grub-2:2.14-1.8.src.tar.gz` (with all Valve patches including `steamenv.mod` and `search_part_uuid.mod`) plus commit `089d0567`.

## Release Artifacts

Each GitHub Release publishes:

1. **`grubx64.efi`** — Self-contained, UUID-free drop-in replacement for `/efi/EFI/steamos/grubx64.efi`:
   * Embeds `steamenv` and all SteamOS boot/UI modules (see [`config/embedded-modules.txt`](config/embedded-modules.txt)) so `insmod steamenv`, `insmod linux`, `insmod gzio`, etc. are satisfied directly from memory — avoiding ABI mismatches against SteamOS's stock `/boot/grub/x86_64-efi/linux.mod` (commit `089d0567` replaces the exported kernel symbol `grub_efi_get_secureboot` with `grub_efi_get_secureboot_real`).
   * Uses a minimal memdisk early config ([`config/early-grub.cfg`](config/early-grub.cfg)) that sets `prefix=$cmdpath` and loads `$cmdpath/grub.cfg` — no hardcoded root partition UUID required — and bundles `fonts/unicode.pf2` inside `(memdisk)/fonts/unicode.pf2` so `loadfont unicode` works cleanly with zero missing-font warnings on single-file installs.
   * Embeds valid SBAT metadata (`sbat,1`, `grub,6`, `grub.steamos-shimfix,1`).
2. **`grub-x86_64-efi-modules.tar.gz`** — Full matching `x86_64-efi/` modules directory (including `steamenv.mod`, `linux.mod`, `search_part_uuid.mod`, `kernel.img`, `moddep.lst`) plus `fonts/unicode.pf2`, in case you need extra non-embedded modules or fonts alongside `grubx64.efi`.
3. **`SHA256SUMS`** & **`BUILD_MANIFEST.txt`** — Checksums and provenance metadata.

## Installation (Drop-in Replacement)

No rootfs unlock (`steamos-readonly disable`) or `pacman` replacement is required.

1. Download `grubx64.efi` (and optionally `grub-x86_64-efi-modules.tar.gz` and `SHA256SUMS`) from the latest [GitHub Release](https://github.com/Adam5Wu/SteamOS-GrubShimFix/releases).
2. Verify checksums:
   ```bash
   sha256sum -c --ignore-missing SHA256SUMS
   ```
3. Back up your existing `/efi/EFI/steamos/grubx64.efi` and replace it with the patched `grubx64.efi`:
   ```bash
   sudo cp /efi/EFI/steamos/grubx64.efi /efi/EFI/steamos/grubx64.efi.bak
   sudo cp grubx64.efi /efi/EFI/steamos/grubx64.efi
   ```
   *(If SteamOS cannot currently boot, you can perform this file copy from Windows, another Linux OS, or a recovery USB by mounting the SteamOS `efi-A` / `efi-B` FAT partition.)*
4. *(Optional)* If your `grub.cfg` loads additional modules not in [`config/embedded-modules.txt`](config/embedded-modules.txt):
   ```bash
   sudo tar -xzf grub-x86_64-efi-modules.tar.gz -C /efi/EFI/steamos/
   ```

> **Note on SteamOS A/B Updates:** When SteamOS applies an OS update, `rauc` / `holo-finalize-install` regenerates `/efi/EFI/steamos/grubx64.efi` on the newly updated slot from Valve's stock GRUB package. Until Valve integrates commit `089d0567` or upgrades to GRUB 2.16+, re-copy the patched `grubx64.efi` onto the updated slot's EFI partition after OS updates.

## How It Is Built

The GitHub Actions workflow ([`.github/workflows/build.yml`](.github/workflows/build.yml)) runs inside an `archlinux:base-devel` container:

1. Downloads Valve's official `grub-2:2.14-1.8.src.tar.gz` from `steamdeck-packages.steamos.cloud` and verifies its pinned SHA256 checksum ([`config/steamos-grub.env`](config/steamos-grub.env)).
2. Rewrites the bundled `grub` and `gnulib` bare git mirrors to local `file://` sources so `makepkg` builds completely offline against Valve's exact source commits.
3. Injects [`patches/steamos-9001-efi-sb-Fix-boot-failure-when-shim-validation-is-disabled.patch`](patches/steamos-9001-efi-sb-Fix-boot-failure-when-shim-validation-is-disabled.patch) (exact upstream commit `089d0567`) into Valve's `PKGBUILD` and builds `x86_64-efi` with `makepkg`.
4. Invokes the newly built `grub-mkimage` to produce standalone `grubx64.efi`, packages `x86_64-efi/` + `fonts/unicode.pf2`, and runs [`scripts/verify-artifacts.sh`](scripts/verify-artifacts.sh) to validate PE32+ headers, `.sbat`, embedded early config, `steamenv` commands, `kernel.img` fix symbols, and `linux.mod` ABI alignment.

A weekly monitor workflow ([`.github/workflows/monitor-upstream.yml`](.github/workflows/monitor-upstream.yml)) checks Valve's `holo-main` mirror and opens a GitHub Issue if Valve publishes a newer GRUB package or finally integrates the upstream fix.

## License

GNU General Public License v3.0 or later ([`LICENSE`](LICENSE)), matching GNU GRUB.
