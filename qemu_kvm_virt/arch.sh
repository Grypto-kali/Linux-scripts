#!/bin/bash

sudo pacman -S qemu-full virt-manager swtpm

echo 'firewall_backend = "iptables"' | sudo tee -a /etc/libvirt/network.conf

sudo usermod -aG libvirt $USER

sudo systemctl enable --now libvirtd.service
sudo systemctl enable --now libvirtd.socket

sudo virsh -c qemu:///system net-start default
sudo virsh -c qemu:///system net-autostart default

sudo ufw route allow from 192.168.122.0/24
