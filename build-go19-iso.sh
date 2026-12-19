#!/bin/bash
# Builds go19-arm64.iso: a bootable Debian 12 (arm64) live ISO that starts Go 19
# full-screen in Go's own Linux-guest mode (GO_VM_SESSION=1). Made for UTM on Apple Silicon.
#
# Needs: Docker Desktop running on an Apple Silicon Mac, ~8 GB free disk, internet.
# Usage: bash build-go19-iso.sh ~/Downloads/Go19-Mac-19_26_1.zip     (or the extracted folder)
set -euo pipefail
die(){ echo "$*" >&2; exit 1; }

SRC=${1:-}
[[ -n $SRC ]] || die "Usage: bash $0 /path/to/Go19-Mac-19_26_1.zip"
command -v docker >/dev/null || die "Docker is not installed or not on PATH. Install Docker Desktop and start it."
docker info >/dev/null 2>&1 || die "Docker is installed but not running. Start Docker Desktop and retry."

OUT="$PWD/go19-arm64.iso"
WORK=$(mktemp -d "${TMPDIR:-/tmp}/go19iso.XXXXXX")
trap 'rm -rf "$WORK"' EXIT

if [[ -f $SRC ]]; then
  mkdir "$WORK/unz"; unzip -q "$SRC" -d "$WORK/unz"; SEARCH="$WORK/unz"
else
  SEARCH="$SRC"
fi
APPDIR=$(find "$SEARCH" -type d -path '*/Resources/app' -print -quit)
[[ -n $APPDIR && -f $APPDIR/main.js ]] || die "Could not find Resources/app/main.js in $SRC"
cp -R "$APPDIR" "$WORK/app"

cat > "$WORK/inner.sh" <<'INNER'
#!/bin/bash
set -euxo pipefail
export DEBIAN_FRONTEND=noninteractive
EV=45.8.2
R=/build/rootfs
ISO=/build/iso
mkdir -p "$R" "$ISO/live" "$ISO/boot/grub" "$ISO/EFI/boot"

apt-get update
apt-get install -y --no-install-recommends debootstrap squashfs-tools xorriso grub-efi-arm64-bin \
  grub-common mtools dosfstools curl unzip ca-certificates

debootstrap --arch=arm64 --variant=minbase bookworm "$R" http://deb.debian.org/debian

cleanup(){ for m in dev/pts dev sys proc; do umount -l "$R/$m" 2>/dev/null || true; done; }
trap cleanup EXIT
mount -t proc proc "$R/proc"; mount --rbind /sys "$R/sys"; mount --rbind /dev "$R/dev"

cat > "$R/etc/apt/sources.list" <<EOF
deb http://deb.debian.org/debian bookworm main contrib non-free-firmware
deb http://deb.debian.org/debian-security bookworm-security main
EOF
printf '#!/bin/sh\nexit 101\n' > "$R/usr/sbin/policy-rc.d"; chmod +x "$R/usr/sbin/policy-rc.d"
echo go19 > "$R/etc/hostname"

chroot "$R" /bin/bash -euxo pipefail -c '
export DEBIAN_FRONTEND=noninteractive LC_ALL=C
apt-get update
apt-get install -y --no-install-recommends \
  linux-image-arm64 initramfs-tools live-boot systemd-sysv dbus dbus-x11 policykit-1 libpam-systemd sudo \
  network-manager udisks2 kmod procps util-linux iproute2 iputils-ping ca-certificates curl xdg-utils \
  xserver-xorg xinit openbox wmctrl x11-xserver-utils x11-xkb-utils alsa-utils \
  spice-vdagent qemu-guest-agent \
  fonts-dejavu-core fonts-noto-core fonts-noto-color-emoji \
  galculator mousepad x11-apps \
  libgtk-3-0 libnss3 libnspr4 libgbm1 libasound2 libxss1 libxtst6 libatspi2.0-0 libcups2 libdrm2 \
  libxkbcommon0 libxcomposite1 libxdamage1 libxfixes3 libxrandr2 libpango-1.0-0 libcairo2 \
  libdbus-1-3 libx11-xcb1 libxcb-dri3-0 libnotify4
useradd -m -s /bin/bash -G audio,video,input,plugdev,netdev go
passwd -d go
passwd -l root
'

# --- Electron (Linux arm64), checksum-verified ---
ZIP=electron-v$EV-linux-arm64.zip
URL=https://github.com/electron/electron/releases/download/v$EV
cd /build
curl -fsSL --retry 3 "$URL/SHASUMS256.txt" -o sums
awk -v f="$ZIP" '$2==f || $2=="*"f {print $1"  "f}' sums > "$ZIP.sha256"
[ -s "$ZIP.sha256" ] || { echo "No checksum for $ZIP"; exit 1; }
curl -fL --retry 3 "$URL/$ZIP" -o "$ZIP"
sha256sum -c "$ZIP.sha256"
mkdir -p "$R/opt/go19"
unzip -q "$ZIP" -d "$R/opt/go19"
rm -f "$R/opt/go19/resources/default_app.asar"
cp -R /work/app "$R/opt/go19/resources/app"
chown root:root "$R/opt/go19/chrome-sandbox"; chmod 4755 "$R/opt/go19/chrome-sandbox"
chmod -R a+rX "$R/opt/go19"

# --- Go guest-mode helpers ---
mkdir -p "$R/etc/go19"
# Software rendering is the safe default in a VM. Remove --disable-gpu to try virtio-gpu acceleration.
echo "--ozone-platform=x11 --disable-gpu" > "$R/etc/go19/flags"

cat > "$R/usr/local/sbin/go-package" <<'EOF'
#!/bin/bash
set -eu
op=${1:-}; id=${2:-}
case "$id" in galculator|mousepad|x11-apps) ;; *) echo "Unknown package" >&2; exit 2;; esac
case "$op" in
  install) apt-get update -qq; apt-get install -y --no-install-recommends "$id";;
  remove) apt-get remove -y "$id";;
  *) echo "Bad operation" >&2; exit 2;;
esac
EOF
chmod 755 "$R/usr/local/sbin/go-package"
echo 'go ALL=(root) NOPASSWD: /usr/local/sbin/go-package install *, /usr/local/sbin/go-package remove *' > "$R/etc/sudoers.d/go19"
chmod 440 "$R/etc/sudoers.d/go19"

# --- Autologin on tty1 -> startx -> Go ---
mkdir -p "$R/etc/systemd/system/getty@tty1.service.d"
cat > "$R/etc/systemd/system/getty@tty1.service.d/autologin.conf" <<'EOF'
[Service]
ExecStart=
ExecStart=-/sbin/agetty --autologin go --noclear %I $TERM
EOF

cat > "$R/home/go/.bash_profile" <<'EOF'
if [ -z "${DISPLAY:-}" ] && [ "$(tty)" = /dev/tty1 ]; then
  exec startx
fi
EOF

cat > "$R/home/go/.xinitrc" <<'EOF'
#!/bin/sh
xset s off -dpms
eval "$(dbus-launch --sh-syntax --exit-with-session)"
spice-vdagent >/dev/null 2>&1 &
openbox >/dev/null 2>&1 &
export GO_VM_SESSION=1
while true; do
  /opt/go19/electron $(cat /etc/go19/flags) >/tmp/go19.log 2>&1
  sleep 1
done
EOF
chmod 755 "$R/home/go/.xinitrc"
chroot "$R" chown go:go /home/go/.bash_profile /home/go/.xinitrc

chroot "$R" systemctl enable NetworkManager qemu-guest-agent || true
chroot "$R" update-initramfs -u
chroot "$R" apt-get clean
rm -rf "$R/var/lib/apt/lists/"* "$R/usr/sbin/policy-rc.d"
cleanup; trap - EXIT

# --- ISO layout ---
cp -L "$R/vmlinuz" "$ISO/live/vmlinuz"
cp -L "$R/initrd.img" "$ISO/live/initrd.img"
mksquashfs "$R" "$ISO/live/filesystem.squashfs" -comp xz -noappend

cat > /build/grub-embed.cfg <<'EOF'
set timeout=2
set default=0
search --no-floppy --set=root --file /live/vmlinuz
menuentry "Go 19" {
  linux /live/vmlinuz boot=live components quiet console=tty0
  initrd /live/initrd.img
}
menuentry "Go 19 (safe graphics)" {
  linux /live/vmlinuz boot=live components nomodeset console=tty0
  initrd /live/initrd.img
}
EOF
cp /build/grub-embed.cfg "$ISO/boot/grub/grub.cfg"

grub-mkstandalone -O arm64-efi -o /build/BOOTAA64.EFI \
  --modules="part_gpt part_msdos fat iso9660 search search_fs_file normal linux configfile echo gzio all_video efi_gop" \
  "boot/grub/grub.cfg=/build/grub-embed.cfg"
cp /build/BOOTAA64.EFI "$ISO/EFI/boot/BOOTAA64.EFI"

EFIIMG="$ISO/boot/grub/efi.img"
truncate -s 32M "$EFIIMG"
mkfs.vfat "$EFIIMG"
mmd -i "$EFIIMG" ::EFI ::EFI/BOOT
mcopy -i "$EFIIMG" /build/BOOTAA64.EFI ::EFI/BOOT/BOOTAA64.EFI

xorriso -as mkisofs -iso-level 3 -r -J -joliet-long -V GO19 \
  -o /work/go19-arm64.iso \
  -eltorito-alt-boot -e boot/grub/efi.img -no-emul-boot -isohybrid-gpt-basdat \
  "$ISO"
ls -lh /work/go19-arm64.iso
INNER

echo "Building the ISO in Docker (arm64). This downloads about 1 GB and takes 10-20 minutes..."
docker run --rm --privileged --platform linux/arm64 -v "$WORK":/work debian:bookworm bash /work/inner.sh

[[ -s $WORK/go19-arm64.iso ]] || die "Build finished without producing an ISO."
mv "$WORK/go19-arm64.iso" "$OUT"
echo
echo "Done: $OUT"
echo "In UTM: Create a New VM > Virtualize > Linux > pick this ISO, 4096 MB RAM, 2+ CPU cores."
