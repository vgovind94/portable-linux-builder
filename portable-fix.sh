#!/usr/bin/env bash
# portable-fix.sh
# Runs inside the Linux LIVE session in the VM AFTER the OS installer finishes (do NOT reboot first):
#     sudo mkdir -p /tmp/pf && sudo mount -L PORTFIX /tmp/pf && sudo bash /tmp/pf/portable-fix.sh -y
#
# Options:
#   -y, --yes    Skip confirmation prompt (fully automatic)
#   /dev/sdX     Optional explicit target disk path

set -euo pipefail
[[ $EUID -eq 0 ]] || exec sudo bash "$0" "$@"

ASSUME_YES=0
TARGET_ARG=""
for arg in "$@"; do
  case "$arg" in
    -y|--yes) ASSUME_YES=1 ;;
    /dev/*)   TARGET_ARG="$arg" ;;
  esac
done

MNT=/tmp/portable-root
ESP_GUID="c12a7328-f81f-11d2-ba4b-00a0c93ec93b"

die() { echo -e "\n[ERROR] $*" >&2; exit 1; }
say() { echo -e "\n==> $*"; }

# ---------- 1. Locate the target disk ----------
disk="$TARGET_ARG"
if [[ -z "$disk" ]]; then
  mapfile -t cands < <(
    lsblk -lnpo NAME,PARTTYPE,PKNAME \
      | awk -v g="$ESP_GUID" 'tolower($2)==g {print $3}' \
      | sort -u \
      | grep -v '^/dev/sr' || true
  )
  (( ${#cands[@]} == 1 )) || die "Expected exactly one disk with an EFI partition, found: ${cands[*]:-none}. Run: bash $0 /dev/sdX"
  disk="${cands[0]}"
fi

[[ -b "$disk" ]] || die "Not a block device: $disk"

echo "Target disk:"
lsblk -o NAME,SIZE,MODEL,FSTYPE,LABEL "$disk"
if (( ! ASSUME_YES )); then
  read -rp $'\nIs this the external SSD you just installed Linux on? [y/N] ' ok
  [[ "$ok" =~ ^[Yy]$ ]] || die "Aborted by user."
else
  echo "Auto-confirmed (-y)."
fi

# ---------- 2. Find ESP and largest Linux root partition ----------
esp="$(lsblk -lnpo NAME,PARTTYPE "$disk" | awk -v g="$ESP_GUID" 'tolower($2)==g {print $1; exit}')"
[[ -n "$esp" ]] || die "No EFI System Partition found on $disk."

root=""; rootsize=0; rootfs=""
while read -r line; do
  NAME=""; FSTYPE=""; SIZE=0; TYPE=""
  eval "$line"
  [[ "$TYPE" == part ]] || continue
  case "$FSTYPE" in
    btrfs|ext4|xfs|f2fs|crypto_LUKS) ;;
    *) continue ;;
  esac
  if (( SIZE > rootsize )); then
    root="$NAME"; rootsize="$SIZE"; rootfs="$FSTYPE"
  fi
done < <(lsblk -nbpPo NAME,FSTYPE,SIZE,TYPE "$disk")

[[ -n "$root" ]] || die "No Linux root partition found on $disk."

opened_luks=0
if [[ "$rootfs" == crypto_LUKS ]]; then
  echo "Root partition is encrypted. Enter your disk passphrase:"
  cryptsetup open "$root" portableroot
  opened_luks=1
  root=/dev/mapper/portableroot
  rootfs="$(blkid -o value -s TYPE "$root")"
fi

cleanup() {
  umount -R "$MNT" 2>/dev/null || true
  if (( opened_luks )); then
    cryptsetup close portableroot 2>/dev/null || true
  fi
}
trap cleanup EXIT

# ---------- 3. Mount root & EFI partition ----------
mkdir -p "$MNT"
if [[ "$rootfs" == btrfs ]]; then
  mkdir -p /tmp/btrtop
  mount -o subvolid=5 "$root" /tmp/btrtop
  sub=""
  [[ -d /tmp/btrtop/@ ]] && sub="@"
  umount /tmp/btrtop
  if [[ -n "$sub" ]]; then
    mount -o subvol="$sub" "$root" "$MNT"
  else
    mount "$root" "$MNT"
  fi
else
  mount "$root" "$MNT"
fi

[[ -f "$MNT/etc/fstab" ]] || die "Mounted $root, but /etc/fstab was not found."

espmp="$(awk '$1 !~ /^#/ && $3=="vfat" {print $2; exit}' "$MNT/etc/fstab")"
espmp="${espmp:-/boot/efi}"
mkdir -p "$MNT$espmp"
mount "$esp" "$MNT$espmp"
say "Mounted root=$root ($rootfs) and ESP=$esp at $espmp"

# Bind pseudo-filesystems so chroot tools work across distros
for d in dev dev/pts proc sys run; do
  if [[ -d "$MNT/$d" ]]; then
    mount --bind "/$d" "$MNT/$d"
  fi
done
if [[ -d /sys/firmware/efi/efivars && -d "$MNT/sys/firmware/efi/efivars" ]]; then
  mount --bind /sys/firmware/efi/efivars "$MNT/sys/firmware/efi/efivars" 2>/dev/null || true
fi
if [[ ! -s "$MNT/etc/resolv.conf" && -s /etc/resolv.conf ]]; then
  cp -L /etc/resolv.conf "$MNT/etc/resolv.conf" 2>/dev/null || true
fi

# ---------- 4. Apply portability fixes inside chroot ----------
chroot "$MNT" env ESP="$espmp" bash -s <<'CHROOT'
set -e

echo "== [1/3] Removing VM-only tools & adding common hardware drivers (best effort) =="
if command -v pacman >/dev/null; then
  vmpkgs=$(pacman -Qq virtualbox-guest-utils virtualbox-guest-utils-nox qemu-guest-agent spice-vdagent open-vm-tools xf86-video-vmware 2>/dev/null || true)
  if [[ -n "$vmpkgs" ]]; then
    pacman -Rns --noconfirm $vmpkgs || true
  else
    echo "  No VM-only packages found."
  fi
  pacman -Sy --needed --noconfirm mesa vulkan-radeon vulkan-intel intel-media-driver amd-ucode intel-ucode linux-firmware \
    || echo "  WARNING: Could not install all driver packages (offline?). Run driver setup after first real boot."
  if grep -q '^\[multilib\]' /etc/pacman.conf 2>/dev/null; then
    pacman -S --needed --noconfirm lib32-mesa lib32-vulkan-radeon lib32-vulkan-intel || true
  fi
elif command -v apt-get >/dev/null; then
  echo "  Detected Debian/Ubuntu family (generic drivers are normally already included)."
  apt-get update -qq || true
  apt-get purge -y virtualbox-guest-utils virtualbox-guest-x11 open-vm-tools spice-vdagent 2>/dev/null || true
elif command -v dnf >/dev/null; then
  echo "  Detected Fedora/RHEL family (generic drivers are normally already included)."
  dnf remove -y virtualbox-guest-additions open-vm-tools spice-vdagent 2>/dev/null || true
fi

echo "== [2/3] Making initramfs hardware-independent =="
if command -v mkinitcpio >/dev/null && [[ -f /etc/mkinitcpio.conf ]]; then
  for f in /etc/mkinitcpio.conf /etc/mkinitcpio.conf.d/*.conf; do
    [[ -f "$f" ]] || continue
    if grep -Eq '^[[:space:]]*HOOKS=.*\bautodetect\b' "$f"; then
      sed -i -E '/^[[:space:]]*HOOKS=/ s/[[:space:]]*\bautodetect\b//' "$f"
      echo "  Removed 'autodetect' from HOOKS in $f"
    fi
  done
  mkinitcpio -P
elif command -v dracut >/dev/null; then
  mkdir -p /etc/dracut.conf.d
  echo 'hostonly="no"' > /etc/dracut.conf.d/90-portable.conf
  echo "  Set hostonly=no in /etc/dracut.conf.d/90-portable.conf"
  if command -v dracut-rebuild >/dev/null; then
    dracut-rebuild
  else
    dracut --regenerate-all --force
  fi
elif command -v update-initramfs >/dev/null; then
  if [[ -f /etc/initramfs-tools/initramfs.conf ]]; then
    sed -i -E 's/^MODULES=.*/MODULES=most/' /etc/initramfs-tools/initramfs.conf
  fi
  update-initramfs -u -k all
else
  echo "  WARNING: Unknown initramfs tool - skipped."
fi

echo "== [3/3] Installing universal UEFI fallback loader \\EFI\\BOOT\\BOOTX64.EFI =="
mkdir -p "$ESP/EFI/BOOT"
if [[ -f "$ESP/EFI/systemd/systemd-bootx64.efi" ]]; then
  cp -f "$ESP/EFI/systemd/systemd-bootx64.efi" "$ESP/EFI/BOOT/BOOTX64.EFI"
  echo "  Installed systemd-boot fallback."
elif command -v grub-install >/dev/null && [[ -d /boot/grub ]]; then
  grub-install --target=x86_64-efi --efi-directory="$ESP" --removable --no-nvram
  echo "  Installed GRUB fallback."
elif command -v grub2-install >/dev/null && [[ -d /boot/grub2 ]]; then
  grub2-install --target=x86_64-efi --efi-directory="$ESP" --removable --no-nvram
  echo "  Installed GRUB2 fallback."
elif [[ -f /usr/share/limine/BOOTX64.EFI ]]; then
  cp -f /usr/share/limine/BOOTX64.EFI "$ESP/EFI/BOOT/BOOTX64.EFI"
  if [[ -f /etc/default/limine ]]; then
    if grep -q ENABLE_LIMINE_FALLBACK /etc/default/limine; then
      sed -i -E 's/^#?[[:space:]]*ENABLE_LIMINE_FALLBACK=.*/ENABLE_LIMINE_FALLBACK=yes/' /etc/default/limine
    else
      echo 'ENABLE_LIMINE_FALLBACK=yes' >> /etc/default/limine
    fi
  fi
  echo "  Installed Limine fallback."
elif [[ -f "$ESP/EFI/BOOT/BOOTX64.EFI" ]]; then
  echo "  Fallback loader already exists."
else
  echo "  WARNING: Unknown bootloader - verify $ESP/EFI/BOOT/BOOTX64.EFI manually."
fi

ls -lh "$ESP/EFI/BOOT/"
CHROOT

sync
echo -e "\n================================================================="
echo " DONE - This SSD is now portable and ready for any UEFI PC."
echo " Powering off automatically in 5 seconds (Ctrl+C to cancel)..."
echo "================================================================="
if (( ASSUME_YES )); then
  sleep 5
  poweroff
fi
