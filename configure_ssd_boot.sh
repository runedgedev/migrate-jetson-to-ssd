#!/bin/bash
set -e
set -u

# Function to print usage and exit
usage() {
  echo "Usage: $(basename "$0") [OPTIONS]"
  echo
  echo "Script to update system configurations on the SSD and optionally setup data storage."
  echo
  echo "Options:"
  echo "  -d, --destination <device>  Destination disk (default: /dev/nvme0n1)"
  echo "  --setup-data               Create and configure a 'DATA' partition at /ssd (from setup_storage.sh)"
  echo "  -h, --help                 Show this help message and exit"
  echo
  exit 1
}

# Check for root privileges
if [[ $EUID -ne 0 ]]; then
  echo "❌ This script must be run as root." >&2
  exit 1
fi

# Determine who the actual human is (from setup_storage.sh)
REAL_USER=${SUDO_USER:-$USER}
USER_ID=$(id -u "$REAL_USER")
GROUP_ID=$(id -g "$REAL_USER")

# Parse command-line arguments
DESTINATION="/dev/nvme0n1"
SETUP_DATA=false
while [[ $# -gt 0 ]]; do
  case "$1" in
    -d|--destination)
      DESTINATION="$2"
      shift 2
      ;;
    --setup-data)
      SETUP_DATA=true
      shift
      ;;
    -h|--help)
      usage
      ;;
    *)
      echo "Unknown option: $1" >&2
      usage
      ;;
  esac
done

echo "--- 🛠️  Configuring SSD Boot: $DESTINATION ---"

# --- 1. Detect Partitions (from configure_ssd_boot.sh) ---
PARTITIONS=$(lsblk -nr -o NAME -x NAME "$DESTINATION" | sed "s|^|/dev/|")

# Search for EFI and Root partitions
EFI_PART=""
ROOT_PART=""
for PART in $PARTITIONS; do
  LABEL=$(blkid -o value -s PARTLABEL "$PART" 2>/dev/null || true)
  TYPE=$(blkid -o value -s TYPE "$PART" 2>/dev/null || true)

  if [[ "$LABEL" == "esp" ]] && [[ "$TYPE" == "vfat" ]]; then
    EFI_PART="$PART"
  elif [[ "$LABEL" == "APP" ]] && [[ "$TYPE" == "ext4" ]]; then
    ROOT_PART="$PART"
  fi
done

if [[ -z "$ROOT_PART" ]]; then
  # Fallback to partition 1 if labels fail (similar to fix_boot.sh's assumption)
  if [[ "$DESTINATION" == *"nvme"* ]]; then
      ROOT_PART="${DESTINATION}p1"
  else
      ROOT_PART="${DESTINATION}1"
  fi
  echo "⚠️ Warning: Root partition with label 'APP' not found. Falling back to $ROOT_PART."
fi

if [[ -z "$EFI_PART" ]]; then
  echo "❌ Error: EFI partition with label 'esp' not found on $DESTINATION." >&2
  exit 1
fi

echo "Detected root partition: $ROOT_PART"
echo "Detected EFI partition: $EFI_PART"

# --- 2. Update Boot Configuration ---
MOUNT_POINT="/mnt/ssd_config_$(date +%s)"
mkdir -p "$MOUNT_POINT"
mount "$ROOT_PART" "$MOUNT_POINT"

# Get UUIDs
EFI_UUID=$(blkid -o value -s UUID "$EFI_PART")
ROOT_PARTUUID=$(blkid -o value -s PARTUUID "$ROOT_PART")

echo "EFI UUID: $EFI_UUID"
echo "Root PARTUUID: $ROOT_PARTUUID"

# Update extlinux.conf
EXTLINUX_CONF="$MOUNT_POINT/boot/extlinux/extlinux.conf"
if [[ -f "$EXTLINUX_CONF" ]]; then
  echo "Updating $EXTLINUX_CONF with root=PARTUUID=$ROOT_PARTUUID..."
  cp -p "$EXTLINUX_CONF" "${EXTLINUX_CONF}.bak"
  sed -i "s|root=[^ ]*|root=PARTUUID=${ROOT_PARTUUID}|" "$EXTLINUX_CONF"
else
  echo "❌ Error: $EXTLINUX_CONF not found."
  umount "$MOUNT_POINT" && rmdir "$MOUNT_POINT"
  exit 1
fi

# Update fstab (Logic from configure_ssd_boot.sh)
FSTAB="$MOUNT_POINT/etc/fstab"
if [[ -f "$FSTAB" ]]; then
  echo "Updating $FSTAB with EFI UUID=$EFI_UUID..."
  cp -p "$FSTAB" "${FSTAB}.bak"
  sed -i "/\\/boot\\/efi / s|UUID=[^ ]*|UUID=${EFI_UUID}|" "$FSTAB"
else
  echo "❌ Error: $FSTAB not found."
  umount "$MOUNT_POINT" && rmdir "$MOUNT_POINT"
  exit 1
fi

# --- 3. Optional Storage Expansion ---
if [ "$SETUP_DATA" = true ]; then
  echo "--- 📦 Setting up Data Partition ---"

  # Check for unallocated space
  FREE_SPACE=$(sgdisk -p "$DESTINATION" | grep "Total free space is" | awk '{print $5}') || true
  if [ -n "$FREE_SPACE" ] && [ "$FREE_SPACE" -gt 2048 ]; then
      echo "Creating new data partition..."
      sgdisk -n 0:0:0 -t 0:8300 -c 0:"DATA" "$DESTINATION"
      partprobe "$DESTINATION"
      sleep 2

      # Identify new partition
      NEW_PART_NUM=$(sgdisk -p "$DESTINATION" | grep "^ " | awk '{print $1}' | sort -n | tail -1)
      if [[ "$DESTINATION" == *"nvme"* ]]; then
          DATA_PART="${DESTINATION}p${NEW_PART_NUM}"
      else
          DATA_PART="${DESTINATION}${NEW_PART_NUM}"
      fi

      echo "Formatting $DATA_PART (EXT4)..."
      mkfs.ext4 -F "$DATA_PART"
      DATA_UUID=$(blkid -s UUID -o value "$DATA_PART")

      # Update fstab on SSD
      TARGET_MOUNT="/ssd"
      if grep -qs "$TARGET_MOUNT" "$FSTAB"; then
          echo "⚠️  Note: $TARGET_MOUNT already exists in fstab."
      else
          echo "Writing mount entry to fstab..."
          echo "UUID=$DATA_UUID  $TARGET_MOUNT  ext4  defaults  0  2" >> "$FSTAB"
      fi

      # Create directory on SSD and set ownership
      mkdir -p "$MOUNT_POINT$TARGET_MOUNT"
      chown -R "$USER_ID":"$GROUP_ID" "$MOUNT_POINT$TARGET_MOUNT"
      chmod -R 755 "$MOUNT_POINT$TARGET_MOUNT"
      echo "✅ Data partition configured at $TARGET_MOUNT for $REAL_USER."
  else
      echo "⚠️  Skipping data partition: No significant unallocated space found."
  fi
fi

# Cleanup
sync
umount "$MOUNT_POINT"
rmdir "$MOUNT_POINT"

echo "--- ✅ Success! System configurations updated. ---"
echo "You may need to change the boot order in BIOS/UEFI to prioritize the SSD."
