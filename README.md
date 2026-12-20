# dakota-nvidia-580-zfs

A custom downstream [bootc](https://containers.github.io/bootc/) OCI image built on top of **[Bluefin Dakota](https://docs.projectbluefin.io/dakota/)** ([`projectbluefin/dakota`](https://github.com/projectbluefin/dakota)), adding **legacy NVIDIA 580.xxx proprietary drivers** and **OpenZFS**.

## Credits and Architecture

This repository is a fork of **[`lbssousa/dakota-nvidia-580`](https://github.com/lbssousa/dakota-nvidia-580)** by **Laércio de Sousa**, adapted to strip out hardware-specific tweaks (Dell Inspiron 5490 fingerprint/YubiKey/fish/printing patches) and integrate **OpenZFS** alongside the NVIDIA 580 driver.

Because published Bluefin Dakota images do not ship `/usr/lib/modules/<kver>/build` and boot with `lockdown=integrity`, compiling out-of-tree kernel modules downstream requires reconstructing the kernel build tree, extracting `vmlinux` from `vmlinuz` when uncompressed `vmlinux` is omitted (`scripts/extract-vmlinux.py`), extracting `Module.symvers`, verifying `struct module` ABI layout against `vmlinux` BTF, and signing every `.ko` with a MOK certificate. For the full technical deep-dive on how this mechanism works, refer to the original repository:
- **[`lbssousa/dakota-nvidia-580`](https://github.com/lbssousa/dakota-nvidia-580)**
- **[`projectbluefin/dakota`](https://github.com/projectbluefin/dakota)** ([Documentation](https://docs.projectbluefin.io/dakota/))

## What Is Included

Layered on top of `ghcr.io/projectbluefin/dakota:testing` (or `dakota-gaming:testing`):

- **NVIDIA Proprietary Driver (`580.xxx` legacy branch)**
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
- **Waydroid (`1.6.3`)**
  - Packaged from Fedora 44 (`waydroid`, `python3-gbinder`, `libgbinder`, `libglibutil`, and LXC CLI tools) into Dakota's multiarch layout (`/usr/lib/x86_64-linux-gnu` and `/usr/lib/python3.14/site-packages`).
  - Uses Dakota's built-in `CONFIG_ANDROID_BINDER_IPC_RUST` devices (`/dev/binder`, `/dev/hwbinder`, `/dev/vndbinder`), with `waydroid-container.service` enabled via systemd symlink (stripping Fedora's SELinux `context=` mount option and `binderfs` `ExecStartPre`).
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

## Switching & Secure Boot / MOK Enrollment

Dakota boots with `lockdown=integrity`, so the kernel refuses any out-of-tree module (`nvidia*.ko`, `spl.ko`, `zfs.ko`) unless its signing key is present in the kernel's trusted `.machine` keyring at boot.

1. **Switch to the image and reboot first** (so the `ujust` recipe and the MOK certificate `/usr/lib/dakota-nvidia-580-zfs/secure-boot/module-signing.der` are present on the system):

   ```bash
   sudo bootc switch ghcr.io/asormanni/dakota-nvidia-580-zfs:testing
   systemctl reboot
   ```

2. **Enroll both Secure Boot / MOK keys** (Dakota's key and `dakota-nvidia-580-zfs module signing key`, both queued with password `dakota`):

   ```bash
   ujust enroll-nvidia-secure-boot-key
   systemctl reboot
   ```

3. **Complete enrollment in MokManager** on the next boot: choose **Enroll MOK** → **Continue** → **Yes** → enter password `dakota` → **Reboot**.

4. **Ensure UEFI boots via `shimx64.efi` with Secure Boot enabled**:
   - Check `efibootmgr -v` to verify the active boot entry points to `\EFI\dakota\shimx64.efi`.
   - Enable **Secure Boot** in UEFI/BIOS (or use an OVMF `secboot` firmware with Secure Boot enabled in VMs). With Secure Boot disabled, firmware/shim may fail to propagate enrolled MOKs into the kernel's `.machine` keyring (and `mokutil --trust-mok` can fail with `Failed to delete MokListTrusted state`), causing `modprobe` to reject signed modules with `lockdown: modprobe: unsigned module loading is restricted`.

5. **Verify the status** after booting:

   ```bash
   ujust nvidia-secure-boot-status
   modinfo -F signer zfs spl nvidia
   lsmod | grep -E 'nvidia|zfs'
   ```

   Look for `NVIDIA key MOK: enrolled` and `Kernel keyring: key loaded at boot` (in a VM without an NVIDIA GPU passed through, `zfs` and `spl` will load while `nvidia` will stay unloaded).

## Waydroid

1. Initialize Waydroid once as root (e.g. `sudo waydroid init`, or `sudo waydroid init -s GAPPS`).
2. Launch the UI as your **normal user** (without `sudo`, so it connects to your Wayland session socket):

   ```bash
   waydroid show-full-ui
   ```

3. **If running inside a VM** without 3D hardware acceleration (symptom: the session starts, but the screen stays black), enable SwiftShader software rendering in `/var/lib/waydroid/waydroid_base.prop` and restart the container service:

   ```bash
   sudo tee -a /var/lib/waydroid/waydroid_base.prop <<'EOF'
   ro.hardware.gralloc=default
   ro.hardware.egl=swiftshader
   EOF
   sudo systemctl restart waydroid-container
   ```

## Testing in an Incus VM

When booting an installer ISO in an Incus VM, the Web UI may attach the ISO over `usb`, which can trigger write-protected media errors during boot/installation. Switch the ISO device bus to `virtio-scsi` from the CLI:

```bash
incus config device set <vm-name> <iso-device> io.bus=virtio-scsi
```

If an installer still requires a true optical CD-ROM drive (`media=cdrom`), remove the `disk` device and attach it via `raw.qemu` (`scsi-cd`) while the VM is stopped:

```bash
incus config device remove <vm-name> <iso-device>
incus config set <vm-name> raw.qemu="-drive file=/path/to/image.iso,if=none,id=cd0,media=cdrom,readonly=on -device scsi-cd,drive=cd0,bootindex=0"
```

### Exporting and Importing a VM

To back up or migrate an Incus VM (for example, when reinstalling the host from Bluefin Classic to Bluefin Dakota), stop the VM and export it to a portable archive (e.g. on an external drive or a preserved ZFS dataset):

```bash
incus stop <vm-name>
incus export <vm-name> /path/to/backup/<vm-name>.tar.zst --instance-only --compression=zstd
```

Useful flags:
- `--instance-only` — omits older snapshots to keep the archive smaller and faster.
- `--compression=zstd` (or `none`) — faster than the default `gzip`.
- `--optimized-storage` — uses the storage backend's native format (only use when source and target share the same pool type, e.g. ZFS → ZFS or Btrfs → Btrfs).

After initializing Incus on the target host (`incus admin init`), import the VM back:

```bash
incus import /path/to/backup/<vm-name>.tar.zst
# Optional: rename or target a specific storage pool
incus import /path/to/backup/<vm-name>.tar.zst <new-name> -s <storage-pool>
```

Check `incus config show <vm-name>` (e.g. network bridge names or `raw.qemu` entries) before starting it on the new host.

## Automated Updates & CI

All updates and rebuilds are handled directly by GitHub Actions workflows (no external bot required):

- **Unified dependency check (`.github/workflows/check-updates.yml`)** — runs daily at `11:37 UTC` (and on `workflow_dispatch`), checking all three upstream dependencies in sequence:
  1. `ghcr.io/projectbluefin/dakota:testing` digest (`ARG BASE_IMAGE`) via `skopeo inspect`;
  2. NVIDIA legacy `580.x` driver releases (`ARG NVIDIA_VERSION`, ignoring newer major branches such as `590`/`610`/`620`);
  3. OpenZFS stable releases (`ARG ZFS_VERSION`) via GitHub releases API.
  If any of the three changed (logical OR), it commits the updated `Containerfile` to `main` and triggers `build.yml` once via `workflow_call`.
- **Build & publish (`.github/workflows/build.yml`)** — builds the OCI image, verifies module ABI compatibility, signs kernel modules, pushes `:testing` to GHCR, signs with `cosign`, and attests an SPDX SBOM.
- **Stable promotion (`.github/workflows/promote-stable.yml`)** — manual (`workflow_dispatch`) retag of a verified `:testing` digest to `:stable`.
- **GHCR cleanup (`.github/workflows/cleanup-ghcr.yml`)** — runs weekly on Sundays at `04:00 UTC` to prune untagged GHCR package versions older than 30 days.

### Gitea Actions & Self-Hosted Rootless Runner

This repository primarily builds and publishes via **Gitea** (`gitea.asormanni.org`) while keeping `.github/` untouched and mirroring code to GitHub via a Gitea Push Mirror:

- **Self-contained Gitea workflow (`.gitea/workflows/check-and-build.yml`)** — runs daily at `03:00 UTC` (`04:00 CET`) and manually via `workflow_dispatch` (with an optional `force_build` boolean input). `push:` is commented out so manual commits do not trigger builds.
  - Checks `BASE_IMAGE`, `NVIDIA_VERSION` (locked to `580.x`), and `ZFS_VERSION` in sequence; if any changed (logical OR), commits the updated `Containerfile` with `[skip ci]` and runs a single build.
  - Uses `CONTAINER_HOST=unix:///var/run/docker.sock` and `podman --remote` so builds run on the host's native `overlay` storage and layer cache (avoiding slow nested `vfs` storage inside the job container).
  - Passes `IMAGE_REGISTRY=gitea.asormanni.org` (`Containerfile` and `scripts/configure-signing-policy.sh` default to `ghcr.io` for full GitHub compatibility), signs with `cosign`, and prunes container package versions older than 7 days via Gitea's REST API (preserving `:testing` and `:stable`).
- **Unprivileged rootless `act_runner` (Podman Quadlet)**:
  - Helper script for initial registration and manual updates: `scripts/run-gitea-runner.sh` (`--userns=keep-id`, `--cap-drop=ALL`, `--security-opt no-new-privileges`, `HOME=/data`, `XDG_CACHE_HOME=/data/.cache`, label `ubuntu-26.04:docker://catthehacker/ubuntu:act-26.04`).
  - `systemd --user` Quadlet units: `files/systemd/gitea-runner-data.volume`, `files/systemd/gitea-act-runner.container`, and `files/systemd/gitea-runner-config.yaml` (copied to `/data/config.yaml`, with `privileged: false`, `docker_host: "-"`, and `options: "--security-opt label=disable -v /run/user/1000/podman/podman.sock:/var/run/docker.sock"`).
  - To enable on the worker host:
    ```bash
    podman cp files/systemd/gitea-runner-config.yaml gitea-act-runner:/data/config.yaml
    mkdir -p ~/.config/containers/systemd
    cp files/systemd/gitea-runner-data.volume files/systemd/gitea-act-runner.container ~/.config/containers/systemd/
    systemctl --user enable --now podman.socket
    systemctl --user daemon-reload
    systemctl --user start gitea-act-runner
    ```
- **Required Gitea secrets** (**Settings → Actions → Secrets**): `MODULE_SIGNING_KEY`, `SIGNING_SECRET` (only the `PRIVATE KEY` block of `cosign.key`), `COSIGN_PASSWORD`, and `REGISTRY_TOKEN` (do not use the reserved `GITEA_` prefix; grant `write:repository` and `write:package`).
- **Switching to the Gitea-hosted image**:
  ```bash
  sudo bootc switch gitea.asormanni.org/andrea/dakota-nvidia-580-zfs:testing
  ```

## Licensing

- **Repository files** (`Containerfile`, build scripts, configuration files): licensed under the **MIT License** — see [LICENSE](LICENSE).
- **Resulting OCI image components**: the built container image bundles third-party software under their respective licenses, including:
  - **Bluefin Dakota / Freedesktop SDK / Linux kernel** (GPLv2 and other open-source licenses)
  - **OpenZFS** (CDDL 1.0)
  - **NVIDIA Linux Graphics Driver** (NVIDIA Software License, proprietary)
  - **FUSE 2 (`fuse-libs`)** (LGPLv2.1)
  - **Waydroid / LXC / `libgbinder` / `libglibutil`** (GPLv3 / LGPLv2.1 / BSD-3-Clause)

  Note that combining CDDL-licensed OpenZFS kernel modules with the GPLv2 Linux kernel and proprietary NVIDIA drivers in a redistributed binary image has well-known license-compatibility considerations (CDDL vs. GPLv2). If you build this image for personal use, redistribution clauses do not apply; if you distribute pre-built images publicly, ensure you are comfortable with the licensing implications of each included component.
