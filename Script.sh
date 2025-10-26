#!/usr/bin/env bash
set -euo pipefail

# === Settings (change if you want) ===========================================
ISO_DIR="/iso"
ISO_NAME="kdeneon.iso"          # local filename
ISO_PATH="$ISO_DIR/$ISO_NAME"
MNT_DIR="/mnt/iso"
BOOT_VMLINUZ="/boot/vmlinuz-kdeneon-iso"
BOOT_INITRD="/boot/initrd-kdeneon-iso"
GRUB_SNIPPET="/etc/grub.d/40_custom"
NEON_INDEX="https://files.kde.org/neon/images/user/current/"

need() { command -v "$1" >/dev/null 2>&1 || { echo "[ERR] Missing $1"; exit 1; }; }

[[ $EUID -eq 0 ]] || { echo "Run as root: sudo bash $0"; exit 1; }
need awk; need grep; need sort
need wget || need curl

echo "[INFO] Finding latest KDE neon ISO…"
if command -v wget >/dev/null; then
  LATEST=$(wget -qO- "$NEON_INDEX" | grep -oE 'neon-user-[0-9-]+\.iso' | sort -V | tail -n1)
else
  LATEST=$(curl -sL "$NEON_INDEX" | grep -oE 'neon-user-[0-9-]+\.iso' | sort -V | tail -n1)
fi
[[ -n "${LATEST:-}" ]] || { echo "[ERR] Could not detect latest ISO on $NEON_INDEX"; exit 1; }
ISO_URL="${NEON_INDEX}${LATEST}"
echo "[OK] Latest ISO: $ISO_URL"

# Space checks
BOOT_FREE=$(df -m /boot | awk 'NR==2{print $4}')
ROOT_FREE=$(df -m / | awk 'NR==2{print $4}')
(( BOOT_FREE < 200 )) && echo "[WARN] /boot has ${BOOT_FREE}MiB free (need ~120MiB). Consider removing old kernels."
(( ROOT_FREE < 6000 )) && echo "[WARN] Root has ${ROOT_FREE}MiB free (ISO ~3GB)."

# Download
mkdir -p "$ISO_DIR"
echo "[INFO] Downloading to $ISO_PATH …"
if command -v wget >/dev/null; then
  wget -c "$ISO_URL" -O "${ISO_PATH}.part"
else
  curl -L "$ISO_URL" -o "${ISO_PATH}.part"
fi
mv -f "${ISO_PATH}.part" "$ISO_PATH"
sync
echo "[OK] ISO saved."

# Mount & copy kernel/initrd from casper
mkdir -p "$MNT_DIR"
mountpoint -q "$MNT_DIR" || mount -o loop,ro "$ISO_PATH" "$MNT_DIR"
CASPER="$MNT_DIR/casper"
[[ -d "$CASPER" ]] || { echo "[ERR] $CASPER not found in ISO"; exit 1; }

KERNEL=""
for k in "$CASPER/vmlinuz" "$CASPER/vmlinuz.efi" "$CASPER/vmlinuz.efi.signed"; do
  [[ -f "$k" ]] && KERNEL="$k" && break
done
INITRD=""
for i in "$CASPER/initrd" "$CASPER/initrd.img"; do
  [[ -f "$i" ]] && INITRD="$i" && break
done
[[ -n "$KERNEL" && -n "$INITRD" ]] || { echo "[ERR] Could not find casper kernel/initrd"; exit 1; }

cp -f "$KERNEL" "$BOOT_VMLINUZ"
cp -f "$INITRD" "$BOOT_INITRD"
sync
umount "$MNT_DIR" || true
rmdir "$MNT_DIR" 2>/dev/null || true
echo "[OK] Kernel/initrd copied to /boot."

# Add GRUB entry (idempotent)
echo "[INFO] Writing GRUB entry to $GRUB_SNIPPET …"
if ! grep -q '### BEGIN kdeneon-iso' "$GRUB_SNIPPET" 2>/dev/null; then
  cat >>"$GRUB_SNIPPET" <<'EOF'

### BEGIN kdeneon-iso
menuentry "KDE neon ISO (from disk)" {
    insmod part_gpt
    insmod part_msdos
    insmod ext2
    insmod xfs
    insmod btrfs
    insmod fat
    insmod iso9660
    insmod search_fs_file
    insmod linux
    insmod gzio

    # Find the partition holding our copied kernel
    search --no-floppy --set=root --file /boot/vmlinuz-kdeneon-iso

    echo "Loading KDE neon live kernel/initrd…"
    linux   /boot/vmlinuz-kdeneon-iso boot=casper iso-scan/filename=/iso/kdeneon.iso noprompt noeject toram ---
    initrd  /boot/initrd-kdeneon-iso
}
### END kdeneon-iso
EOF
else
  echo "[INFO] Existing entry found; not duplicating."
fi

# Update GRUB
if command -v update-grub >/dev/null 2>&1; then
  update-grub
else
  grub-mkconfig -o /boot/grub/grub.cfg
fi

echo
echo "==============================================================="
echo "[DONE] KDE neon ISO boot is set up."
echo "Next:"
echo "  1) Reboot your PC."
echo "  2) In GRUB, pick:  KDE neon ISO (from disk)"
echo "  3) In the installer:"
echo "     - CLEAN install:  Erase disk and install KDE neon"
echo "     - KEEP files:     Something Else -> select your / partition,"
echo "                       set mount point '/', and DO NOT format."
echo
echo "ISO location: $ISO_PATH  (remove after install if you like)."
echo "==============================================================="
