#!/bin/bash

echo "=== AVAILABLE DRIVES ==="
sudo fdisk -l | grep "Disk /dev/sd"
echo "========================"
echo ""

read -p "Enter the USB drive letter (e.g., if the drive is /dev/sdb, type only b): " LETTER

if [ -z "$LETTER" ]; then
    echo "Error: No letter entered. Aborting."
    exit 1
fi

USB="/dev/sd${LETTER}"
PARTITION="${USB}3"

echo ""
echo "Selected drive: $USB"
echo "Creating persistence on partition: $PARTITION"
read -p "Are you sure? (y/n): " CONFIRM

if [[ "$CONFIRM" != "y" && "$CONFIRM" != "Y" ]]; then
    echo "Aborted."
    exit 1
fi

echo "[1/4] Creating new partition..."
sudo fdisk $USB <<< $(printf "n\np\n\n\n\nw\n")

sleep 2

echo "[2/4] Formatting partition to ext4 (persistence)..."
sudo mkfs.ext4 -L persistence $PARTITION

echo "[3/4] Configuring persistence.conf..."
sudo mkdir -p /mnt/my_usb
sudo mount $PARTITION /mnt/my_usb
echo "/ union" | sudo tee /mnt/my_usb/persistence.conf

echo "[4/4] Finishing and unmounting partition..."
sudo umount /mnt/my_usb

echo ""
echo "DONE! You can now reboot and select 'Live USB Persistence' from the boot menu."
