#!/bin/bash
#
# Kali Linux Live USB persistence helper
# Based on:
#   https://www.kali.org/docs/usb/usb-persistence/
#   https://www.kali.org/docs/usb/usb-persistence-encryption/
#
# Prerequisite: the Kali Live ISO has already been written to the USB drive
# (for example with dd), so partitions 1 and 2 exist and partition 3 is free.

MOUNT_POINT="/mnt/my_usb"
MAPPER_NAME="my_usb"
USB=""
PARTITION=""

# ---------------------------------------------------------------------------
# Helpers
# ---------------------------------------------------------------------------

cleanup() {
    # Make sure nothing is left mounted or opened if a step fails.
    if mountpoint -q "$MOUNT_POINT" 2>/dev/null; then
        sudo umount "$MOUNT_POINT"
    fi
    if [ -e "/dev/mapper/$MAPPER_NAME" ]; then
        sudo cryptsetup luksClose "$MAPPER_NAME"
    fi
}
trap cleanup EXIT

confirm() {
    local answer
    read -rp "$1 (y/n): " answer
    [[ "$answer" == "y" || "$answer" == "Y" ]]
}

select_drive() {
    echo ""
    echo "=== AVAILABLE DRIVES ==="
    lsblk -d -o NAME,SIZE,MODEL,TRAN,RM | grep -E '^(NAME|sd)'
    echo "========================"
    echo ""

    local letter
    read -rp "Enter the USB drive letter (e.g., if the drive is /dev/sdb, type only b): " letter

    if [[ ! "$letter" =~ ^[a-z]$ ]]; then
        echo "Error: enter exactly one lowercase letter."
        return 1
    fi

    local candidate="/dev/sd${letter}"
    if [ ! -b "$candidate" ]; then
        echo "Error: $candidate does not exist."
        return 1
    fi

    # Refuse to touch the drive that holds the running system.
    if lsblk -nr -o MOUNTPOINT "$candidate" | grep -qx "/"; then
        echo "Error: $candidate contains the root filesystem of this system. Aborting."
        return 1
    fi

    USB="$candidate"
    PARTITION="${USB}3"
    echo "Selected drive: $USB (persistence partition: $PARTITION)"
    return 0
}

create_partition() {
    if [ -b "$PARTITION" ]; then
        echo "Error: $PARTITION already exists. Remove it first or use a fresh Kali Live USB."
        return 1
    fi

    echo "Creating new partition..."
    printf "p\nn\np\n\n\n\np\nw\n" | sudo fdisk "$USB" || return 1
    sudo partprobe "$USB"
    sleep 2

    if [ ! -b "$PARTITION" ]; then
        echo "Error: $PARTITION was not created."
        return 1
    fi
    return 0
}

write_persistence_conf() {
    # $1 = device to mount
    sudo mkdir -p "$MOUNT_POINT" || return 1
    sudo mount "$1" "$MOUNT_POINT" || return 1
    echo "/ union" | sudo tee "$MOUNT_POINT/persistence.conf" > /dev/null
    sudo umount "$MOUNT_POINT"
}

# ---------------------------------------------------------------------------
# Menu actions
# ---------------------------------------------------------------------------

setup_plain() {
    echo ""
    echo "Plain (unencrypted) persistence on $PARTITION"
    confirm "Are you sure? This changes the partition table of $USB" || { echo "Aborted."; return; }

    echo "[1/4] Creating new partition..."
    create_partition || return

    echo "[2/4] Formatting partition to ext4 (label: persistence)..."
    sudo mkfs.ext4 -L persistence "$PARTITION" || return

    echo "[3/4] Writing persistence.conf..."
    write_persistence_conf "$PARTITION" || return

    echo "[4/4] Done."
    echo ""
    echo "DONE! Reboot and select 'Live USB Persistence' from the boot menu."
}

setup_encrypted() {
    echo ""
    echo "Encrypted (LUKS) persistence on $PARTITION"
    echo "You will be asked to type a passphrase. Do not forget it, it cannot be recovered."
    confirm "Are you sure? This changes the partition table of $USB" || { echo "Aborted."; return; }

    echo "[1/6] Creating new partition..."
    create_partition || return

    echo "[2/6] Encrypting partition with LUKS..."
    sudo cryptsetup --verbose --verify-passphrase luksFormat "$PARTITION" || return

    echo "[3/6] Opening encrypted partition..."
    sudo cryptsetup luksOpen "$PARTITION" "$MAPPER_NAME" || return

    echo "[4/6] Formatting to ext4 (label: persistence)..."
    sudo mkfs.ext4 -L persistence "/dev/mapper/$MAPPER_NAME" || return

    echo "[5/6] Writing persistence.conf..."
    write_persistence_conf "/dev/mapper/$MAPPER_NAME" || return

    echo "[6/6] Closing encrypted partition..."
    sudo cryptsetup luksClose "$MAPPER_NAME" || return

    echo ""
    echo "DONE! Reboot and select 'Live USB Encrypted Persistence' from the boot menu."
    echo "Tip: use option 3 in this menu to back up the LUKS header."
}

backup_header() {
    echo ""
    if ! sudo cryptsetup isLuks "$PARTITION" 2>/dev/null; then
        echo "Error: $PARTITION is not a LUKS partition."
        return
    fi

    local tmpdir
    tmpdir="$(mktemp -d)" || return
    local plain="$tmpdir/luksheader.back"
    local out="$PWD/luksheader.back.enc"

    sudo cryptsetup luksHeaderBackup --header-backup-file "$plain" "$PARTITION" || { rm -rf "$tmpdir"; return; }

    echo "Choose a password to encrypt the header backup:"
    sudo openssl enc -e -aes-256-cbc -pbkdf2 -iter 100000 -in "$plain" -out "$out"
    local status=$?

    sudo shred -u "$plain"
    rm -rf "$tmpdir"

    if [ $status -eq 0 ]; then
        echo "Encrypted header backup saved to: $out"
        echo "Store it somewhere safe, NOT on the same USB drive."
        echo "To restore later:"
        echo "  sudo openssl enc -d -aes-256-cbc -pbkdf2 -iter 100000 -in luksheader.back.enc -out luksheader.back"
        echo "  sudo cryptsetup luksHeaderRestore --header-backup-file luksheader.back $PARTITION"
    else
        echo "Error: header backup failed."
    fi
}

setup_nuke() {
    echo ""
    echo "Nuke password (emergency self destruction of encrypted data)"
    echo "Source: https://www.kali.org/docs/usb/usb-persistence-encryption/"
    echo ""
    echo "This step must be run INSIDE Kali, booted from the encrypted persistence USB."
    echo "If you enter the nuke password at the LUKS prompt during boot, the LUKS"
    echo "keyslots are wiped and the data becomes permanently unreadable."
    echo "Only a LUKS header backup (menu option 3) can bring the data back."
    echo ""

    if ! command -v apt > /dev/null 2>&1 || ! grep -qi "kali" /etc/os-release 2>/dev/null; then
        echo "Warning: this does not look like a Kali system."
        confirm "Continue anyway?" || { echo "Aborted."; return; }
    fi

    confirm "Have you already made a LUKS header backup?" || {
        echo "Make a header backup first (menu option 3), then run this option again."
        return
    }

    sudo apt install -y cryptsetup-nuke-password || return

    echo ""
    echo "You will now be asked to enter the nuke password."
    echo "Choose one that is different from your real LUKS passphrase."
    sudo dpkg-reconfigure cryptsetup-nuke-password || return

    echo ""
    echo "DONE! The password hash is stored in /etc/cryptsetup-nuke-password/password_hash"
    echo "and is built into the initrd. It works with all encrypted partitions that"
    echo "are unlocked at boot time."
    echo ""
    echo "To restore the data after a nuke, decrypt and restore the header backup:"
    echo "  sudo openssl enc -d -aes-256-cbc -pbkdf2 -iter 100000 -in luksheader.back.enc -out luksheader.back"
    echo "  sudo cryptsetup luksHeaderRestore --header-backup-file luksheader.back $PARTITION"
    echo "Then reboot and use your normal LUKS passphrase."
    echo ""
    echo "Recommendation: test the nuke password once with a throwaway USB first."
}

# ---------------------------------------------------------------------------
# Main
# ---------------------------------------------------------------------------

until select_drive; do
    confirm "Try again?" || exit 1
done

while true; do
    echo ""
    echo "================ MENU ================"
    echo " Drive: $USB"
    echo " 1) Add persistence (unencrypted)"
    echo " 2) Add encrypted persistence (LUKS)"
    echo " 3) Back up LUKS header (encrypted persistence only)"
    echo " 4) Set up nuke password (run inside Kali on the USB)"
    echo " 5) Change drive"
    echo " 0) Quit"
    echo "======================================"
    read -rp "Choose an option: " CHOICE

    case "$CHOICE" in
        1) setup_plain ;;
        2) setup_encrypted ;;
        3) backup_header ;;
        4) setup_nuke ;;
        5) select_drive ;;
        0) echo "Bye."; exit 0 ;;
        *) echo "Invalid option." ;;
    esac
done
