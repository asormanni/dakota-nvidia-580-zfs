# dakota-nvidia-580-zfs

A custom downstream [bootc](https://containers.github.io/bootc/) OCI image built on top of **[Bluefin Dakota](https://docs.projectbluefin.io/dakota/)** ([`projectbluefin/dakota`](https://github.com/projectbluefin/dakota)), adding **legacy NVIDIA 580.xxx proprietary drivers** and **OpenZFS**.

## Credits and Architecture

This repository is a fork of **[`lbssousa/dakota-nvidia-580`](https://github.com/lbssousa/dakota-nvidia-580)** by **Laércio de Sousa**, adapted to strip out hardware-specific tweaks (Dell Inspiron 5490 fingerprint/YubiKey/fish/printing patches) and integrate **OpenZFS** alongside the NVIDIA 580 driver.

Because published Bluefin Dakota images do not ship `/usr/lib/modules/<kver>/build` and boot with `lockdown=integrity`, compiling out-of-tree kernel modules downstream requires reconstructing the kernel build tree, extracting `vmlinux` from `vmlinuz` when uncompressed `vmlinux` is omitted (`scripts/extract-vmlinux.py`), extracting `Module.symvers`, verifying `struct module` ABI layout against `vmlinux` BTF, and signing every `.ko` with a MOK certificate. For the full technical deep-dive on how this mechanism works, refer to the original repository:
- **[`lbssousa/dakota-nvidia-580`](https://github.com/lbssousa/dakota-nvidia-580)**
- **[`projectbluefin/dakota`](https://github.com/projectbluefin/dakota)** ([Documentation](https://docs.projectbluefin.io/dakota/))

## What Is Included

Layered on top of `ghcr.io/projectbluefin/dakota:testing` (or `dakota-gaming:testing`):

- **NVIDIA Proprietary Driver (`580.196.07` legacy branch)**
  - Kernel modules: `nvidia.ko`, `nvidia-uvm.ko`, `nvidia-modeset.ko`, `nvidia-drm.ko`, `nvidia-peermem.ko` (signed with this repository's MOK key).
  - Userspace libraries and utilities (`nvidia-smi`, EGL/GBM/Vulkan/GLX integration installed into Dakota's `/usr/lib/x86_64-linux-gnu` multiarch directory).
  - Boot configuration: `nouveau`/`simpledrm` blacklisting (`30-nvidia.toml`), `nvidia-device-nodes.service`, udev rules, and suspend/hibernate integration.
- **OpenZFS (`2.4.5`)**
  - Kernel modules: `spl.ko`, `zfs.ko` (ABI-verified against the target kernel's BTF and signed with the same MOK key).
  - Userspace tools and libraries: `zfs`, `zpool`, `zed`, `zdb`, `mount.zfs`, `libzfs`, `libzpool`, `libnvpair`, `libuutil` installed into Dakota's multiarch `libdir`.
  - Autoload & systemd integration: `/usr/lib/modules-load.d/zfs.conf` and enabled systemd symlinks for `zfs.target`, `zfs-import.target`, `zfs-import-scan.service`, `zfs-mount.service`, and `zfs-zed.service`.
  - *Scope note:* OpenZFS is provided for data pools, `/var/home` datasets, Incus/QEMU storage, and `zfs send | zfs receive` workflows. **ZFS on Root** (booting `/` from ZFS via initramfs) is not included.
- **FUSE 2 (`libfuse.so.2`)**
  - Provided for legacy type-2 AppImages, delegating mounts to Dakota's setuid `/usr/bin/fusermount3`.
- **Utility `ujust` Recipes (`files/60-custom.just`)**
  - `ujust enroll-nvidia-secure-boot-key` — enrolls Dakota's Secure Boot key and this image's MOK certificate (`dakota-nvidia-580-zfs module signing key`).
  - `ujust nvidia-secure-boot-status` — checks Secure Boot, kernel lockdown, MOK enrollment, and loaded module status.
  - `ujust gnome-pure-toggle` — toggles between stock GNOME and Bluefin's desktop overrides.

## Building Locally

1. Generate a local MOK signing key pair (if not already present):

   ```bash
   ./scripts/module-signing-keygen.sh .local-keys/module-signing.key
   ```

   This writes the public certificate to `files/secure-boot/module-signing.crt` and keeps the private key in `.local-keys/module-signing.key` (gitignored).

2. Build the OCI image with Podman:

   ```bash
   podman build \
     --secret id=module_signing_key,src=.local-keys/module-signing.key \
     -t localhost/dakota-nvidia-580-zfs:testing .
   ```

   For an unsigned local test build (modules will not load under `lockdown=integrity`), pass `--build-arg ALLOW_UNSIGNED_MODULES=1`.

## Secure Boot / MOK Enrollment

Dakota boots with `lockdown=integrity` even when Secure Boot is disabled, so the kernel refuses unsigned modules. After switching to an image built with your key, enroll the MOK certificate once:

```bash
ujust enroll-nvidia-secure-boot-key
```

Then reboot and complete the enrollment in MokManager.

## Automated Updates & CI

All updates and rebuilds are handled directly by GitHub Actions workflows (no external bot required):

- **Base image updates (`.github/workflows/base-image-update.yml`)** — runs daily at `04:17 UTC` (and on `workflow_dispatch`), checks `ghcr.io/projectbluefin/dakota:testing` via `skopeo inspect`, updates `ARG BASE_IMAGE` in `Containerfile` when a new digest is published, and triggers `build.yml` via `workflow_call`.
- **NVIDIA 580.x driver updates (`.github/workflows/nvidia-driver-update.yml`)** — runs daily at `07:23 UTC` (and on `workflow_dispatch`), tracks only the pinned `580.x` legacy branch (newer major branches such as `590`/`610` are only logged in the summary and never applied), updates `ARG NVIDIA_VERSION` in `Containerfile` when a new release is downloadable, and triggers `build.yml` via `workflow_call`.
- **Build & publish (`.github/workflows/build.yml`)** — builds the OCI image, verifies module ABI compatibility, signs kernel modules, pushes `:testing` to GHCR, signs with `cosign`, and attests an SPDX SBOM.
- **Stable promotion (`.github/workflows/promote-stable.yml`)** — weekly retag of the verified `:testing` digest to `:stable`.

## Licensing

- **Repository files** (`Containerfile`, build scripts, configuration files): licensed under the **MIT License** — see [LICENSE](LICENSE).
- **Resulting OCI image components**: the built container image bundles third-party software under their respective licenses, including:
  - **Bluefin Dakota / Freedesktop SDK / Linux kernel** (GPLv2 and other open-source licenses)
  - **OpenZFS** (CDDL 1.0)
  - **NVIDIA Linux Graphics Driver** (NVIDIA Software License, proprietary)
  - **FUSE 2 (`fuse-libs`)** (LGPLv2.1)

  Note that combining CDDL-licensed OpenZFS kernel modules with the GPLv2 Linux kernel and proprietary NVIDIA drivers in a redistributed binary image has well-known license-compatibility considerations (CDDL vs. GPLv2). If you build this image for personal use, redistribution clauses do not apply; if you distribute pre-built images publicly, ensure you are comfortable with the licensing implications of each included component.
