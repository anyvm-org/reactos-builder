#!/bin/bash
# beforeBuild hook -- build the install media this builder actually boots.
#
# Runs before setup(), which is the point of this hook point: it exists so a
# builder can generate build inputs on the fly (ubuntu-builder compiles its
# pinned QEMU here) instead of committing binaries to git.
#
# Three products, all under $VM_WORKDIR:
#
#   anyvmtd.exe    the Win32 telnet server from files/anyvmtd.c, cross
#                  compiled for i686. ReactOS has no remote-access server
#                  of its own, so the builder ships one. It is NOT put on
#                  the ISO -- hooks/host_installOpts.py injects it straight
#                  into the installed FAT volume after first stage, because
#                  the CD is detached for every boot after the install.
#
#   anyvminst.cmd  the in-guest registration script GuiRunOnce calls.
#
#   reactos.iso    the upstream bootcd remastered with \reactos\unattend.inf
#                  so setup runs unattended. This is written to exactly the
#                  path createVM() would download to, and createVM() skips
#                  its own download when the file already exists -- which is
#                  why VM_ISO_LINK (a .zip) is never fetched by the engine.
#
# Any failure here is fatal by design: run_hook() aborts the build on a
# non-zero host .sh hook, and continuing would boot the guest off whatever
# happened to be at build/reactos.iso.

set -euo pipefail

WORK="${VM_WORKDIR:-build}"
FILES="$(pwd)/files"
mkdir -p "$WORK"

# Version-scoped ON PURPOSE. With a bare "reactos-upstream.zip" the
# "already downloaded?" check below matches a zip left over from a
# DIFFERENT release, and the build then installs the wrong media while
# reporting success. Keep the release in the name so each one caches
# separately.
ZIP="$WORK/reactos-upstream-${VM_RELEASE}.zip"
UNPACK="$WORK/upstream"
OUT_ISO="$WORK/${VM_OS_NAME}.iso"

echo "=== reactos beforeBuild: host deps ==="
export DEBIAN_FRONTEND=noninteractive
sudo -E apt-get update -q
sudo -E apt-get install -y -q --no-install-recommends \
    unzip xorriso curl bzip2 gcc-mingw-w64-i686 gcc libc6-dev make

echo "=== reactos beforeBuild: cross-compiling anyvmtd.exe ==="
# -static so the guest needs no runtime DLLs beyond what ReactOS itself
# provides; -Wall -Wextra kept on because this binary is the whole remote
# channel and a silent miscompile would look like a boot failure.
i686-w64-mingw32-gcc -O2 -Wall -Wextra -static \
    -o "$WORK/anyvmtd.exe" "$FILES/anyvmtd.c" -lws2_32
cp "$FILES/anyvminst.cmd" "$WORK/anyvminst.cmd"
ls -l "$WORK/anyvmtd.exe"

echo "=== reactos beforeBuild: building busybox-w32 (guest tar for --sync tar) ==="
# ReactOS ships no archiver at all (no tar/zip; extrac32 is extract-only
# CAB and certutil is a -hashfile stub), so the tar sync method needs a
# guest-side tar and busybox-w32 provides one: a single static PE32,
# GPL-licensed like ReactOS itself, verified to run there (uname reports
# Windows_NT reactos 5.2 3790 i686).
#
# Built from the GitHub tag archive, not downloaded ready-made:
# frippery.org, where upstream publishes its binaries, answers many CI
# runners with HTTP 403 (2026-12-30: 5 of 6 jobs). The tag tree is
# byte-identical to frippery's busybox-w32-<ver>.tgz except for
# .frp_describe, which carries the version string and is written below.
BUSYBOX_VER="FRP-6075-g169694ebd"
# sha256 of the DECOMPRESSED tar stream: GitHub may regenerate a tag archive
# with different gzip bytes for the same files.
BUSYBOX_SRC_TAR_SHA256="c94864b78aca73131c2121999175ac35eabce1e5e84690ccf35f3f02a19e5c39"
BUSYBOX_SRC_URL="https://github.com/rmyorston/busybox-w32/archive/refs/tags/${BUSYBOX_VER}.tar.gz"
BB_TGZ="$WORK/busybox-w32-${BUSYBOX_VER}.tar.gz"
BB_TREE="$WORK/busybox-w32-${BUSYBOX_VER}"
bb_src_ok() {
    gzip -dc "$1" | sha256sum -c --quiet <(echo "$BUSYBOX_SRC_TAR_SHA256  -")
}
if [ ! -f "$BB_TGZ" ] || ! bb_src_ok "$BB_TGZ"; then
    curl -fSL --retry 5 --retry-delay 5 -o "$BB_TGZ.part" "$BUSYBOX_SRC_URL"
    bb_src_ok "$BB_TGZ.part"
    mv "$BB_TGZ.part" "$BB_TGZ"
fi
# -m: mtimes = now, so a reused workdir rebuilds from the verified sources.
tar -xzmf "$BB_TGZ" -C "$WORK"
echo "$BUSYBOX_VER" > "$BB_TREE/.frp_describe"
# Upstream's own recipe for the 32-bit binary; it uses i686-w64-mingw32-gcc,
# the compiler installed above.
make -C "$BB_TREE" mingw32_defconfig >/dev/null
BB_JOBS="$(nproc)"
if ! make -C "$BB_TREE" -j"$BB_JOBS" >"$WORK/busybox-build.log" 2>&1; then
    tail -40 "$WORK/busybox-build.log" >&2
    echo "FATAL: the busybox-w32 build failed" >&2
    exit 1
fi
cp "$BB_TREE/busybox.exe" "$WORK/busybox.exe"
ls -l "$WORK/busybox.exe"

echo "=== reactos beforeBuild: fetching upstream bootcd ==="
if [ ! -f "$ZIP" ]; then
    curl -fSL --retry 5 --retry-delay 5 -o "$ZIP.part" "$VM_ISO_LINK"
    mv "$ZIP.part" "$ZIP"
fi
ls -l "$ZIP"

rm -rf "$UNPACK"
mkdir -p "$UNPACK"
unzip -q -o "$ZIP" -d "$UNPACK"

# The release zip holds exactly one .iso (the bootcd); refuse to guess if
# that ever stops being true rather than picking an arbitrary one.
mapfile -t ISOS < <(find "$UNPACK" -maxdepth 2 -type f -name '*.iso' | sort)
if [ "${#ISOS[@]}" -ne 1 ]; then
    echo "FATAL: expected exactly one .iso in $ZIP, found ${#ISOS[@]}:" >&2
    printf '  %s\n' "${ISOS[@]}" >&2
    exit 1
fi
SRC_ISO="${ISOS[0]}"
echo "upstream bootcd: $SRC_ISO"

echo "=== reactos beforeBuild: remastering the install media ==="
# WHERE the answer file goes depends on the media layout, and upstream
# changed it in 0.4.16:
#
#   0.4.15 and earlier -- separate bootcd and livecd images. The bootcd
#     carries the text-mode installer and reads its answer file from
#     \reactos\unattend.inf.
#
#   0.4.16 and later -- ONE combined image. \reactos\ is now the LiveCD
#     system tree (explorer.exe, system32, ...) and the text-mode install
#     source moved to \i386\ (txtsetup.sif, reactos.cab, unattend.inf).
#     Writing \reactos\unattend.inf on that media patches the LIVE
#     environment's copy, which setup never reads, so the install would sit
#     on the interactive first page until the wait times out.
#
# Detect the layout from the media itself rather than from VM_RELEASE, so a
# future release that moves things again fails loudly here instead of
# silently producing an ISO that boots to the wrong thing.
if [ -n "$(xorriso -indev "$SRC_ISO" -lsl /i386/txtsetup.sif 2>/dev/null | grep -i 'txtsetup\.sif' || true)" ]; then
    LAYOUT="combined"
    UNATTEND_ON_ISO="/i386/unattend.inf"
elif [ -n "$(xorriso -indev "$SRC_ISO" -lsl /reactos/unattend.inf 2>/dev/null | grep -i 'unattend\.inf' || true)" ]; then
    LAYOUT="bootcd"
    UNATTEND_ON_ISO="/reactos/unattend.inf"
else
    echo "FATAL: $SRC_ISO matches neither known ReactOS media layout" >&2
    echo "  expected /i386/txtsetup.sif (0.4.16+) or /reactos/unattend.inf (<= 0.4.15)" >&2
    exit 1
fi
echo "media layout: $LAYOUT -> answer file at $UNATTEND_ON_ISO"

# The combined image also boots the wrong entry by default: its
# /freeldr.ini ships "DefaultOS=LiveImg" with a 3 second menu, so an
# unattended run would boot the Live environment and never start setup.
# Point it at the Setup entry (that name comes from the [Operating Systems]
# section on the media itself) and drop the menu delay.
FREELDR_MAP=()
if [ "$LAYOUT" = "combined" ]; then
    xorriso -osirrox on -indev "$SRC_ISO" \
            -extract /freeldr.ini "$WORK/freeldr.ini" >/dev/null
    if ! grep -qE '^Setup=' "$WORK/freeldr.ini"; then
        echo "FATAL: no Setup entry in the media's freeldr.ini" >&2
        sed -n '1,40p' "$WORK/freeldr.ini" >&2
        exit 1
    fi
    sed -i -e 's/^DefaultOS=.*/DefaultOS=Setup/' \
           -e 's/^TimeOut=.*/TimeOut=0/' "$WORK/freeldr.ini"
    echo "--- patched freeldr.ini ---"
    grep -E '^(DefaultOS|TimeOut)=' "$WORK/freeldr.ini"
    FREELDR_MAP=(-map "$WORK/freeldr.ini" /freeldr.ini)
fi

# "-boot_image any replay" carries the El Torito boot record from the input
# image over to the output unchanged. Extracting and re-authoring the tree
# instead would mean reconstructing ReactOS's boot catalog by hand, which is
# exactly the kind of thing that produces an ISO that looks fine and does
# not boot.
rm -f "$OUT_ISO"
xorriso -indev "$SRC_ISO" -outdev "$OUT_ISO" \
        -boot_image any replay \
        -map "$FILES/unattend.inf" "$UNATTEND_ON_ISO" \
        "${FREELDR_MAP[@]}" \
        -commit

# Prove the files actually landed -- a silently dropped -map would give a
# perfectly bootable ISO that then sits on the interactive first page of
# setup until the login wait times out.
echo "--- verifying $UNATTEND_ON_ISO on the remastered image ---"
xorriso -indev "$OUT_ISO" -lsl "$UNATTEND_ON_ISO"
xorriso -osirrox on -indev "$OUT_ISO" \
        -extract "$UNATTEND_ON_ISO" "$WORK/unattend.check.inf" >/dev/null
if ! cmp -s "$FILES/unattend.inf" "$WORK/unattend.check.inf"; then
    echo "FATAL: unattend.inf on the remastered ISO does not match the source" >&2
    exit 1
fi
rm -f "$WORK/unattend.check.inf"

if [ "$LAYOUT" = "combined" ]; then
    echo "--- verifying /freeldr.ini on the remastered image ---"
    xorriso -osirrox on -indev "$OUT_ISO" \
            -extract /freeldr.ini "$WORK/freeldr.check.ini" >/dev/null
    if ! grep -qE '^DefaultOS=Setup$' "$WORK/freeldr.check.ini"; then
        echo "FATAL: remastered ISO does not default to the Setup entry" >&2
        grep -E '^(DefaultOS|TimeOut)=' "$WORK/freeldr.check.ini" >&2
        exit 1
    fi
        rm -f "$WORK/freeldr.check.ini"
fi

ls -lh "$OUT_ISO"
echo "=== reactos beforeBuild: done ==="
