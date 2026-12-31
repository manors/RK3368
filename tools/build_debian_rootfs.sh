#!/usr/bin/env bash
# Build a clean minimal Debian 13 (trixie) arm64 headless rootfs for HiMedia RK3368.
# Runs on an x86_64 Linux/WSL host using debootstrap + qemu-aarch64-static.
#
# Usage:
#   sudo bash tools/build_debian_rootfs.sh
# Optional env vars:
#   SUITE=trixie
#   MIRROR=https://deb.debian.org/debian
#   WORKDIR=/tmp/rk3368-rootfs
#   OUT=./backup/debian-trixie-arm64.tar.zst
#   EXT4_OUT=./backup/trixie_rootfs.img (optional, ready for busybox dd)
#   EXT4_SIZE=640M
#   AUTH_KEYS=/path/to/authorized_keys
#   HOSTNAME_STR=rk3368
#   NO_CHECK_GPG=1 (optional fallback when debian-archive-keyring is not installed on host)
#   http_proxy / https_proxy / all_proxy / no_proxy (or uppercase variants)
set -euo pipefail

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
REPO_ROOT="$(cd "${SCRIPT_DIR}/.." && pwd)"

SUITE="${SUITE:-trixie}"
MIRROR="${MIRROR:-https://deb.debian.org/debian}"
WORKDIR="${WORKDIR:-/tmp/rk3368-rootfs}"
OUT="${OUT:-${REPO_ROOT}/backup/debian-trixie-arm64.tar.zst}"
EXT4_OUT="${EXT4_OUT:-}"
EXT4_SIZE="${EXT4_SIZE:-640M}"
HOSTNAME_STR="${HOSTNAME_STR:-rk3368}"
AUTH_KEYS="${AUTH_KEYS:-}"

# Export proxy env vars consistently for debootstrap/curl/apt (note: sudo -E preserves them)
HTTP_PROXY_VAL="${http_proxy:-${HTTP_PROXY:-}}"
HTTPS_PROXY_VAL="${https_proxy:-${HTTPS_PROXY:-}}"
ALL_PROXY_VAL="${all_proxy:-${ALL_PROXY:-}}"
NO_PROXY_VAL="${no_proxy:-${NO_PROXY:-}}"
if [[ -n "$HTTP_PROXY_VAL" ]]; then export http_proxy="$HTTP_PROXY_VAL" HTTP_PROXY="$HTTP_PROXY_VAL"; fi
if [[ -n "$HTTPS_PROXY_VAL" ]]; then export https_proxy="$HTTPS_PROXY_VAL" HTTPS_PROXY="$HTTPS_PROXY_VAL"; fi
if [[ -n "$ALL_PROXY_VAL" ]]; then export all_proxy="$ALL_PROXY_VAL" ALL_PROXY="$ALL_PROXY_VAL"; fi
if [[ -n "$NO_PROXY_VAL" ]]; then export no_proxy="$NO_PROXY_VAL" NO_PROXY="$NO_PROXY_VAL"; fi
if [[ -n "$HTTP_PROXY_VAL$HTTPS_PROXY_VAL$ALL_PROXY_VAL" ]]; then
  echo "[proxy] http_proxy=${http_proxy:-<unset>} https_proxy=${https_proxy:-<unset>} all_proxy=${all_proxy:-<unset>} no_proxy=${no_proxy:-<unset>}"
fi

PACKAGES="systemd,systemd-sysv,systemd-timesyncd,udev,dbus,openssh-server,wpasupplicant,iw,iproute2,iputils-ping,isc-dhcp-client,ca-certificates,curl,sudo,nano,htop,zram-tools,locales,tzdata,kmod,e2fsprogs,parted,fdisk,usbutils,python3,ir-keytable,firmware-realtek,wireless-regdb"

if [[ "$(id -u)" -ne 0 ]]; then
  echo "ERROR: must run as root (sudo)" >&2
  exit 1
fi

for cmd in debootstrap qemu-aarch64-static tar zstd; do
  command -v "$cmd" >/dev/null || { echo "ERROR: missing $cmd" >&2; exit 1; }
done

echo "[1/6] Preparing clean workdir: $WORKDIR"
rm -rf "$WORKDIR"
mkdir -p "$WORKDIR" "$(dirname "$OUT")"

echo "[2/6] Running debootstrap stage 1 ($SUITE arm64 from $MIRROR)"
KEYRING_ARGS=()
if [[ "${NO_CHECK_GPG:-0}" == "1" ]]; then
  echo "[warn] NO_CHECK_GPG=1 set; proceeding with --no-check-gpg"
  KEYRING_ARGS+=(--no-check-gpg)
elif [[ -f /usr/share/keyrings/debian-archive-keyring.gpg ]]; then
  if [[ "$SUITE" == "trixie" ]] && ! gpg --show-keys /usr/share/keyrings/debian-archive-keyring.gpg 2>/dev/null | grep -qi "762F67A0B2C39DE4"; then
    echo "ERROR: host debian-archive-keyring.gpg is too old for Debian 13 (missing key 762F67A0B2C39DE4)." >&2
    echo "  Run with: sudo -E NO_CHECK_GPG=1 AUTH_KEYS=\"\$HOME/.ssh/authorized_keys\" bash tools/build_debian_rootfs.sh" >&2
    echo "  (Note: debootstrap stage 2 installs the latest debian-archive-keyring inside the rootfs.)" >&2
    exit 1
  fi
  KEYRING_ARGS+=(--keyring=/usr/share/keyrings/debian-archive-keyring.gpg)
else
  echo "ERROR: /usr/share/keyrings/debian-archive-keyring.gpg not found." >&2
  echo "  Run with: sudo -E NO_CHECK_GPG=1 AUTH_KEYS=\"\$HOME/.ssh/authorized_keys\" bash tools/build_debian_rootfs.sh" >&2
  exit 1
fi

debootstrap \
  --arch=arm64 \
  --foreign \
  --components=main,non-free-firmware \
  "${KEYRING_ARGS[@]}" \
  --include="$PACKAGES" \
  "$SUITE" "$WORKDIR" "$MIRROR"

echo "[3/6] Running debootstrap stage 2 via qemu-aarch64-static"
cp /usr/bin/qemu-aarch64-static "$WORKDIR/usr/bin/"
env -i \
  PATH=/usr/local/sbin:/usr/local/bin:/usr/sbin:/usr/bin:/sbin:/bin \
  ${http_proxy:+http_proxy="$http_proxy" HTTP_PROXY="$http_proxy"} \
  ${https_proxy:+https_proxy="$https_proxy" HTTPS_PROXY="$https_proxy"} \
  ${all_proxy:+all_proxy="$all_proxy" ALL_PROXY="$all_proxy"} \
  ${no_proxy:+no_proxy="$no_proxy" NO_PROXY="$no_proxy"} \
  chroot "$WORKDIR" /debootstrap/debootstrap --second-stage

echo "[4/6] Writing apt sources, hostname, fstab, network, and zram config"
cat > "$WORKDIR/etc/apt/sources.list" <<EOF
deb $MIRROR $SUITE main non-free-firmware
deb $MIRROR $SUITE-updates main non-free-firmware
EOF

echo "$HOSTNAME_STR" > "$WORKDIR/etc/hostname"
cat > "$WORKDIR/etc/hosts" <<EOF
127.0.0.1 localhost
127.0.1.1 $HOSTNAME_STR
::1       localhost ip6-localhost ip6-loopback
EOF

cat > "$WORKDIR/etc/fstab" <<EOF
LABEL=rootfs / ext4 defaults,noatime,errors=remount-ro 0 1
EOF

# Enable DHCP on wired and wireless interfaces via systemd-networkd
# (systemd predictable naming renames eth0->end0, wlan0->wlx<MAC>)
mkdir -p "$WORKDIR/etc/systemd/network"
cat > "$WORKDIR/etc/systemd/network/10-eth0.network" <<EOF
[Match]
Name=end* eth*

[Network]
DHCP=yes
EOF
cat > "$WORKDIR/etc/systemd/network/20-wlan0.network" <<EOF
[Match]
Name=wl*

[Network]
DHCP=yes
EOF
chmod 644 "$WORKDIR/etc/systemd/network/10-eth0.network" "$WORKDIR/etc/systemd/network/20-wlan0.network"

# Configure zram (built-in lzo-rle, 50% RAM ≈ 490 MiB)
cat > "$WORKDIR/etc/default/zramswap" <<EOF
ALGO=lzo-rle
PERCENT=50
PRIORITY=100
EOF

# Guard modprobe calls in /usr/sbin/zramswap because zram is built-in (=y)
if [[ -f "$WORKDIR/usr/sbin/zramswap" ]]; then
  sed -i 's#modprobe zram || elog#test -b "${SWAP_DEV}" || modprobe zram || elog#' "$WORKDIR/usr/sbin/zramswap"
  sed -i 's#.*modprobe -r zram.*#    [ -d /sys/module/zram ] \&\& modprobe -r zram || true#' "$WORKDIR/usr/sbin/zramswap"
fi

# Install native C vop-fb-init helper (expands U-Boot WIN0 to full-screen ARGB8888 for simpledrm)
if [[ -f "${REPO_ROOT}/tools/vop_fb_init.c" ]] && command -v aarch64-linux-gnu-gcc >/dev/null; then
  echo "[fb] Cross-compiling and installing vop-fb-init"
  aarch64-linux-gnu-gcc -O2 -Wall -Wextra -o "$WORKDIR/usr/local/sbin/vop-fb-init" "${REPO_ROOT}/tools/vop_fb_init.c"
  aarch64-linux-gnu-strip "$WORKDIR/usr/local/sbin/vop-fb-init" 2>/dev/null || true
  chmod 755 "$WORKDIR/usr/local/sbin/vop-fb-init"
  cat > "$WORKDIR/etc/systemd/system/vop-fb-init.service" <<'EOF'
[Unit]
Description=Expand RK3368 VOP WIN0 to full-screen ARGB8888 for simpledrm
DefaultDependencies=no
After=local-fs.target
Before=getty@tty1.service

[Service]
Type=oneshot
ExecStart=/usr/local/sbin/vop-fb-init
RemainAfterExit=yes

[Install]
WantedBy=multi-user.target
EOF
  ln -sf /etc/systemd/system/vop-fb-init.service "$WORKDIR/etc/systemd/system/multi-user.target.wants/vop-fb-init.service"
fi

# Ensure built-in rtl8xxxu binds cleanly after rootfs firmware is mounted
cat > "$WORKDIR/usr/local/sbin/rtl8xxxu-rebind.sh" <<'EOF'
#!/bin/sh
for d in /sys/bus/usb/devices/*:*; do
    [ -e "$d/modalias" ] || continue
    grep -q "v0BDAp0179" "$d/modalias" || continue
    [ -e "$d/driver" ] || basename "$d" > /sys/bus/usb/drivers/rtl8xxxu/bind 2>/dev/null || true
done
EOF
chmod 755 "$WORKDIR/usr/local/sbin/rtl8xxxu-rebind.sh"
cat > "$WORKDIR/etc/systemd/system/rtl8xxxu-rebind.service" <<'EOF'
[Unit]
Description=Bind rtl8xxxu USB Wi-Fi after rootfs firmware is available
DefaultDependencies=no
After=local-fs.target
Before=sysinit.target

[Service]
Type=oneshot
ExecStart=/usr/local/sbin/rtl8xxxu-rebind.sh

[Install]
WantedBy=sysinit.target
EOF
ln -sf /etc/systemd/system/rtl8xxxu-rebind.service "$WORKDIR/etc/systemd/system/sysinit.target.wants/rtl8xxxu-rebind.service"

# Install native C io-net-led daemon (eMMC + network activity on bi-color LED)
if [[ -f "${REPO_ROOT}/tools/io_net_led.c" ]] && command -v aarch64-linux-gnu-gcc >/dev/null; then
  echo "[led] Cross-compiling and installing io-net-led daemon"
  aarch64-linux-gnu-gcc -O2 -Wall -Wextra -o "$WORKDIR/usr/local/sbin/io-net-led" "${REPO_ROOT}/tools/io_net_led.c"
  aarch64-linux-gnu-strip "$WORKDIR/usr/local/sbin/io-net-led" 2>/dev/null || true
  chmod 755 "$WORKDIR/usr/local/sbin/io-net-led"
  cat > "$WORKDIR/etc/systemd/system/io-net-led.service" <<'EOF'
[Unit]
Description=Bi-color LED activity indicator (eMMC + Network TX/RX)
After=local-fs.target

[Service]
Type=simple
ExecStart=/usr/local/sbin/io-net-led
Restart=always
RestartSec=2

[Install]
WantedBy=multi-user.target
EOF
  ln -sf /etc/systemd/system/io-net-led.service "$WORKDIR/etc/systemd/system/multi-user.target.wants/io-net-led.service"
fi

# Tune CPUFreq for responsive interactive SSH/console use on RK3368
# (schedutil idles at 312 MHz ~96% of the time; ondemand + 600 MHz floor stays cool and snappy)
cat > "$WORKDIR/etc/systemd/system/cpufreq-tune.service" <<'EOF'
[Unit]
Description=Tune RK3368 CPUFreq governor (ondemand, 600 MHz floor)
After=local-fs.target

[Service]
Type=oneshot
ExecStart=/bin/sh -c 'for c in cpu0 cpu4; do d=/sys/devices/system/cpu/$c/cpufreq; [ -d "$d" ] || continue; echo ondemand > "$d/scaling_governor"; echo 600000 > "$d/scaling_min_freq"; done; if [ -d /sys/devices/system/cpu/cpufreq/ondemand ]; then echo 40 > /sys/devices/system/cpu/cpufreq/ondemand/up_threshold; echo 20000 > /sys/devices/system/cpu/cpufreq/ondemand/sampling_rate; fi'
RemainAfterExit=yes

[Install]
WantedBy=multi-user.target
EOF
ln -sf /etc/systemd/system/cpufreq-tune.service "$WORKDIR/etc/systemd/system/multi-user.target.wants/cpufreq-tune.service"

# Install native C thermal-budget daemon (virtual energy-bucket throttling for RK808)
if [[ -f "${REPO_ROOT}/tools/thermal_budget.c" ]] && command -v aarch64-linux-gnu-gcc >/dev/null; then
  echo "[thermal] Cross-compiling and installing thermal-budget daemon"
  aarch64-linux-gnu-gcc -O2 -Wall -Wextra -o "$WORKDIR/usr/local/bin/thermal-budget" "${REPO_ROOT}/tools/thermal_budget.c"
  aarch64-linux-gnu-strip "$WORKDIR/usr/local/bin/thermal-budget" 2>/dev/null || true
  chmod 755 "$WORKDIR/usr/local/bin/thermal-budget"
  cat > "$WORKDIR/etc/systemd/system/thermal-budget.service" <<'EOF'
[Unit]
Description=Virtual thermal budget (CPUFreq energy-bucket) daemon for RK3368/RK808
After=cpufreq-tune.service local-fs.target
Wants=cpufreq-tune.service

[Service]
Type=simple
ExecStart=/usr/local/bin/thermal-budget
Restart=on-failure
RestartSec=2

[Install]
WantedBy=multi-user.target
EOF
  ln -sf /etc/systemd/system/thermal-budget.service "$WORKDIR/etc/systemd/system/multi-user.target.wants/thermal-budget.service"
fi

# Cap systemd-journald disk usage on the 7 GiB eMMC
mkdir -p "$WORKDIR/etc/systemd/journald.conf.d"
cat > "$WORKDIR/etc/systemd/journald.conf.d/size-limit.conf" <<'EOF'
[Journal]
SystemMaxUse=64M
SystemMaxFileSize=8M
RuntimeMaxUse=16M
MaxRetentionSec=14day
Compress=yes
EOF

# Enable NEC IR protocol automatically for gpio-ir-receiver (GPIO3_PD6)
mkdir -p "$WORKDIR/etc/udev/rules.d"
cat > "$WORKDIR/etc/udev/rules.d/90-ir-nec.rules" <<'EOF'
ACTION=="add", SUBSYSTEM=="rc", RUN+="/usr/bin/ir-keytable -s $name -p nec"
EOF

# Configure NTP servers for boards without a working battery-backed RTC
mkdir -p "$WORKDIR/etc/systemd/timesyncd.conf.d"
cat > "$WORKDIR/etc/systemd/timesyncd.conf.d/10-ntp.conf" <<EOF
[Time]
NTP=ntp.aliyun.com ntp.tencent.com pool.ntp.org
FallbackNTP=0.debian.pool.ntp.org 1.debian.pool.ntp.org
EOF

# Enable serial console on ttyS1, networkd, timesyncd, ssh, zramswap
chroot "$WORKDIR" /bin/bash -c "
  set -e
  systemctl enable systemd-networkd.service || true
  systemctl enable systemd-timesyncd.service || true
  systemctl enable systemd-resolved.service || true
  systemctl enable ssh.service || true
  systemctl enable serial-getty@ttyS1.service || true
  systemctl enable zramswap.service || true
  passwd -d root
  sed -i -E 's/^#?PermitRootLogin.*/PermitRootLogin yes/' /etc/ssh/sshd_config
  sed -i -E 's/^#?PasswordAuthentication.*/PasswordAuthentication yes/' /etc/ssh/sshd_config
  grep -q '^PermitRootLogin ' /etc/ssh/sshd_config || echo 'PermitRootLogin yes' >> /etc/ssh/sshd_config
  grep -q '^PasswordAuthentication ' /etc/ssh/sshd_config || echo 'PasswordAuthentication yes' >> /etc/ssh/sshd_config
  sed -i 's/^# en_US.UTF-8 UTF-8/en_US.UTF-8 UTF-8/' /etc/locale.gen || true
  locale-gen || true
  apt-get clean
  rm -rf /var/lib/apt/lists/* /tmp/* /var/tmp/*
"

if [[ -n "$AUTH_KEYS" && -f "$AUTH_KEYS" ]]; then
  echo "[5/6] Installing SSH authorized_keys"
  mkdir -p "$WORKDIR/root/.ssh"
  cp "$AUTH_KEYS" "$WORKDIR/root/.ssh/authorized_keys"
  chmod 700 "$WORKDIR/root/.ssh"
  chmod 600 "$WORKDIR/root/.ssh/authorized_keys"
else
  echo "[5/6] Skipping authorized_keys (AUTH_KEYS not provided)"
fi

rm -f "$WORKDIR/usr/bin/qemu-aarch64-static"

echo "[6/6] Packing rootfs archive -> $OUT"
tar --numeric-owner -C "$WORKDIR" -cf - . | zstd -T0 -6 -o "$OUT"
ls -lh "$OUT"

if [[ -n "$EXT4_OUT" ]]; then
  command -v mkfs.ext4 >/dev/null || { echo "ERROR: missing mkfs.ext4 for EXT4_OUT" >&2; exit 1; }
  echo "[ext4] Building ready-to-flash ext4 image -> $EXT4_OUT ($EXT4_SIZE, LABEL=rootfs)"
  mkdir -p "$(dirname "$EXT4_OUT")"
  rm -f "$EXT4_OUT"
  mkfs.ext4 -F -L rootfs -m 1 -d "$WORKDIR" "$EXT4_OUT" "$EXT4_SIZE"
  ls -lh "$EXT4_OUT"
fi
echo "Done!"
