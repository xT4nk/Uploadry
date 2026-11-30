# Changelog

All notable changes to the Uploadry lab are documented here.
The format follows [Keep a Changelog](https://keepachangelog.com/).

## [Unreleased]

### Fixed
- `build-x86-ova.sh`: the OVA is now **legacy-BIOS only**. The Ubuntu cloud image
  is hybrid BIOS+UEFI, so AWS/TryHackMe imported it as UEFI, and at 512 MB GRUB
  stopped with "EFI stub: ERROR: Failed to allocate usable memory for kernel" (every
  port `filtered`). The build removes the EFI partition and the EFI GRUB/shim
  packages, installs GRUB for i386-pc, and marks the OVF `firmware=bios`.
- `build-x86-ova.sh`: a single static netplan (`en*`/`eth*`, DHCPv4, no MAC) with
  cloud-init network config off, `ssh`/`apache2` enabled at boot, UFW allows 22/80.

### Security
- `provision.sh`: without `ROOT_PASS`, root gets no password and `PermitRootLogin no`
  (before: `root:changeme` over SSH). README explains how to set it.

## [1.0.0] — 2026-10-28

### Added
- Deliberately vulnerable "SnapShare" PHP web app (`webapp/`): info-disclosure
  via a leftover `config.php.bak`, and an upload filter that blacklists
  extensions but misses `.phtml` (MIME-type trusted from the client).
- Full chain: web foothold → `www-data` → credential reuse to `michael` →
  `sudo /usr/bin/find` GTFOBins privesc to root.
- `provision/provision.sh` — reproducible target build (Apache/PHP, user,
  sudo rule, flags, SSH), shared by every build path.
- Three ways to get the VM:
  - `lab.sh` + `lima/uploadry.yaml` — native arm64 run on Apple Silicon (Lima).
  - `build/build-x86-ova.sh` — x86-64 OVA for VirtualBox/VMware/TryHackMe.
  - `build/build-arm64-fusion.sh` — arm64 VMware Fusion VM for a Kali-vs-target lab.
- `README.md` with usage, a per-scenario requirements table, screenshots and a
  "What you'll learn" section.
- MIT `LICENSE`.

### Security
- Intended for isolated lab use only. Never expose the target to an untrusted
  network.
