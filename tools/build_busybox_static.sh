#!/usr/bin/env bash
# Cross-compile a static aarch64 busybox binary to fill missing utilities on
# stock Android 3.10.0 (su + limited toolbox/busybox).
#
# Provides: dd (with conv=fsync, bs=1M), sha256sum, head, tar, gzip/gunzip,
#           nc (netcat for LAN transfer without ssh/scp), sync, mount, etc.
#
# Note: busybox does NOT include full mkfs.ext4 (-d) / e2fsck / resize2fs.
#       Build the initial ext4 rootfs image on the x86_64 host with mkfs.ext4 -d,
#       transfer it via USB drive or `nc`, and write it using this busybox `dd`.
#
# Usage:
#   bash tools/build_busybox_static.sh
# Optional env vars:
#   BUSYBOX_VER=1.36.1
#   WORKDIR=/tmp/rk3368-busybox
#   OUT=./backup/busybox-aarch64-static
#   CROSS_COMPILE=aarch64-linux-gnu-
set -euo pipefail

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
REPO_ROOT="$(cd "${SCRIPT_DIR}/.." && pwd)"

BUSYBOX_VER="${BUSYBOX_VER:-1.36.1}"
WORKDIR="${WORKDIR:-/tmp/rk3368-busybox}"
OUT="${OUT:-${REPO_ROOT}/backup/busybox-aarch64-static}"
CROSS_COMPILE="${CROSS_COMPILE:-aarch64-linux-gnu-}"
TARBALL="busybox-${BUSYBOX_VER}.tar.bz2"
URL="https://busybox.net/downloads/${TARBALL}"

for cmd in curl tar make "${CROSS_COMPILE}gcc"; do
  command -v "$cmd" >/dev/null || { echo "ERROR: missing $cmd" >&2; exit 1; }
done

mkdir -p "$WORKDIR" "$(dirname "$OUT")"
SRC_DIR="${WORKDIR}/busybox-${BUSYBOX_VER}"

if [[ ! -d "$SRC_DIR" ]]; then
  echo "[1/3] Downloading ${URL}"
  curl -fL "$URL" -o "${WORKDIR}/${TARBALL}"
  tar -xjf "${WORKDIR}/${TARBALL}" -C "$WORKDIR"
else
  echo "[1/3] Reusing existing source dir: ${SRC_DIR}"
fi

echo "[2/3] Configuring static aarch64 busybox"
make -C "$SRC_DIR" ARCH=arm64 CROSS_COMPILE="$CROSS_COMPILE" defconfig

# Enable static linking and disable applets known to fail against older glibc/headers
sed -i 's/^# CONFIG_STATIC is not set/CONFIG_STATIC=y/' "${SRC_DIR}/.config"
sed -i 's/^CONFIG_TC=y/# CONFIG_TC is not set/' "${SRC_DIR}/.config"
# Ensure key utilities are enabled
for opt in \
  CONFIG_DD \
  CONFIG_FEATURE_DD_SIGNAL_HANDLING \
  CONFIG_FEATURE_DD_THIRD_STATUS_LINE \
  CONFIG_FEATURE_DD_IBS_OBS \
  CONFIG_FEATURE_DD_STATUS \
  CONFIG_SHA256SUM \
  CONFIG_HEAD \
  CONFIG_FEATURE_FANCY_HEAD \
  CONFIG_TAR \
  CONFIG_GZIP \
  CONFIG_GUNZIP \
  CONFIG_NC \
  CONFIG_NC_SERVER \
  CONFIG_SYNC \
  CONFIG_MOUNT \
  CONFIG_UMOUNT; do
  if grep -q "^# ${opt} is not set" "${SRC_DIR}/.config"; then
    sed -i "s/^# ${opt} is not set/${opt}=y/" "${SRC_DIR}/.config"
  elif ! grep -q "^${opt}=y" "${SRC_DIR}/.config"; then
    echo "${opt}=y" >> "${SRC_DIR}/.config"
  fi
done

make -C "$SRC_DIR" ARCH=arm64 CROSS_COMPILE="$CROSS_COMPILE" oldconfig </dev/null

echo "[3/3] Building static busybox -> ${OUT}"
make -C "$SRC_DIR" -j"$(nproc)" ARCH=arm64 CROSS_COMPILE="$CROSS_COMPILE"
cp "${SRC_DIR}/busybox" "$OUT"
chmod 755 "$OUT"
"${CROSS_COMPILE}strip" "$OUT" 2>/dev/null || true
file "$OUT" || true
ls -lh "$OUT"
echo "Done! Push to stock Android (e.g. /data/local/tmp/busybox) and run: chmod +x /data/local/tmp/busybox"
