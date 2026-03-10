#!/bin/bash

# ==============================================================================
# KVM/QEMU Virtualization Setup Script
# Sets up a complete KVM/QEMU virtualization environment with virt-manager
# ==============================================================================

# Update the local package index to ensure we get the latest package versions
echo "Updating package information..."
sudo apt update

# Upgrade all installed packages to their latest available versions
# The -y flag automatically confirms prompts
echo "Upgrading system packages..."
sudo apt upgrade -y

# Install the required KVM/QEMU virtualization stack:
#   qemu-system-x86          - QEMU emulator for x86/x86_64 guests
#   libvirt-daemon-system    - Libvirt daemon for managing virtualization
#   libvirt-clients          - CLI tools for interacting with libvirt (virsh, etc.)
#   virt-manager             - GUI front-end for managing virtual machines
#   gir1.2-spiceclientgtk-3.0 - GTK widget for SPICE remote display protocol
#   qemu-system-gui          - GTK-based display for QEMU
#   qemu-system-modules-spice - SPICE display modules for QEMU
#   dnsmasq-base             - Lightweight DNS/DHCP server for VM networking
#   qemu-utils               - Utilities for working with QEMU disk images (qemu-img, etc.)
#   ovmf                     - UEFI firmware for virtual machines
#   swtpm / swtpm-tools      - Software TPM emulator (required for Windows 11 VMs)
#   safe-rm                  - Wrapper around rm to prevent accidental deletions
#   xz-utils                 - Compression tools used for some VM image formats
echo "Installing required virtualization packages..."
sudo apt install --no-install-recommends qemu-system-x86 libvirt-daemon-system libvirt-clients virt-manager gir1.2-spiceclientgtk-3.0 qemu-system-gui qemu-system-modules-spice dnsmasq-base qemu-utils ovmf swtpm swtpm-tools safe-rm xz-utils

# Add the current user to the libvirt group to allow managing VMs without sudo.
# Both $USER and $(whoami) are used here for compatibility across different
# environments where one or the other might not be set correctly.
sudo adduser $USER libvirt
sudo adduser $USER libvirt-qemu
sudo adduser "$(whoami)" libvirt

# Add the current user to the kvm group to allow direct access to the
# /dev/kvm device node, which is required for hardware-accelerated virtualization
sudo adduser "$(whoami)" kvm

# Restart the libvirt daemon to apply group membership changes
# and pick up any configuration changes from the installation
sudo systemctl restart libvirtd

# Configure the default NAT network to start automatically when libvirtd starts,
# so VMs have network access without any manual intervention after a reboot
sudo virsh -c qemu:///system net-autostart default

# Start the default NAT network immediately in the current session,
# without requiring a reboot
sudo virsh -c qemu:///system net-start default
