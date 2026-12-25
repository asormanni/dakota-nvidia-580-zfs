# syntax=docker/dockerfile:1.7
#
# Custom Dakota image for one specific notebook, the Dell Inspiron 14
# 5490 (regulatory model P116G): proprietary NVIDIA driver on the legacy
# 580.xxx branch (its GeForce MX230 is a Pascal GP108M, no longer
# supported by the official dakota-nvidia / dakota-nvidia-gaming
# variants, which track the newer branch, ~610.x/615.x as of 2026) +
# the lbssousa/libfprint fork (for its Goodix 538d fingerprint reader)
# + Yubico's pam-u2f (YubiKey FIDO2/U2F PAM module +
# pamu2fcfg) + OpenSSH and GCR's ssh-agent patched for security key
# (FIDO) PIN/touch prompts + fish as the default login shell, baked in
# via downstream OCI image layering — not via forking the upstream
# BuildStream build.
# See README.md for the full reasoning (why downstream instead of a
# BuildStream fork) and known limitations.
#
# The published Dakota images do NOT expose a usable kernel build tree
# at /usr/lib/modules/<kver>/build — the symlink is there, but its
# target (/usr/src/linux-<kver>) is empty (see README.md, "Why
# /usr/lib/modules/<kver>/build is missing"). Upstream's own
# nvidia-drivers.bst never hits this because it builds inside
# BuildStream, where freedesktop-sdk.bst:components/linux.bst (or, for
# -gaming, elements/core/linux-ogc.bst) is staged as an ordinary
# build-dependency.
#
# The kernel-src-builder stage below reconstructs that same tree
# ourselves outside BuildStream: it fetches the matching upstream
# kernel source (vanilla kernel.org for the standard variant,
# OpenGamingCollective/linux.git for -gaming — auto-detected from the
# kernel version string) and configures it with the exact .config the
# running kernel was built with, which the runtime image DOES ship at
# /usr/lib/modules/<kver>/config. See scripts/build-kernel-src.sh and
# README.md for the full derivation and its residual risks.

# Latest release of the 580 branch, which is what this repo builds.
# Bumping WITHIN the branch is routine — the
# .github/workflows/check-updates.yml workflow checks daily for updates.
# Changing the branch (590/595/610/615 are all published too, and still
# list the notebook's Pascal MX230 as current) is not: the kernel-7.x
# workarounds in scripts/build-nvidia.sh would need re-deriving. The
# watcher therefore reports a newer branch without ever proposing it.
ARG NVIDIA_VERSION=580.196.11
ARG ZFS_VERSION=2.4.5

# Identity this downstream image reports as, in place of the upstream
# Dakota base it's layered on. Rewritten in the final stage below into
# both /etc/os-release's IMAGE_NAME/IMAGE_VENDOR/IMAGE_TAG/IMAGE_REF
# fields AND /usr/share/ublue-os/image-info.json. The latter is what
# actually matters for `uwelcome` (Dakota's login banner,
# github.com/projectbluefin/uwelcome, internal/system/system.go
# GetImageInfo()): it reads ONLY that JSON file for the "<oci-symbol>
# `<ref>:<tag>`" banner line, never the os-release fields — the
# os-release rewrite is kept as a Universal Blue convention other
# tooling may read, but image-info.json is the one that drives the
# banner. CI overrides IMAGE_NAME per matrix leg (standard vs
# "-gaming") — see .github/workflows/build.yml. IMAGE_TAG default
# matches what CI actually publishes on every build ("testing" on
# main; see README.md, "CI and automatic updates"): :stable is a
# later, unrelated registry retag of a past :testing digest, promoted
# weekly with no rebuild, so the image never gets built with
# IMAGE_TAG=stable — its self-reported identity correctly says
# "testing" even once viewed through the :stable tag, the same way
# upstream Dakota's own build always embeds "latest" as its
# OCI_IMAGE_VERSION regardless of which stream tag
# (:testing/:next/:stable) ends up pointing at it.
#
# The `next` branch overrides this to "next" and repins the two base
# digests below to the upstream :next images, so the two streams
# differ by nothing but these three ARG values.
ARG IMAGE_REGISTRY=ghcr.io
ARG IMAGE_NAME=dakota-nvidia-580-zfs
ARG IMAGE_VENDOR=asormanni
ARG IMAGE_TAG=testing

# ---------------------------------------------------------------------
# dakota-base — ALWAYS pinned by digest, never a floating tag ("stable"
# and "next" both change content over time). The NVIDIA module below is
# compiled against this exact image's kernel; if the digest changes
# without a rebuild, the result is a new kernel paired with a stale .ko
# (it won't load, or worse, it loads and is unstable). The
# .github/workflows/check-updates.yml workflow checks daily for a new
# digest on BASE_IMAGE, updates this file, and triggers build.yml.
#
# On `main` both pins track the upstream :testing images. On the `next`
# branch they track :next instead (GNOME rolling master), which is what
# makes that branch worth having: a new upstream base arrives there days
# before it reaches :testing, so the kmod gets exercised against a new
# kernel on the bleeding-edge stream instead of on the one machines
# track. Both branches keep the same ARG names, so build.yml's matrix
# needs no per-branch override — it reads whatever this file says.
#
# BASE_IMAGE is what FROM actually resolves below — the "standard"
# Dakota variant, built by default. BASE_IMAGE_GAMING isn't consumed
# by any FROM in this file: CI's build matrix
# (.github/workflows/build.yml) reads it straight out of this file and
# passes it as `--build-arg BASE_IMAGE=...` for the "-gaming" leg, so
# the gaming variant's kernel (the Open Gaming Collective/OGC kernel —
# see docs.projectbluefin.io/dakota) gets picked up with no
# Containerfile changes needed. Keeping both pins here, not only in
# the workflow, gives Renovate a single place to bump digests in.
# ---------------------------------------------------------------------
ARG BASE_IMAGE=ghcr.io/projectbluefin/dakota:testing@sha256:eeb2ab013ade6d675716d7d2c9a4995d23d8297286e428e1dcf6ca1c37d58fc7
ARG BASE_IMAGE_GAMING=ghcr.io/projectbluefin/dakota-gaming:testing@sha256:eaba6dc03f30db9122e5aa4e2f32d6bc3e8e725e518786f9baf48114a9828fa3
# ^ resolved via (re-run before every build — these drift):
#   skopeo inspect docker://ghcr.io/projectbluefin/dakota:testing | jq -r .Digest
#   skopeo inspect docker://ghcr.io/projectbluefin/dakota-gaming:testing | jq -r .Digest

FROM ${BASE_IMAGE} AS dakota-base

# ---------------------------------------------------------------------
# kernel-headers — extracts the three pieces of ground truth every
# stage below works from, straight out of this specific image:
#
#   /kernel-version        this image's kernel release string.
#   /kernel-config         the exact .config it was built with — what
#                          kernel-src-builder reconstructs a build tree
#                          from.
#   /kernel-module-abi.json  the authoritative layout of `struct module`,
#                          read out of the image's own
#                          /usr/lib/modules/<kver>/vmlinux .BTF section.
#                          nvidia-builder checks the modules it built
#                          against this, so a build tree that diverged
#                          from this kernel fails the build instead of
#                          the boot. See scripts/module-abi.py.
#   /kernel-module-symvers   a real Module.symvers, read out of that same
#                          vmlinux's __ksymtab/__kflagstab sections plus
#                          every module under /usr/lib/modules/<kver>/
#                          kernel/. This replaces the `make vmlinux` that
#                          kernel-src-builder used to run purely to
#                          produce one — a full kernel compile, for
#                          information the image already contains. See
#                          scripts/gen-module-symvers.py.
#
# Fails loudly and early if the image doesn't even ship the .config —
# that would mean Dakota's kernel packaging changed more deeply than the
# missing-build-tree issue this repo works around.
#
# Everything here runs with the base image's own tooling (python3 only —
# both scripts deliberately share a small ELF reader of their own,
# kernel_elf.py, rather than depending on bpftool, pahole or binutils
# being present in a runtime image).
# ---------------------------------------------------------------------
FROM dakota-base AS kernel-headers
COPY scripts/kernel_elf.py /kernel_elf.py
COPY scripts/extract-vmlinux.py /extract-vmlinux.py
COPY scripts/module-abi.py /module-abi.py
COPY scripts/gen-module-symvers.py /gen-module-symvers.py
RUN set -eux; \
    kver="$(basename "$(ls -d /usr/lib/modules/*/ | head -n1)")"; \
    echo "$kver" > /kernel-version; \
    if [ ! -f "/usr/lib/modules/$kver/config" ]; then \
        echo "ERROR: /usr/lib/modules/$kver/config is missing from this" >&2; \
        echo "Dakota image — can't reconstruct a matching kernel build" >&2; \
        echo "tree without the exact .config the running kernel used." >&2; \
        echo "See README.md, section 'Why /usr/lib/modules/<kver>/build" >&2; \
        echo "is missing'." >&2; \
        exit 1; \
    fi; \
    cp "/usr/lib/modules/$kver/config" /kernel-config; \
    if [ ! -f "/usr/lib/modules/$kver/vmlinux" ]; then \
        python3 /extract-vmlinux.py "/usr/lib/modules/$kver/vmlinuz" \
            "/usr/lib/modules/$kver/vmlinux"; \
    fi; \
    python3 /module-abi.py extract "$kver" \
        "/usr/lib/modules/$kver/vmlinux" /kernel-module-abi.json; \
    python3 /gen-module-symvers.py "/usr/lib/modules/$kver" /kernel-module-symvers

# ---------------------------------------------------------------------
# kernel-src-builder — Fedora used only as a build environment;
# reconstructs a real /lib/modules/<kver>/build tree (Makefile,
# headers, scripts, objtool) from upstream kernel source + the exact
# .config extracted above, via scripts/build-kernel-src.sh. See that
# script and README.md for the full rationale.
#
# Uses Fedora 44's own gcc/binutils, as nvidia-builder below does too
# (see that stage's comment on why): this stage compiles
# no kernel code at all any more. `modules_prepare` generates headers and
# builds host tools (scripts/, objtool) that never ship and never run on
# the target, so which compiler produced them doesn't matter.
#
# The .config this stage reconciles is a different matter entirely: it
# decides the layout of `struct module`, which every module compiled
# against the resulting tree bakes into its own
# .gnu.linkonce.this_module relocations. Get it wrong and the modules
# compile, link, and pass vermagic, then fail to load. That's why
# build-kernel-src.sh aborts on any option `make olddefconfig` silently
# changes, and why the package list below is ABI-relevant rather than
# merely sufficient to compile.
# ---------------------------------------------------------------------
FROM fedora:44 AS kernel-src-builder
# dwarves (i.e. pahole) is not a nicety here — leaving it out silently
# changes the module ABI. CONFIG_DEBUG_INFO_BTF `depends on
# PAHOLE_VERSION >= 122`, and scripts/pahole-version.sh reports 0 when
# pahole isn't on PATH, so `make olddefconfig` quietly drops Dakota's
# shipped CONFIG_DEBUG_INFO_BTF=y along with CONFIG_DEBUG_INFO_BTF_MODULES=y.
# The latter contributes 24 bytes to `struct module` (btf_data_size,
# btf_base_data_size, btf_data, btf_base_data) between its `init` and
# `exit` members, so without pahole every NVIDIA module builds cleanly
# and then refuses to load at boot with "x86/modules: Invalid relocation
# target, existing value is nonzero" / -ENOEXEC — its `exit` relocation
# pointing 24 bytes early, at source_list.prev. See README.md, "struct
# module layout must match the running kernel".
#
# Note that pahole is needed only so Kconfig keeps the option: nothing
# here runs `pahole -J`. This stage no longer builds vmlinux at all (see
# build-kernel-src.sh), which is why zlib/zstd/pkgconf — needed only to
# build tools/bpf/resolve_btfids during that link — are gone.
#
# openssl (the CLI) stays, for a different reason than it was originally
# added. It is no longer needed for certs/Makefile's gen_key rule, since
# nothing links a vmlinux to sign, but certs/Kconfig probes the binary
# directly:
#
#   config OPENSSL_SUPPORTS_ML_DSA
#           def_bool $(success, openssl list -key-managers | grep -q ML-DSA-87)
#
# Without the CLI that comes out different from Dakota's own .config, and
# build-kernel-src.sh's guard rightly refuses to build against a tree whose
# configuration silently drifted. (Found by actually running the stage, not
# by reading it.)
RUN dnf install -y gcc make bison flex bc elfutils-libelf-devel \
        openssl openssl-devel perl findutils diffutils ncurses-devel \
        dwarves git curl tar xz which hostname && \
    dnf clean all
COPY --from=kernel-headers /kernel-version /kernel-version
COPY --from=kernel-headers /kernel-config /kernel-config
COPY --from=kernel-headers /kernel-module-symvers /kernel-module-symvers
COPY scripts/build-kernel-src.sh /build-kernel-src.sh
RUN chmod +x /build-kernel-src.sh && \
    /build-kernel-src.sh "$(cat /kernel-version)" /kernel-config /out \
        /kernel-module-symvers

# ---------------------------------------------------------------------
# nvidia-libdir-probe — same idea as above, applied to NVIDIA and ZFS
# 64-bit library directory already used in the Dakota base image by
# finding libGL.so.1 (Mesa's, present in every variant), rather than
# assuming a distro-conventional path. `nvidia-installer` runs inside
# the plain fedora:44 nvidia-builder stage below, where the RHEL/Fedora
# convention (64-bit libs under /usr/lib64) holds — but Dakota/GNOME OS
# uses a Debian-style multiarch layout instead
# (/usr/lib/x86_64-linux-gnu, confirmed here the same way
# pam-u2f-probe confirmed /usr/lib/x86_64-linux-gnu/security below).
# Left uncorrected, the installer's own directory auto-detection (and
# its 32-bit-compat auto-detection, which sees Fedora's own multilib
# packages, not Dakota's — Dakota has no 32-bit multiarch directory at
# all) puts every NVIDIA .so under /usr/lib64 and /usr/lib, neither of
# which Dakota's ldconfig ever scans by default: the kernel module
# still loads fine, but nvidia-smi/nvidia-settings/anything else that
# dlopens libnvidia-ml.so.1 or libnvidia-cfg.so.1 fails outright. See
# README.md, "How the NVIDIA userspace libraries are installed".
# ---------------------------------------------------------------------
FROM dakota-base AS nvidia-libdir-probe
RUN set -eux; \
    so="$(find /usr/lib* -name 'libGL.so.1*' 2>/dev/null | head -n1)"; \
    if [ -z "$so" ]; then \
        echo "ERROR: libGL.so.1 not found in this Dakota base image." >&2; \
        echo "Can't determine the libdir NVIDIA's userspace libraries need to install into." >&2; \
        exit 1; \
    fi; \
    dirname "$so" > /nvidia-libdir; \
    echo "Found the runtime library dir at: $so (libdir: $(cat /nvidia-libdir))" >&2

# ---------------------------------------------------------------------
# nvidia-builder — Fedora used only as a build environment (dnf/gcc/
# make/kmod/...); nothing here ends up in the final image except what
# build-nvidia.sh explicitly packages into /out.
#
# The compiler and linker used to come from a toolchain-builder stage that
# built GCC 16.2.0 + binutils 2.47 from upstream source, at the pins
# freedesktop-sdk uses for Dakota's own kernel, because Fedora's own
# gcc/binutils were believed not to be good enough — the claim being that
# a micro-version of GCC drift made nvidia.ko fail at insmod with
# "Invalid relocation target, existing value is nonzero" in
# .gnu.linkonce.this_module.
#
# That diagnosis was wrong. The real cause was a `struct module` layout
# mismatch from a silently dropped .config option (see README.md,
# "`struct module` layout must match the running kernel"), now fixed and
# guarded structurally by scripts/module-abi.py. The from-source toolchain
# was the slowest step in every CI run and rested on that superseded
# explanation, so it was removed; `git log -- scripts/build-toolchain.sh`
# has it if it is ever needed back.
#
# What is verifiably true about the compiler check either way: nothing in
# this build distinguishes the two compilers.
#   - NVIDIA's own cc_sanity_check (kernel/conftest.sh) parses only
#     major.minor out of include/generated/compile.h's LINUX_COMPILER and
#     compares it to __GNUC__/__GNUC_MINOR__. Dakota's kernel GCC is
#     16.2.0 and Fedora 44's is 16.2.1: both are "16.2", so the check
#     passes with or without this stage, and cannot see a micro-version
#     drift at all.
#   - The tree's own CONFIG_CC_VERSION_TEXT is Fedora's, not Dakota's,
#     because `make olddefconfig` in kernel-src-builder recomputes it
#     from the compiler actually present there. Using Fedora's gcc here
#     therefore makes the module and the tree it is built against
#     self-consistent for the first time.
#
# What no check can settle is whether a module built by 16.2.1 against a
# kernel built by 16.2.0 loads and behaves. A local build compared the
# five resulting modules against the from-source-toolchain reference and
# found identical section sets, identical undefined-symbol sets and no
# unresolved externals — but codegen stays unobserved, and only real
# hardware answers it. See README.md, "Known limitations".
# ---------------------------------------------------------------------
FROM fedora:44 AS nvidia-builder
ARG NVIDIA_VERSION
# gcc/binutils now come from Fedora (the experiment above). python3 runs
# scripts/module-abi.py, which build-nvidia.sh invokes on the freshly
# built .ko files before packaging them.
RUN dnf install -y gcc binutils make kmod elfutils-libelf-devel \
        perl-interpreter python3 tar xz curl which && \
    dnf clean all
COPY --from=kernel-src-builder /out/ /kernel-src/
COPY --from=kernel-headers /kernel-version /kernel-version
COPY --from=kernel-headers /kernel-module-abi.json /kernel-module-abi.json
COPY --from=nvidia-libdir-probe /nvidia-libdir /nvidia-libdir
COPY scripts/kernel_elf.py /kernel_elf.py
COPY scripts/module-abi.py /module-abi.py
COPY scripts/build-nvidia.sh /build-nvidia.sh
RUN chmod +x /build-nvidia.sh && /build-nvidia.sh "${NVIDIA_VERSION}" /kernel-src /out "$(cat /nvidia-libdir)"

# ---------------------------------------------------------------------
# zfs-builder — compiles OpenZFS (kernel modules + userspace) against
# the reconstructed kernel tree and the Dakota runtime libdir.
# ---------------------------------------------------------------------
FROM fedora:44 AS zfs-builder
ARG ZFS_VERSION
RUN dnf install -y gcc binutils make autoconf automake libtool \
        pkgconf-pkg-config kmod elfutils-libelf-devel zlib-devel \
        libuuid-devel libblkid-devel openssl-devel systemd-devel \
        libudev-devel libaio-devel libattr-devel libtirpc-devel \
        curl tar xz zstd python3 && \
    dnf clean all
COPY --from=kernel-src-builder /out/ /kernel-src/
COPY --from=kernel-headers /kernel-version /kernel-version
COPY --from=kernel-headers /kernel-module-abi.json /kernel-module-abi.json
COPY --from=nvidia-libdir-probe /nvidia-libdir /nvidia-libdir
COPY scripts/kernel_elf.py /kernel_elf.py
COPY scripts/module-abi.py /module-abi.py
COPY scripts/build-zfs.sh /build-zfs.sh
RUN chmod +x /build-zfs.sh && /build-zfs.sh "${ZFS_VERSION}" /kernel-src /out "$(cat /nvidia-libdir)"

# ---------------------------------------------------------------------
# module-signer — signs both NVIDIA and ZFS kernel modules with this
# repo's module signing key, which users enroll as a MOK. Required, not
# optional: the Dakota base boots with lockdown=integrity even with
# Secure Boot off, and lockdown refuses unsigned modules.
# ---------------------------------------------------------------------
FROM fedora:44 AS module-signer
ARG ALLOW_UNSIGNED_MODULES=0
RUN dnf install -y openssl kmod && dnf clean all
COPY --from=nvidia-builder /out/ /out/
COPY --from=zfs-builder /out/ /out/
COPY --from=kernel-src-builder /out/ /kernel-src/
COPY --from=kernel-headers /kernel-version /kernel-version
COPY files/secure-boot/module-signing.crt /module-signing.crt
COPY scripts/sign-modules.sh /sign-modules.sh
RUN --mount=type=secret,id=module_signing_key,required=false \
    chmod +x /sign-modules.sh && \
    ALLOW_UNSIGNED_MODULES="${ALLOW_UNSIGNED_MODULES}" /sign-modules.sh \
        /out /kernel-src /module-signing.crt /run/secrets/module_signing_key

# ---------------------------------------------------------------------
# libfuse2 — the FUSE 2 library (libfuse.so.2) that AppImages built
# with the classic type-2 runtime dlopen to mount themselves. The base
# ships only FUSE 3 (libfuse3, fusermount3, with fusermount as a
# symlink to it), so those AppImages fail with "dlopen(): error loading
# libfuse.so.2". AppImages built with the newer static runtime need
# only fusermount, which the base already has.
#
# Only the library comes from Fedora's fuse-libs: it links nothing but
# libc, and mounts by exec'ing /usr/bin/fusermount, which fusermount3
# serves (same approach as Ubuntu's libfuse2t64 on a fuse3 system).
# Fedora's fusermount (FUSE 2) is NOT shipped: the base's setuid
# fusermount3 stays the only mount helper.
# ---------------------------------------------------------------------
FROM fedora:44 AS libfuse2-builder
RUN dnf install -y fuse-libs && dnf clean all && \
    install -D -m0755 /usr/lib64/libfuse.so.2.9.9 \
        /out/usr/lib/x86_64-linux-gnu/libfuse.so.2.9.9 && \
    ln -s libfuse.so.2.9.9 /out/usr/lib/x86_64-linux-gnu/libfuse.so.2

# ---------------------------------------------------------------------
# waydroid-builder — packages Waydroid, python3-gbinder, libgbinder,
# libglibutil, and the LXC CLI tools from Fedora 44 into Dakota's
# multiarch layout (/usr/lib/x86_64-linux-gnu and
# /usr/lib/python3.14/site-packages). Dakota's kernel already enables
# CONFIG_ANDROID_BINDER_IPC_RUST=y with built-in binder devices and
# ships Python 3.14, liblxc.so.1.8.0, dnsmasq, nft, and iptables.
# ---------------------------------------------------------------------
FROM fedora:44 AS waydroid-builder
RUN set -eux; \
    dnf install -y waydroid lxc && dnf clean all; \
    mkdir -p \
        /out/usr/bin \
        /out/usr/lib \
        /out/usr/lib/x86_64-linux-gnu \
        /out/usr/lib/python3.14/site-packages \
        /out/usr/lib/systemd/system \
        /out/usr/libexec/lxc \
        /out/usr/share/applications \
        /out/usr/share/dbus-1/system-services \
        /out/usr/share/dbus-1/system.d \
        /out/usr/share/desktop-directories \
        /out/usr/share/icons/hicolor/512x512/apps \
        /out/usr/share/lxc \
        /out/usr/share/metainfo \
        /out/usr/share/polkit-1/actions \
        /out/etc/lxc \
        /out/etc/xdg/menus/applications-merged; \
    cp -a /usr/bin/waydroid /usr/bin/lxc-* /out/usr/bin/; \
    cp -a /usr/lib/waydroid /out/usr/lib/; \
    cp -a /usr/lib64/libgbinder.so* /usr/lib64/libglibutil.so* /out/usr/lib/x86_64-linux-gnu/; \
    cp -a /usr/lib64/python3.14/site-packages/gbinder* /out/usr/lib/python3.14/site-packages/; \
    cp -a /usr/libexec/lxc/lxc-containers /usr/libexec/lxc/lxc-monitord \
        /usr/libexec/lxc/lxc-net /usr/libexec/lxc/lxc-user-nic /out/usr/libexec/lxc/; \
    cp -a /usr/share/lxc/lxc.functions /out/usr/share/lxc/; \
    cp -a /etc/lxc/default.conf /out/etc/lxc/; \
    cp -a /etc/xdg/menus/applications-merged/waydroid.menu /out/etc/xdg/menus/applications-merged/; \
    cp -a /usr/share/applications/Waydroid.desktop /usr/share/applications/waydroid.*.desktop /out/usr/share/applications/; \
    cp -a /usr/share/dbus-1/system-services/id.waydro.Container.service /out/usr/share/dbus-1/system-services/; \
    cp -a /usr/share/dbus-1/system.d/id.waydro.Container.conf /out/usr/share/dbus-1/system.d/; \
    cp -a /usr/share/desktop-directories/waydroid.directory /out/usr/share/desktop-directories/; \
    cp -a /usr/share/icons/hicolor/512x512/apps/waydroid.png /out/usr/share/icons/hicolor/512x512/apps/; \
    cp -a /usr/share/metainfo/id.waydro.waydroid.metainfo.xml /out/usr/share/metainfo/; \
    cp -a /usr/share/polkit-1/actions/id.waydro.Container.policy /out/usr/share/polkit-1/actions/; \
    sed -E -e 's/\bdev-binderfs\.mount\b//g' -e '/ExecStartPre=.*binderfs/d' \
        /usr/lib/systemd/system/waydroid-container.service \
        > /out/usr/lib/systemd/system/waydroid-container.service; \
    sed -i 's|opt_args = \["context=\\"system_u:object_r:waydroid_rootfs_t:s0\\""\]|opt_args = []|' \
        /out/usr/lib/waydroid/tools/helpers/mount.py; \
    python3 -m compileall -f /out/usr/lib/waydroid/tools/helpers/mount.py; \
    python3 -O -m compileall -f /out/usr/lib/waydroid/tools/helpers/mount.py

# ---------------------------------------------------------------------
# final — Dakota + all payloads, baked into the image. /usr is
# writable during the build (it only becomes read-only at runtime via
# composefs), so writing straight into it — including overwriting the
# stock libfprint files at their original path — works, unlike the
# /var/usrlocal workaround the runtime install (bluefin-initial-setup)
# needs.
# ---------------------------------------------------------------------
FROM dakota-base

ARG IMAGE_REGISTRY
ARG IMAGE_NAME
ARG IMAGE_VENDOR
ARG IMAGE_TAG

COPY --from=kernel-headers /kernel-version /kernel-version
COPY --from=module-signer /out/ /
COPY --from=libfuse2-builder /out/usr/ /usr/
COPY --from=waydroid-builder /out/ /
RUN ln -sf ../waydroid-container.service /usr/lib/systemd/system/multi-user.target.wants/waydroid-container.service
COPY files/nvidia-blacklist-nouveau.conf /usr/lib/modprobe.d/nvidia-blacklist-nouveau.conf

# Module options for nvidia.ko / nvidia-drm.ko, applied at load time.
# The PreserveVideoMemoryAllocations pair is what makes the suspend /
# hibernate units installed by build-nvidia.sh actually do something —
# without it /proc/driver/nvidia/suspend never exists, the driver vetoes
# kernel PM outright (nv_pmops_suspend returns -5) and the machine
# cannot sleep at all. Same content negativo17's nvidia-kmod-common RPM
# ships and projectbluefin/dakota ships, i.e. what Bazzite, Bluefin and
# BlueBuild all end up with via that RPM.
COPY files/nvidia-driver-params.conf /usr/lib/modprobe.d/nvidia.conf

# Explicit, ordered load of nvidia / nvidia-modeset / nvidia-drm /
# nvidia-uvm. Without this the modules only come in as a side effect of
# the `nvidia-drm.modeset=1` karg (the kernel's unknown_bootoption path
# calls request_module on it), which leaves the load order up to
# nvidia-drm.ko's depends= list and never loads nvidia-uvm at all.
COPY files/nvidia-modules-load.conf /usr/lib/modules-load.d/nvidia.conf

# Creates /dev/nvidia* before GDM. The load-bearing fix for the missing
# graphical environment: gnome-shell is unprivileged and cannot mknod,
# and nvidia-modprobe is deliberately not setuid here, so the nodes have
# to exist before the greeter's first EGL init. Same unit as projectbluefin/dakota's nvidia-device-nodes.bst.
COPY files/nvidia-device-nodes.service /usr/lib/systemd/system/nvidia-device-nodes.service

# udev equivalent, for the case the systemd unit can't cover: an
# unprivileged (rootless) container asking for the GPU has no privilege
# to mknod and nvidia.ko never creates the nodes. Ported from
# negativo17/nvidia-kmod-common's 60-nvidia.rules, the RPM that
# Bazzite, Bluefin and BlueBuild all install.
COPY files/60-nvidia.rules /usr/lib/udev/rules.d/60-nvidia.rules

# Enablement is baked as symlinks under /usr/lib/systemd/system, mirroring
# each unit's [Install] section — NOT shipped as a systemd preset. Presets
# are applied only by global-preset-all.service, gated on
# ConditionFirstBoot=yes, and per machine-id(5) a bootc/composefs boot is
# never a first boot (/etc/machine-id already holds a valid ID), so a
# preset leaves every unit disabled. Here that means no
# nvidia-device-nodes.service, hence no /dev/nvidiactl or /dev/nvidia0,
# hence gnome-shell SIGSEGV in cogl_renderer_is_hardware_accelerated and
# GDM giving up — while gdm.service stays active and `systemctl --failed`
# stays empty. Symlinks in the immutable /usr need no first-boot
# detection and survive `bootc switch`. See README.md, "Why the
# enablement is a symlink and not a preset".
#
# The sleep units are WantedBy the systemd-*.service they hook, not
# multi-user.target: linking them there would run nvidia-sleep.sh at boot.
RUN cd /usr/lib/systemd/system && \
    mkdir -p multi-user.target.wants \
             systemd-suspend.service.wants \
             systemd-hibernate.service.wants \
             systemd-suspend-then-hibernate.service.wants && \
    ln -s ../nvidia-device-nodes.service multi-user.target.wants/ && \
    ln -s ../nvidia-suspend.service systemd-suspend.service.wants/ && \
    ln -s ../nvidia-resume.service systemd-suspend.service.wants/ && \
    ln -s ../nvidia-hibernate.service systemd-hibernate.service.wants/ && \
    ln -s ../nvidia-resume.service systemd-hibernate.service.wants/ && \
    ln -s ../nvidia-suspend-then-hibernate.service systemd-suspend-then-hibernate.service.wants/ && \
    ln -s ../nvidia-resume.service systemd-suspend-then-hibernate.service.wants/

# ZFS module autoload and systemd unit enablement (symlinks in /usr,
# since presets do not run on bootc/composefs).
RUN set -eux; \
    mkdir -p /usr/lib/modules-load.d; \
    echo "zfs" > /usr/lib/modules-load.d/zfs.conf; \
    cd /usr/lib/systemd/system && \
    mkdir -p multi-user.target.wants zfs.target.wants zfs-import.target.wants && \
    ln -sf ../zfs.target multi-user.target.wants/ && \
    ln -sf ../zfs-import.target zfs.target.wants/ && \
    ln -sf ../zfs-mount.service zfs.target.wants/ && \
    ln -sf ../zfs-zed.service zfs.target.wants/ && \
    ln -sf ../zfs-import-scan.service zfs-import.target.wants/

# Kernel command-line args baked in via bootc's kargs.d mechanism
# (/usr/lib/bootc/kargs.d/*.toml — applied to the BLS entry bootc
# writes on every deployment, e.g. after `bootc switch`/`upgrade`).
#
# Two separate things, both only fixable from here:
#
# 1. nouveau grabbing the GPU before nvidia.ko ever gets a chance to:
#    the modprobe.d blacklist only takes effect once /usr is mounted,
#    but nouveau binds the PCI device earlier, inside the initramfs
#    (dracut honors rd.driver.blacklist= from the kernel command line
#    at that stage; `rhgb quiet` triggers early KMS, which is what
#    races nvidia.ko).
#
# 2. simpledrm claiming the framebuffer inside the initramfs, before
#    pivot_root, after which nvidia-drm cannot attach at all — symptom
#    is a black screen. initcall_blacklist= is the only lever, because
#    the GNOME OS initramfs is built upstream without knowledge of
#    NVIDIA and never consults our /usr/lib/modprobe.d. All three
#    reference implementations carry this argument for exactly that
#    reason: projectbluefin/dakota's nvidia-kargs.bst,
#    negativo17's nvidia-boot-update (CMDLINE_ARGS_ALWAYS_REMOVE), and
#    BlueBuild's setdrmvariables.sh.
#
# See files/nvidia-kargs.toml and README.md. Kargs only take effect on
# deployments created after this file lands in the image — a fresh
# `bootc switch`/`upgrade` is required, not just a reboot.
COPY files/nvidia-kargs.toml /usr/lib/bootc/kargs.d/30-nvidia.toml

# `ujust gnome-pure-toggle` and `ujust enroll-nvidia-secure-boot-key`.
COPY files/60-custom.just /usr/share/ublue-os/just/60-custom.just

# Rewrite this downstream image's identity into /etc/os-release,
# overwriting the upstream Dakota base's own IMAGE_NAME/IMAGE_VENDOR/
# IMAGE_TAG/IMAGE_REF fields (a Universal Blue os-release convention;
# kept in sync, though see below for what actually drives uwelcome's
# banner).
RUN set -eux; \
    sed -i \
        -e "s|^IMAGE_NAME=.*|IMAGE_NAME=\"${IMAGE_NAME}\"|" \
        -e "s|^IMAGE_VENDOR=.*|IMAGE_VENDOR=\"${IMAGE_VENDOR}\"|" \
        -e "s|^IMAGE_TAG=.*|IMAGE_TAG=\"${IMAGE_TAG}\"|" \
        -e "s|^IMAGE_REF=.*|IMAGE_REF=\"ostree-image-signed:docker://${IMAGE_REGISTRY}/${IMAGE_VENDOR}/${IMAGE_NAME}\"|" \
        /etc/os-release

# The actual fix for uwelcome's banner (the os-release rewrite above
# does NOT do it — see the ARG IMAGE_NAME comment near the top of this
# file): overwrite /usr/share/ublue-os/image-info.json, the file
# uwelcome's GetImageInfo() reads verbatim for the "<ref>:<tag>" line.
# Format mirrors what ublue-os/bluefin's build_files/base/00-image-info.sh
# generates (same field names/shape, confirmed by pulling the upstream
# Dakota base and cat'ing its own copy of this file).
RUN set -eux; \
    image_flavor="nvidia-580-zfs"; \
    case "${IMAGE_NAME}" in *-gaming) image_flavor="nvidia-580-zfs-gaming" ;; esac; \
    mkdir -p /usr/share/ublue-os; \
    printf '{\n  "image-name": "%s",\n  "image-flavor": "%s",\n  "image-vendor": "%s",\n  "image-ref": "ostree-image-signed:docker://%s/%s/%s",\n  "image-tag": "%s"\n}\n' \
        "${IMAGE_NAME}" "${image_flavor}" "${IMAGE_VENDOR}" "${IMAGE_REGISTRY}" "${IMAGE_VENDOR}" "${IMAGE_NAME}" "${IMAGE_TAG}" \
        > /usr/share/ublue-os/image-info.json

# Signing policy — mirrors lbssousa/bluefin's build_files/00-signing.sh
# and Dakota's own convention for verified registries (its shipped
# /usr/lib/pki/containers/ublue-os*.pub + registries.d/ublue-os.yaml).
# Requires images at ghcr.io/lbssousa to carry a valid cosign signature
# (CI signs every push — see .github/workflows/build.yml) before
# `bootc upgrade`/`podman pull` accepts them; without this, bootc
# reports "ostree-unverified-registry:" instead of
# "ostree-image-signed:" and applies unsigned images unchecked.
COPY cosign.pub /cosign.pub
COPY scripts/configure-signing-policy.sh /configure-signing-policy.sh
RUN chmod +x /configure-signing-policy.sh && \
    /configure-signing-policy.sh /cosign.pub "${IMAGE_VENDOR}" "${IMAGE_REGISTRY}" && \
    rm -f /cosign.pub /configure-signing-policy.sh

# Secure Boot / lockdown: both NVIDIA and ZFS modules only load once our
# certificate is enrolled as a MOK.
ARG ALLOW_UNSIGNED_MODULES=0
RUN set -eux; \
    test -x /usr/libexec/dakota-secure-boot; \
    test -f /usr/lib/dakota/secure-boot/shimx64.efi; \
    command -v mokutil; \
    test -f /usr/lib/dakota-nvidia-580-zfs/secure-boot/module-signing.der; \
    [ "${ALLOW_UNSIGNED_MODULES}" = 1 ] && exit 0; \
    kver="$(cat /kernel-version)"; \
    signer="$(openssl x509 -inform DER -noout -subject -nameopt multiline \
        -in /usr/lib/dakota-nvidia-580-zfs/secure-boot/module-signing.der \
        | sed -n 's/^ *commonName *= *//p')"; \
    while IFS= read -r ko; do \
        [ "$(modinfo -F signer "$ko")" = "$signer" ]; \
    done < <(find /usr/lib/modules/"$kver"/extra -name '*.ko' | sort)

# Post-install steps. depmod is our own addition (specific to having
# added an out-of-tree kernel module); ldconfig -r is the same step
# that Dakota's own docs/oci-assembly.md describes as "load-bearing —
# removing it breaks the image in ways that only show up after a
# bootc switch", needed here because we replaced libfprint-2.so and
# added new NVIDIA .so files and libfuse.so.2.
RUN kver="$(cat /kernel-version)" && \
    depmod -a "$kver" && \
    ldconfig -r / && \
    rm -f /kernel-version

# OpenZFS userspace: verify binaries and shared libraries resolve against the base.
RUN set -eux; \
    for f in /usr/bin/zfs /usr/bin/zpool /usr/bin/zed /usr/lib/x86_64-linux-gnu/libzfs.so; do \
        test -e "$f"; \
        if ldd "$f" | grep -q 'not found'; then ldd "$f" >&2; exit 1; fi; \
    done

# AppImage support: libfuse.so.2 must be in the loader cache (AppImages
# dlopen it by soname) and resolve against the base, and the fusermount
# it execs must still be the base's setuid fusermount3.
RUN set -eux; \
    ldconfig -p | grep -q 'libfuse\.so\.2 .*=> /usr/lib/x86_64-linux-gnu/libfuse\.so\.2$'; \
    if ldd /usr/lib/x86_64-linux-gnu/libfuse.so.2 | grep -q 'not found'; then \
        ldd /usr/lib/x86_64-linux-gnu/libfuse.so.2 >&2; exit 1; \
    fi; \
    [ "$(readlink -f /usr/bin/fusermount)" = /usr/bin/fusermount3 ]; \
    test -u /usr/bin/fusermount3

# Waydroid: verify LXC CLI, gbinder C extension, and waydroid CLI resolve against the base.
RUN set -eux; \
    for f in /usr/bin/lxc-start /usr/bin/lxc-attach /usr/bin/lxc-info \
             /usr/lib/x86_64-linux-gnu/libgbinder.so.1 \
             /usr/lib/x86_64-linux-gnu/libglibutil.so.1 \
             /usr/lib/python3.14/site-packages/gbinder.cpython-314-x86_64-linux-gnu.so; do \
        test -e "$f"; \
        if ldd "$f" | grep -q 'not found'; then ldd "$f" >&2; exit 1; fi; \
    done; \
    python3 -c 'import gbinder; print(gbinder.__file__)'; \
    ! grep -q 'waydroid_rootfs_t' /usr/lib/waydroid/tools/helpers/mount.py; \
    ! grep -q 'binderfs' /usr/lib/systemd/system/waydroid-container.service; \
    waydroid --version

RUN bootc container lint
