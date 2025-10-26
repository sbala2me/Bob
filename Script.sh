#!/usr/bin/env bash
set -euo pipefail

# === Tunables ===============================================================
: "${ISO_SIZE_GIB:=7}"                                 # size of new partition
: "${ISO_LABEL:=KDENISO}"                              # GPT label & FS label
: "${ISO_MOUNT:=/mnt/kdeniso}"                         # temp mount point
: "${ISO_LOCAL_NAME:=kdeneon.iso}"                     # filename on the ISO partition
NEON_INDEX="https://files.kde.org/neon/images/user/current/"

# === Root / tools checks ====================================================
[[ $EUID -eq 0 ]] || { echo "Run as root: sudo bash $0"; exit 1; }
for cmd in lsblk findmnt awk sed grep sort head tail cut printf df parted sfdisk blkid mkfs.ext4 mount umount; do
  command -v "$cmd" >/dev/null || { echo "[ERR] Missing $cmd"; exit 1; }
done

# wget or curl
DL=""; command -v wget >/dev/null && DL="wget -c -O" || command -v curl >/dev/null && DL="curl -L -o" || {
  echo "[ERR] Need wget or curl"; exit 1; }

echo "[INFO] Detecting system disk…"
ROOT_SRC=$(findmnt -no SOURCE /)
# If root is /dev/nvme0n1p3 -> base disk nvme0n1 ; if /dev/sda3 -> sda
DISK="/dev/$(lsblk -no pkname "$ROOT_SRC")"
[[ -n "$DISK" ]] || { echo "[ERR] Could not detect base disk for $ROOT_SRC"; exit 1; }
echo "[OK] Base disk: $DISK (root on $ROOT_SRC)"

# Bail out if LUKS whole-disk scenario (root under /dev/mapper and no outside free)
if [[ "$ROOT_SRC" == /dev/mapper/* ]]; then
  echo "[WARN] Root is on a mapped device ($ROOT_SRC). If your entire $DISK is encrypted/LVM, "
  echo "      there may be no free space to create a new partition."
fi

# Backup partition table
PT_BAK="/root/pt-$(basename "$DISK")-$(date +%Y%m%d-%H%M%S).sfdisk"
echo "[INFO] Backing up partition table to $PT_BAK"
sfdisk -d "$DISK" > "$PT_BAK" || true

echo "[INFO] Checking unallocated free space…"
# Ask parted for free space at end; use MiB units and parse the last "free" segment
FREE_MIB=$(parted -m "$DISK" unit MiB print free | awk -F: '/free/ {gsub("MiB","",$4); sz=$4} END{if (sz=="") sz=0; print int(sz)}')
NEEDED_MIB=$(( ISO_SIZE_GIB * 1024 ))
if (( FREE_MIB < NEEDED_MIB )); then
  echo "[ERR] Not enough unallocated space at end of $DISK. Need ~${NEEDED_MIB}MiB, have ${FREE_MIB}MiB."
  echo "      Free some space or shrink a partition manually, then re-run."
  exit 1
fi
echo "[OK] Found ~${FREE_MIB}MiB free at disk end."

echo "[INFO] Creating a new ${ISO_SIZE_GIB}GiB partition at end of disk…"
# Create at end using negative START relative to end
parted -s "$DISK" unit GiB mkpart "$ISO_LABEL" ext4 "-${ISO_SIZE_GIB}" "100%" || {
  echo "[ERR] parted mkpart failed. Partition table left intact (backup at $PT_BAK)."; exit 1; }

# Re-read partition table
partprobe "$DISK" 2>/dev/null || true
sleep 1

# Find the newly created partition by comparing before/after lists
PARTS_BEFORE=$(mktemp); PARTS_AFTER=$(mktemp)
lsblk -nrpo NAME "$DISK" > "$PARTS_BEFORE"
sleep 1
lsblk -nrpo NAME "$DISK" > "$PARTS_AFTER"   # we’ll re-run after small delay
# (Better: just pick the highest-numbered partition on disk)
NEW_PART=$(comm -13 <(sort "$PARTS_BEFORE") <(sort "$PARTS_AFTER") | tail -n1)
rm -f "$PARTS_BEFORE" "$PARTS_AFTER"
if [[ -z "${NEW_PART:-}" ]]; then
  # fallback: pick max partition
  NEW_PART=$(lsblk -nrpo NAME "$DISK" | tail -n1)
fi
[[ -b "$NEW_PART" ]] || { echo "[ERR] Could not identify new partition."; exit 1; }
echo "[OK] New partition detected: $NEW_PART"

echo "[INFO] Making ext4 filesystem and labeling it $ISO_LABEL…"
mkfs.ext4 -F -L "$ISO_LABEL" "$NEW_PART" >/dev/null

echo "[INFO] Mounting the ISO partition at $ISO_MOUNT…"
mkdir -p "$ISO_MOUNT"
mount "$NEW_PART" "$ISO_MOUNT"

# === Fetch latest KDE neon ISO =============================================
echo "[INFO] Discovering latest KDE neon User Edition ISO…"
INDEX_HTML=$(mktemp)
if command -v wget >/dev/null; then
  wget -qO "$INDEX_HTML" "$NEON_INDEX"
else
  curl -sL "$NEON_INDEX" -o "$INDEX_HTML"
fi
LATEST=$(grep -oE 'neon-user-[0-9-]+\.iso' "$INDEX_HTML" | sort -V | tail -n1 || true)
rm -f "$INDEX_HTML"
[[ -n "${LATEST:-}" ]] || { echo "[ERR] Could not detect latest ISO at $NEON_INDEX"; umount "$ISO_MOUNT"; exit 1; }
ISO_URL="${NEON_INDEX}${LATEST}"
DEST="$ISO_MOUNT/$ISO_LOCAL_NAME"

echo "[INFO] Downloading ISO:"
echo "      $ISO_URL"
$DL "${DEST}.part" "$ISO_URL"
mv -f "${DEST}.part" "$DEST"
sync
ISO_SIZE=$(du -h "$DEST" | awk '{print $1}')
echo "[OK] ISO saved to $DEST (${ISO_SIZE})."

# === Extract casper kernel/initrd to /boot ==================================
echo "[INFO] Mounting ISO loop to extract kernel/initrd…"
TMP="/mnt/iso-loop"
mkdir -p "$TMP"
mount -o loop,ro "$DEST" "$TMP"
CASPER="$TMP/casper"
[[ -d "$CASPER" ]] || { echo "[ERR] No casper dir in ISO!"; umount "$TMP"; umount "$ISO_MOUNT"; exit 1; }

# choose kernel/initrd
KERNEL=""
for k in "$CASPER/vmlinuz" "$CASPER/vmlinuz.efi" "$CASPER/vmlinuz.efi.signed"; do
  [[ -f "$k" ]] && KERNEL="$k" && break
done
INITRD=""
for i in "$CASPER/initrd" "$CASPER/initrd.img"; do
  [[ -f "$i" ]] && INITRD="$i" && break
done
[[ -n "$KERNEL" && -n "$INITRD" ]] || { echo "[ERR] Could not find casper kernel/initrd"; umount "$TMP"; umount "$ISO_MOUNT"; exit 1; }

cp -f "$KERNEL" /boot/vmlinuz-kdeneon-iso
cp -f "$INITRD" /boot/initrd-kdeneon-iso
sync
umount "$TMP"
rmdir "$TMP" 2>/dev/null || true
echo "[OK] Copied kernel/initrd to /boot."

# === Add GRUB entry that searches by label ==================================
GRUB_SNIP="/etc/grub.d/40_custom"
echo "[INFO] Adding GRUB menuentry to $GRUB_SNIP …"
if ! grep -q '### BEGIN kdeneon-iso-part' "$GRUB_SNIP" 2>/dev/null; then
  cat >>"$GRUB_SNIP" <<EOF

### BEGIN kdeneon-iso-part
menuentry "KDE neon ISO (from dedicated ISO partition)" {
    insmod part_gpt
    insmod part_msdos
    insmod ext2
    insmod xfs
    insmod btrfs
    insmod fat
    insmod search_fs_label
    insmod linux
    insmod gzio

    # Find the ISO partition by filesystem label
    search --no-floppy --set=root --label ${ISO_LABEL}

    echo "Loading KDE neon live kernel/initrd…"
    linux   /boot/vmlinuz-kdeneon-iso boot=casper iso-scan/filename=/${ISO_LOCAL_NAME} noprompt noeject toram ---
    initrd  /boot/initrd-kdeneon-iso
}
### END kdeneon-iso-part
EOF
else
  echo "[INFO] GRUB entry already present; not duplicating."
fi

echo "[INFO] Updating GRUB configuration…"
if command -v update-grub >/dev/null 2>&1; then
  update-grub
else
  grub-mkconfig -o /boot/grub/grub.cfg
fi

echo "[CLEANUP] Unmounting ISO partition…"
umount "$ISO_MOUNT" || true
rmdir "$ISO_MOUNT" 2>/dev/null || true

echo
echo "==============================================================="
echo "[DONE] ISO partition created and GRUB entry installed."
echo
echo "Next steps:"
echo "  1) Reboot your system."
echo "  2) In GRUB, choose:  KDE neon ISO (from dedicated ISO partition)"
echo "  3) In the KDE neon installer:"
echo "     - CLEAN install:  Erase disk and install KDE neon"
echo "     - KEEP files:     Something Else -> pick your / partition,"
echo "                       set mount point '/', and DO NOT format."
echo
echo "Notes:"
echo "  - Partition label: ${ISO_LABEL}"
echo "  - ISO path on that partition: /${ISO_LOCAL_NAME}"
echo "  - Partition table backup: ${PT_BAK}"
echo "  - To remove later: delete GRUB block in ${GRUB_SNIP}, remove"
echo "    /boot/vmlinuz-kdeneon-iso and /boot/initrd-kdeneon-iso, "
echo "    and repurpose or delete the ${ISO_LABEL} partition."
echo "==============================================================="
