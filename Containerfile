# syntax=docker/dockerfile:1.7
#
# Custom Bluefin Dakota OCI image adding OpenZFS, FUSE 2 (AppImage support),
# and Waydroid — built via downstream OCI image layering on top of
# ghcr.io/projectbluefin/dakota:testing.
#
# Because published Dakota images do NOT expose a usable kernel build tree
# at /usr/lib/modules/<kver>/build and boot with lockdown=integrity, the
# stages below reconstruct the kernel build tree from upstream source and
# the shipped .config, extract vmlinux from vmlinuz when needed, build a
# real Module.symvers, verify struct module ABI layout against vmlinux BTF,
# and sign every out-of-tree .ko module with this repository's MOK key.

ARG ZFS_VERSION=2.4.5

# Image identity reported in /etc/os-release and /usr/share/ublue-os/image-info.json.
# IMAGE_REGISTRY defaults to ghcr.io for GitHub Actions compatibility; Gitea
# builds override it to gitea.asormanni.org.
ARG IMAGE_REGISTRY=ghcr.io
ARG IMAGE_NAME=dakota-zfs
ARG IMAGE_VENDOR=asormanni
ARG IMAGE_TAG=testing

# ---------------------------------------------------------------------
# dakota-base — ALWAYS pinned by digest. Out-of-tree ZFS modules are
# compiled against this exact image's kernel. Automated workflows
# (.gitea/workflows/check-and-build.yml and
# .github/workflows/check-updates.yml) bump this digest when upstream
# publishes a new :testing image and trigger a rebuild.
# ---------------------------------------------------------------------
ARG BASE_IMAGE=ghcr.io/projectbluefin/dakota:testing@sha256:5da6feec9b164e37f61398a56a6fc1ec9903b1c4665cd34a9850b83c3fcbd6f0
ARG BASE_IMAGE_GAMING=ghcr.io/projectbluefin/dakota-gaming:testing@sha256:56a37318c3110bebe6a286042896085e7f4ab4680ea003a14def7935d9aa013f

FROM ${BASE_IMAGE} AS dakota-base

# ---------------------------------------------------------------------
# kernel-headers — extracts ground truth straight out of dakota-base:
#   /kernel-version           kernel release string
#   /kernel-config            exact .config the kernel was built with
#   /kernel-module-abi.json   authoritative struct module layout (.BTF)
#   /kernel-module-symvers    real Module.symvers from vmlinux + modules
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
# kernel-src-builder — reconstructs /lib/modules/<kver>/build from
# upstream kernel source + the exact .config extracted above.
# dwarves (pahole) and openssl CLI are required so `make olddefconfig`
# does not silently drop CONFIG_DEBUG_INFO_BTF* or OPENSSL_SUPPORTS_ML_DSA.
# ---------------------------------------------------------------------
FROM fedora:44 AS kernel-src-builder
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
# libdir-probe — detects the multiarch 64-bit library directory used in
# dakota-base (/usr/lib/x86_64-linux-gnu) so ZFS userspace installs there.
# Checks explicit 64-bit paths in order so multilib images (dakota-gaming)
# never accidentally pick /usr/lib/i386-linux-gnu.
# ---------------------------------------------------------------------
FROM dakota-base AS libdir-probe
RUN set -eux; \
    for d in /usr/lib/x86_64-linux-gnu /usr/lib64 /usr/lib; do \
        if [ -e "$d/libGL.so.1" ]; then \
            echo "$d" > /runtime-libdir; \
            echo "Found the runtime library dir at: $d/libGL.so.1 (libdir: $d)" >&2; \
            exit 0; \
        fi; \
    done; \
    echo "ERROR: 64-bit libGL.so.1 not found in this Dakota base image." >&2; \
    echo "Can't determine the target multiarch libdir." >&2; \
    exit 1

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
COPY --from=libdir-probe /runtime-libdir /runtime-libdir
COPY scripts/kernel_elf.py /kernel_elf.py
COPY scripts/module-abi.py /module-abi.py
COPY scripts/build-zfs.sh /build-zfs.sh
RUN chmod +x /build-zfs.sh && /build-zfs.sh "${ZFS_VERSION}" /kernel-src /out "$(cat /runtime-libdir)"

# ---------------------------------------------------------------------
# module-signer — signs OpenZFS kernel modules with this repo's MOK key.
# Required because Dakota boots with lockdown=integrity even when
# Secure Boot is off.
# ---------------------------------------------------------------------
FROM fedora:44 AS module-signer
ARG ALLOW_UNSIGNED_MODULES=0
RUN dnf install -y openssl kmod && dnf clean all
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
# libfuse2-builder — provides libfuse.so.2 for legacy type-2 AppImages,
# delegating mounts to Dakota's setuid /usr/bin/fusermount3.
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
# final — Dakota + OpenZFS + FUSE 2 + Waydroid baked into /usr.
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

# Custom ujust recipes (gnome-pure-toggle, enroll-zfs-secure-boot-key,
# zfs-secure-boot-status).
COPY files/60-custom.just /usr/share/ublue-os/just/60-custom.just

# Enable Plymouth graphical boot splash on bootc deployments.
COPY files/50-plymouth-kargs.toml /usr/lib/bootc/kargs.d/50-plymouth.toml

# Enable mDNS (.local) hostname resolution via Avahi/nss-mdns so CUPS and
# ChairLift printer applications (e.g. chairlift-printer-hplip) can resolve
# .local addresses. Dakota ships libnss_mdns4_minimal.so.2 and enables
# avahi-daemon, but omits mdns4_minimal from nsswitch.conf.
RUN set -eux; \
    test -f /usr/lib/x86_64-linux-gnu/libnss_mdns4_minimal.so.2; \
    for f in /etc/nsswitch.conf /usr/share/factory/etc/nsswitch.conf; do \
        [ -f "$f" ] || continue; \
        if ! grep -q '^hosts:.*mdns4_minimal' "$f"; then \
            sed -i 's|^hosts:.*|hosts:          files mymachines mdns4_minimal [NOTFOUND=return] resolve [!UNAVAIL=return] myhostname dns|' "$f"; \
        fi; \
        grep -q '^hosts:.*mdns4_minimal \[NOTFOUND=return\] resolve' "$f"; \
    done

# Rewrite image identity into /etc/os-release and /usr/share/ublue-os/image-info.json.
RUN set -eux; \
    sed -i \
        -e "s|^IMAGE_NAME=.*|IMAGE_NAME=\"${IMAGE_NAME}\"|" \
        -e "s|^IMAGE_VENDOR=.*|IMAGE_VENDOR=\"${IMAGE_VENDOR}\"|" \
        -e "s|^IMAGE_TAG=.*|IMAGE_TAG=\"${IMAGE_TAG}\"|" \
        -e "s|^IMAGE_REF=.*|IMAGE_REF=\"ostree-image-signed:docker://${IMAGE_REGISTRY}/${IMAGE_VENDOR}/${IMAGE_NAME}\"|" \
        /etc/os-release

RUN set -eux; \
    image_flavor="zfs"; \
    mkdir -p /usr/share/ublue-os; \
    printf '{\n  "image-name": "%s",\n  "image-flavor": "%s",\n  "image-vendor": "%s",\n  "image-ref": "ostree-image-signed:docker://%s/%s/%s",\n  "image-tag": "%s"\n}\n' \
        "${IMAGE_NAME}" "${image_flavor}" "${IMAGE_VENDOR}" "${IMAGE_REGISTRY}" "${IMAGE_VENDOR}" "${IMAGE_NAME}" "${IMAGE_TAG}" \
        > /usr/share/ublue-os/image-info.json

# Configure container signature verification policy for cosign.
COPY cosign.pub /cosign.pub
COPY scripts/configure-signing-policy.sh /configure-signing-policy.sh
RUN chmod +x /configure-signing-policy.sh && \
    /configure-signing-policy.sh /cosign.pub "${IMAGE_VENDOR}" "${IMAGE_REGISTRY}" && \
    rm -f /cosign.pub /configure-signing-policy.sh

# Secure Boot / lockdown verification: ZFS modules must be signed by our MOK key.
ARG ALLOW_UNSIGNED_MODULES=0
RUN set -eux; \
    test -x /usr/libexec/dakota-secure-boot; \
    test -f /usr/lib/dakota/secure-boot/shimx64.efi; \
    command -v mokutil; \
    test -f /usr/lib/dakota-zfs/secure-boot/module-signing.der; \
    [ "${ALLOW_UNSIGNED_MODULES}" = 1 ] && exit 0; \
    kver="$(cat /kernel-version)"; \
    signer="$(openssl x509 -inform DER -noout -subject -nameopt multiline \
        -in /usr/lib/dakota-zfs/secure-boot/module-signing.der \
        | sed -n 's/^ *commonName *= *//p')"; \
    while IFS= read -r ko; do \
        [ "$(modinfo -F signer "$ko")" = "$signer" ]; \
    done < <(find /usr/lib/modules/"$kver"/extra -name '*.ko' | sort)

# Post-install steps: rebuild module dependency maps and linker cache.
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

# AppImage support: libfuse.so.2 must be in the loader cache and resolve against the base.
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
