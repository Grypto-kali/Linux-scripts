#!/bin/bash

# Update package information
echo "Updating package information..."
sudo apt update

# Upgrade system packages
echo "Upgrading system packages..."
sudo apt upgrade -y

# Install required virtualization packages
echo "Installing required virtualization packages..."
sudo apt install --no-install-recommends qemu-system-x86 libvirt-daemon-system libvirt-clients virt-manager gir1.2-spiceclientgtk-3.0 qemu-system-gui qemu-system-modules-spice dnsmasq-base qemu-utils ovmf swtpm swtpm-tools safe-rm xz-utils

sudo adduser $USER libvirt

sudo adduser $USER libvirt-qemu

sudo adduser "$(whoami)" libvirt

sudo adduser "$(whoami)" kvm

sudo systemctl restart libvirtd

sudo virsh -c qemu:///system net-autostart default

sudo virsh -c qemu:///system net-start default
