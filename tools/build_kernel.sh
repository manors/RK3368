#!/usr/bin/env bash
# Build mainline Linux 6.12 LTS kernel, HiMedia RK3368 DTB, and pack boot.img.
# Runs on an x86_64 Linux/WSL host with aarch64-linux-gnu- cross toolchain.
#
# Usage:
#   bash tools/build_kernel.sh
# Optional env vars:
#   KERNEL_BRANCH=linux-6.12.y
#   KERNEL_REPO=https://git.kernel.org/pub/scm/linux/kernel/git/stable/linux.git
#   KERNEL_DIR=/tmp/rk3368-linux
#   OUT=./backup/boot_6.12_trixie.img
#   CROSS_COMPILE=aarch64-linux-gnu-
#   DTB_ONLY=1   (rebuild DTB and repack using existing Image)
#   SKIP_CLONE=1 (fail instead of cloning if KERNEL_DIR does not exist)
set -euo pipefail

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
REPO_ROOT="$(cd "${SCRIPT_DIR}/.." && pwd)"

KERNEL_BRANCH="${KERNEL_BRANCH:-linux-6.12.y}"
KERNEL_REPO="${KERNEL_REPO:-https://git.kernel.org/pub/scm/linux/kernel/git/stable/linux.git}"
KERNEL_DIR="${KERNEL_DIR:-/tmp/rk3368-linux}"
OUT="${OUT:-${REPO_ROOT}/backup/boot_6.12_trixie.img}"
CROSS_COMPILE="${CROSS_COMPILE:-aarch64-linux-gnu-}"
DTS_SRC="${REPO_ROOT}/dts/rk3368-himedia-box.dts"
FRAG_SRC="${REPO_ROOT}/configs/himedia_rk3368.fragment"
PACKER="${REPO_ROOT}/tools/pack_rk_boot.py"

for cmd in make python3 "${CROSS_COMPILE}gcc" dtc; do
  command -v "$cmd" >/dev/null || { echo "ERROR: missing $cmd" >&2; exit 1; }
done

if [[ ! -d "$KERNEL_DIR" ]]; then
  if [[ "${SKIP_CLONE:-0}" == "1" ]]; then
    echo "ERROR: KERNEL_DIR does not exist: $KERNEL_DIR" >&2
    exit 1
  fi
  command -v git >/dev/null || { echo "ERROR: missing git" >&2; exit 1; }
  echo "[1/4] Cloning ${KERNEL_REPO} (${KERNEL_BRANCH}, shallow) -> ${KERNEL_DIR}"
  git clone --depth 1 --branch "$KERNEL_BRANCH" "$KERNEL_REPO" "$KERNEL_DIR"
else
  echo "[1/4] Reusing existing kernel tree: ${KERNEL_DIR}"
fi

echo "[2/4] Syncing device tree -> ${KERNEL_DIR}/arch/arm64/boot/dts/rockchip/rk3368-himedia-box.dts"
cp "$DTS_SRC" "${KERNEL_DIR}/arch/arm64/boot/dts/rockchip/rk3368-himedia-box.dts"
DTS_MAKE="${KERNEL_DIR}/arch/arm64/boot/dts/rockchip/Makefile"
grep -q "rk3368-himedia-box.dtb" "$DTS_MAKE" || \
  echo 'dtb-$(CONFIG_ARCH_ROCKCHIP) += rk3368-himedia-box.dtb' >> "$DTS_MAKE"

if [[ "${DTB_ONLY:-0}" == "1" ]]; then
  echo "[3/4] Rebuilding DTB only (DTB_ONLY=1)"
  make -C "$KERNEL_DIR" ARCH=arm64 CROSS_COMPILE="$CROSS_COMPILE" rockchip/rk3368-himedia-box.dtb
else
  echo "[3/4] Configuring and building Image + DTB"
  make -C "$KERNEL_DIR" ARCH=arm64 CROSS_COMPILE="$CROSS_COMPILE" defconfig
  (
    cd "$KERNEL_DIR"
    ARCH=arm64 CROSS_COMPILE="$CROSS_COMPILE" ./scripts/kconfig/merge_config.sh -m .config "$FRAG_SRC"
  )
  make -C "$KERNEL_DIR" ARCH=arm64 CROSS_COMPILE="$CROSS_COMPILE" olddefconfig
  make -C "$KERNEL_DIR" -j"$(nproc)" ARCH=arm64 CROSS_COMPILE="$CROSS_COMPILE" Image rockchip/rk3368-himedia-box.dtb
fi

IMAGE_PATH="${KERNEL_DIR}/arch/arm64/boot/Image"
DTB_PATH="${KERNEL_DIR}/arch/arm64/boot/dts/rockchip/rk3368-himedia-box.dtb"

mkdir -p "$(dirname "$OUT")"
echo "[4/4] Packing boot.img -> ${OUT}"
python3 "$PACKER" --kernel "$IMAGE_PATH" --dtb "$DTB_PATH" --out "$OUT"
sha256sum "$OUT"
ls -lh "$OUT"
echo "Done!"
