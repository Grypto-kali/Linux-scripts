#!/usr/bin/env bash
#
# luks-setup.sh
#
# Interactive menu for preparing a data disk on Linux:
#   - optional new GPT partition table
#   - optional LUKS2 encryption (password, keyfile or both)
#   - keyfile location chosen by you
#   - filesystem: ext4, btrfs, xfs, exfat or ntfs
#   - mount folder chosen by you
#   - automatic mount at boot, or manual mount from this menu
#   - owner and permissions
#   - optional LUKS header backup
#   - advanced settings: cipher, key size, hash, PBKDF, TRIM, noatime,
#     ext4 reserved space, keyfile size, extra mount options
#
# It also lets you open, close and remove disks it has configured.
#
# Usage:
#   sudo ./luks-setup.sh

set -euo pipefail

BASE_DIR="/root/luks-setup"
REGISTRY_DIR="$BASE_DIR"
REGISTRY="$REGISTRY_DIR/disks.conf"
MARKER_PREFIX="# luks-setup:"
DEFAULT_KEY_DIR="$BASE_DIR/luks-keys"
DEFAULT_HEADER_DIR="$BASE_DIR/headers"

# ---------------------------------------------------------------------------
# Output helpers
# ---------------------------------------------------------------------------

if [[ -t 1 ]]; then
    C_RED=$'\e[31m'; C_GREEN=$'\e[32m'; C_YELLOW=$'\e[33m'
    C_BOLD=$'\e[1m'; C_RESET=$'\e[0m'
else
    C_RED=""; C_GREEN=""; C_YELLOW=""; C_BOLD=""; C_RESET=""
fi

info()  { printf '%s\n' "${C_BOLD}==>${C_RESET} $*"; }
ok()    { printf '%s\n' "${C_GREEN}OK:${C_RESET} $*"; }
warn()  { printf '%s\n' "${C_YELLOW}WARNING:${C_RESET} $*"; }
error() { printf '%s\n' "${C_RED}ERROR:${C_RESET} $*" >&2; }
die()   { error "$*"; exit 1; }
title() { printf '\n%s\n' "${C_BOLD}--- $* ---${C_RESET}"; }

pause() { read -rp "Press Enter to continue..." _; }

# ask_yes_no "Question" default(y/n)
ask_yes_no() {
    local question="$1" default="${2:-n}" answer prompt
    if [[ "$default" == "y" ]]; then prompt="[Y/n]"; else prompt="[y/N]"; fi
    while true; do
        read -rp "$question $prompt " answer
        answer="${answer:-$default}"
        case "${answer,,}" in
            y|yes|k|kylla|kyllä) return 0 ;;
            n|no|e|ei)           return 1 ;;
            *) echo "Please answer y or n." ;;
        esac
    done
}

# ask_text "Question" "default" -> REPLY_TEXT
ask_text() {
    local question="$1" default="${2:-}" answer
    if [[ -n "$default" ]]; then
        read -rp "$question [$default]: " answer
    else
        read -rp "$question: " answer
    fi
    REPLY_TEXT="${answer:-$default}"
}

# menu_select "Question" default_index "Option 1" "Option 2" ... -> MENU_INDEX
menu_select() {
    local question="$1" default="$2" choice i
    shift 2
    local options=("$@")
    echo
    echo "$question"
    for i in "${!options[@]}"; do
        printf '  %d) %s\n' "$((i + 1))" "${options[$i]}"
    done
    while true; do
        read -rp "Choose [$default]: " choice
        choice="${choice:-$default}"
        if [[ "$choice" =~ ^[0-9]+$ ]] && (( choice >= 1 && choice <= ${#options[@]} )); then
            MENU_INDEX="$choice"
            return 0
        fi
        echo "Invalid choice."
    done
}

# ---------------------------------------------------------------------------
# System checks
# ---------------------------------------------------------------------------

require_root() {
    if [[ $EUID -ne 0 ]]; then
        echo "This script needs root privileges. Restarting with sudo..."
        exec sudo -- "$0" "$@"
    fi
}

require_commands() {
    local missing=() cmd
    for cmd in cryptsetup lsblk blkid wipefs mount umount findmnt systemctl awk; do
        command -v "$cmd" >/dev/null 2>&1 || missing+=("$cmd")
    done
    if (( ${#missing[@]} > 0 )); then
        die "Missing required commands: ${missing[*]}"
    fi
}

# Strips a btrfs subvolume suffix like /dev/mapper/root[/@home]
clean_source() {
    local src="$1"
    printf '%s' "${src%%\[*}"
}

# True if the given path is stored on an encrypted (crypt) device.
path_on_encrypted_fs() {
    local p="$1" src
    while [[ ! -e "$p" ]]; do p="$(dirname "$p")"; done
    src="$(clean_source "$(findmnt -nro SOURCE --target "$p" | head -n1)")"
    [[ -b "$src" ]] || return 1
    grep -qx crypt <<< "$(lsblk -nso TYPE "$src" 2>/dev/null)"
}

# True if the device or anything on top of it is mounted, used as swap,
# or opened (encryption, LVM, RAID).
device_in_use() {
    local dev="$1" child name mounts
    while read -r child; do
        mounts="$(lsblk -dnro MOUNTPOINTS "$child" 2>/dev/null | tr -d '[:space:]')"
        if [[ -n "$mounts" ]]; then
            return 0
        fi
        name="$(basename "$(readlink -f "$child")")"
        if [[ -n "$(ls -A "/sys/class/block/$name/holders" 2>/dev/null)" ]]; then
            return 0
        fi
    done < <(lsblk -nrpo NAME "$dev" 2>/dev/null)
    return 1
}

is_ssd() {
    local dev="$1" disk
    disk="$dev"
    if [[ "$(lsblk -dnro TYPE "$dev")" == "part" ]]; then
        disk="$(lsblk -dnpro PKNAME "$dev")"
    fi
    [[ "$(lsblk -dnro ROTA "$disk" 2>/dev/null)" == "0" ]]
}

# Path of the first partition of a disk (sda -> sda1, nvme0n1 -> nvme0n1p1)
first_partition_path() {
    local disk="$1"
    if [[ "$disk" =~ [0-9]$ ]]; then
        printf '%s' "${disk}p1"
    else
        printf '%s' "${disk}1"
    fi
}

fs_tool() {
    case "$1" in
        ext4)  echo "mkfs.ext4" ;;
        btrfs) echo "mkfs.btrfs" ;;
        xfs)   echo "mkfs.xfs" ;;
        exfat) echo "mkfs.exfat" ;;
        ntfs)  echo "mkfs.ntfs" ;;
    esac
}

fs_package() {
    case "$1" in
        ext4)  echo "e2fsprogs" ;;
        btrfs) echo "btrfs-progs" ;;
        xfs)   echo "xfsprogs" ;;
        exfat) echo "exfatprogs" ;;
        ntfs)  echo "ntfs-3g" ;;
    esac
}

fs_label_max() {
    case "$1" in
        ext4)  echo 16 ;;
        btrfs) echo 64 ;;
        xfs)   echo 12 ;;
        exfat) echo 11 ;;
        ntfs)  echo 32 ;;
    esac
}

# Filesystems without Linux permissions need uid/gid/umask mount options.
fs_is_foreign() {
    [[ "$1" == "exfat" || "$1" == "ntfs" ]]
}

ntfs_driver() {
    if grep -qw ntfs3 /proc/filesystems 2>/dev/null || modprobe -n ntfs3 >/dev/null 2>&1; then
        echo "ntfs3"
    else
        echo "ntfs-3g"
    fi
}

# ---------------------------------------------------------------------------
# Registry of disks configured by this script
# Fields (tab separated):
#   name  encrypted  source  mountpoint  keyfile  automount  fstype  discard  created
# ---------------------------------------------------------------------------

registry_has() {
    [[ -f "$REGISTRY" ]] || return 1
    awk -F'\t' -v n="$1" '$1 == n {found=1} END {exit !found}' "$REGISTRY"
}

registry_add() {
    install -d -m 700 "$REGISTRY_DIR"
    [[ -f "$REGISTRY" ]] || install -m 600 /dev/null "$REGISTRY"
    printf '%s\n' "$(IFS=$'\t'; echo "$*")" >> "$REGISTRY"
}

registry_remove() {
    local name="$1" tmp
    [[ -f "$REGISTRY" ]] || return 0
    tmp="$(mktemp)"
    awk -F'\t' -v n="$name" '$1 != n' "$REGISTRY" > "$tmp"
    cat "$tmp" > "$REGISTRY"
    rm -f "$tmp"
}

registry_count() {
    if [[ -f "$REGISTRY" ]]; then
        grep -c . "$REGISTRY" || true
    else
        echo 0
    fi
}

# ---------------------------------------------------------------------------
# crypttab / fstab editing
# Every entry is written as two lines:
#   # luks-setup:NAME
#   <entry>
# so it can be removed later.
# ---------------------------------------------------------------------------

backup_file() {
    local file="$1" stamp
    stamp="$(date +%Y%m%d-%H%M%S)"
    if [[ -f "$file" ]]; then
        cp -a "$file" "$file.bak-$stamp"
        ok "Backup created: $file.bak-$stamp"
    fi
}

ensure_trailing_newline() {
    local file="$1"
    if [[ -s "$file" && -n "$(tail -c1 "$file")" ]]; then
        echo >> "$file"
    fi
}

add_marker_entry() {
    local file="$1" name="$2" line="$3"
    if [[ ! -e "$file" ]]; then
        install -m 644 /dev/null "$file"
    fi
    ensure_trailing_newline "$file"
    printf '%s\n%s\n' "$MARKER_PREFIX$name" "$line" >> "$file"
}

remove_marker_entry() {
    local file="$1" name="$2" tmp
    [[ -f "$file" ]] || return 0
    grep -qxF "$MARKER_PREFIX$name" "$file" || return 0
    tmp="$(mktemp)"
    awk -v m="$MARKER_PREFIX$name" 'skip {skip=0; next} $0 == m {skip=1; next} {print}' "$file" > "$tmp"
    cat "$tmp" > "$file"
    rm -f "$tmp"
}

# ---------------------------------------------------------------------------
# Disk selection
# ---------------------------------------------------------------------------

# Reads one lsblk column for one device, without escape codes like \x20
lsblk_value() {
    local dev="$1" column="$2" value
    value="$(lsblk -dno "$column" "$dev" 2>/dev/null || true)"
    value="${value#"${value%%[![:space:]]*}"}"
    value="${value%"${value##*[![:space:]]}"}"
    # Fallback when udev has no information yet
    if [[ -z "$value" && ( "$column" == "FSTYPE" || "$column" == "LABEL" ) ]]; then
        local tag="TYPE"
        [[ "$column" == "LABEL" ]] && tag="LABEL"
        value="$(blkid -p -o value -s "$tag" "$dev" 2>/dev/null || true)"
    fi
    printf '%s' "$value"
}

# True if the device has a filesystem, encryption or partitions on it
device_has_data() {
    local dev="$1" child
    while read -r child; do
        if [[ -n "$(lsblk_value "$child" FSTYPE)" ]]; then
            return 0
        fi
    done < <(lsblk -nrpo NAME "$dev" 2>/dev/null)
    if [[ "$(lsblk_value "$dev" TYPE)" == "disk" ]] &&
       (( $(lsblk -nro TYPE "$dev" | grep -c '^part$' || true) > 0 )); then
        return 0
    fi
    return 1
}

list_devices() {
    DEVICES=()
    DEVICE_TYPES=()
    local dev type size fstype model label i=0 shown status color

    printf '\n%s\n' "${C_BOLD}Disks and partitions:${C_RESET}"
    printf '%-4s %-20s %-5s %-8s %-11s %-12s %-10s %s\n' \
        "No." "DEVICE" "TYPE" "SIZE" "CURRENT FS" "LABEL" "STATUS" "MODEL"
    printf '%s\n' "------------------------------------------------------------------------------------------"

    while read -r dev type; do
        [[ "$type" == "disk" || "$type" == "part" ]] || continue
        case "$dev" in
            /dev/loop*|/dev/zram*|/dev/sr*|/dev/ram*) continue ;;
        esac
        [[ "$(lsblk -dnbro SIZE "$dev" 2>/dev/null)" == "0" ]] && continue

        size="$(lsblk_value "$dev" SIZE)"
        fstype="$(lsblk_value "$dev" FSTYPE)"; fstype="${fstype:--}"
        label="$(lsblk_value "$dev" LABEL)"; label="${label:--}"
        if [[ "$type" == "part" ]]; then
            model=""
            shown="  ${dev}"
        else
            model="$(lsblk_value "$dev" MODEL)"
            shown="$dev"
        fi

        if device_in_use "$dev"; then
            printf '%-4s %-20s %-5s %-8s %-11s %-12s %s%-10s%s %s\n' \
                "-" "$shown" "$type" "$size" "${fstype:0:11}" "${label:0:12}" "$C_RED" "in use" "$C_RESET" "$model"
        else
            i=$((i + 1))
            DEVICES+=("$dev")
            DEVICE_TYPES+=("$type")
            if device_has_data "$dev"; then
                status="has data"; color="$C_YELLOW"
            else
                status="empty"; color="$C_GREEN"
            fi
            printf '%-4s %-20s %-5s %-8s %-11s %-12s %s%-10s%s %s\n' \
                "$i)" "$shown" "$type" "$size" "${fstype:0:11}" "${label:0:12}" "$color" "$status" "$C_RESET" "$model"
        fi
    done < <(lsblk -pnro NAME,TYPE)

    echo
    echo "  in use   = mounted, swap or opened. Cannot be selected (your system disk is here)."
    echo "  has data = contains a filesystem, encryption or partitions. Check carefully!"
    echo "  empty    = no filesystem found."
    echo
    if (( ${#DEVICES[@]} == 0 )); then
        warn "No free disks found."
        return 1
    fi
    return 0
}

choose_device() {
    local choice
    list_devices || return 1
    while true; do
        read -rp "Select a disk or partition by number (q = back): " choice
        if [[ "$choice" == "q" ]]; then
            return 1
        fi
        if [[ "$choice" =~ ^[0-9]+$ ]] && (( choice >= 1 && choice <= ${#DEVICES[@]} )); then
            SELECTED_DEVICE="${DEVICES[$((choice - 1))]}"
            SELECTED_TYPE="${DEVICE_TYPES[$((choice - 1))]}"
            return 0
        fi
        echo "Invalid choice."
    done
}

# ---------------------------------------------------------------------------
# Setup questions
# ---------------------------------------------------------------------------

ask_partitioning() {
    MAKE_PARTITION=0
    [[ "$SELECTED_TYPE" == "disk" ]] || return 0

    local parts
    parts="$(lsblk -nro TYPE "$SELECTED_DEVICE" | grep -c '^part$' || true)"
    title "Partitioning"
    if (( parts > 0 )); then
        warn "This disk has $parts partition(s). They will all be deleted."
    fi
    menu_select "How should the whole disk be used?" 1 \
        "Create a new GPT partition table with one partition (recommended)" \
        "Use the whole disk directly, without a partition table"
    if (( MENU_INDEX == 1 )); then
        command -v parted >/dev/null 2>&1 ||
            die "'parted' is not installed. Install it or choose the second option."
        MAKE_PARTITION=1
    fi
}

ask_name() {
    local default="$1"
    title "Name"
    echo "The name is used for /dev/mapper/NAME, the default mount folder and the"
    echo "default keyfile name."
    while true; do
        ask_text "Name (letters, numbers, - and _)" "$default"
        if [[ ! "$REPLY_TEXT" =~ ^[A-Za-z0-9_-]+$ ]]; then
            echo "Only letters a-z, numbers, - and _ are allowed."
            continue
        fi
        if [[ -e "/dev/mapper/$REPLY_TEXT" ]]; then
            echo "/dev/mapper/$REPLY_TEXT already exists."
            continue
        fi
        if registry_has "$REPLY_TEXT"; then
            echo "This script already has a disk named '$REPLY_TEXT'."
            continue
        fi
        if [[ -f /etc/crypttab ]] &&
           awk -v n="$REPLY_TEXT" '$1 !~ /^#/ && $1 == n {f=1} END {exit !f}' /etc/crypttab; then
            echo "The name '$REPLY_TEXT' is already used in /etc/crypttab."
            continue
        fi
        DISK_NAME="$REPLY_TEXT"
        return 0
    done
}

ask_mountpoint() {
    title "Mount folder"
    while true; do
        ask_text "Folder where the disk will appear" "/mnt/$DISK_NAME"
        local mp="${REPLY_TEXT%/}"
        if [[ "$mp" != /* || "$mp" == "" ]]; then
            echo "The path must start with / and cannot be / itself."
            continue
        fi
        case "$mp" in
            /boot|/boot/*|/etc|/etc/*|/usr|/usr/*|/bin|/sbin|/lib|/lib64|/proc|/sys|/dev|/run|/var|/root|/home)
                echo "$mp is a system folder. Choose another folder."
                continue ;;
        esac
        if findmnt -rno TARGET "$mp" >/dev/null 2>&1; then
            echo "Something is already mounted at $mp."
            continue
        fi
        if [[ -e "$mp" && ! -d "$mp" ]]; then
            echo "$mp exists and is not a folder."
            continue
        fi
        if [[ -d "$mp" && -n "$(ls -A "$mp" 2>/dev/null)" ]]; then
            echo "$mp is not empty. Choose an empty or new folder."
            continue
        fi
        if [[ -f /etc/fstab ]] &&
           awk -v m="$mp" '$1 !~ /^#/ && $2 == m {f=1} END {exit !f}' /etc/fstab; then
            echo "$mp is already used in /etc/fstab."
            continue
        fi
        MOUNT_POINT="$mp"
        return 0
    done
}

ask_encryption() {
    title "Encryption"
    menu_select "Encrypt the disk?" 1 \
        "Yes, encrypt with LUKS2 (recommended)" \
        "No, plain filesystem without encryption"
    if (( MENU_INDEX == 1 )); then ENCRYPT=1; else ENCRYPT=0; fi
}

ask_unlock_method() {
    UNLOCK="password"
    (( ENCRYPT )) || return 0

    local root_enc="no"
    if path_on_encrypted_fs /; then root_enc="yes"; fi

    menu_select "How is the disk unlocked?" 1 \
        "Password + keyfile: keyfile opens it automatically, password works as a backup" \
        "Password only: you type the password every time" \
        "Keyfile only: no password at all (if the keyfile is lost, the data is lost)"
    case "$MENU_INDEX" in
        1) UNLOCK="both" ;;
        2) UNLOCK="password" ;;
        3) UNLOCK="keyfile" ;;
    esac

    if [[ "$UNLOCK" != "password" && "$root_enc" == "no" ]]; then
        warn "Your system disk does not seem to be encrypted. A keyfile stored on it is"
        warn "readable by anyone who gets the computer, which weakens the protection."
        if ! ask_yes_no "Continue with a keyfile anyway?" n; then
            UNLOCK="password"
            echo "Using password only."
        fi
    fi
}

ask_keyfile() {
    KEY_FILE="-"
    [[ "$UNLOCK" != "password" ]] || return 0

    title "Keyfile location"
    echo "The keyfile must be on a disk that is available before this disk is opened,"
    echo "normally your encrypted system disk. Only root can read it."
    local dir file
    while true; do
        ask_text "Folder for the keyfile" "$DEFAULT_KEY_DIR"
        dir="${REPLY_TEXT%/}"
        if [[ "$dir" != /* ]]; then
            echo "The path must start with /."
            continue
        fi
        if [[ "$dir" == "$MOUNT_POINT" || "$dir" == "$MOUNT_POINT"/* ]]; then
            echo "The keyfile cannot be stored on the disk it opens."
            continue
        fi
        if [[ -e "$dir" && ! -d "$dir" ]]; then
            echo "$dir exists and is not a folder."
            continue
        fi
        if ! path_on_encrypted_fs "$dir"; then
            warn "$dir is not on an encrypted disk."
            ask_yes_no "Use it anyway?" n || continue
        fi
        break
    done

    while true; do
        ask_text "Keyfile name" "$DISK_NAME.key"
        file="$REPLY_TEXT"
        if [[ ! "$file" =~ ^[A-Za-z0-9._-]+$ ]]; then
            echo "Only letters, numbers, ., - and _ are allowed."
            continue
        fi
        if [[ -e "$dir/$file" ]]; then
            echo "$dir/$file already exists. Choose another name."
            continue
        fi
        break
    done
    KEY_FILE="$dir/$file"
}

ask_automount() {
    title "Mounting at boot"
    menu_select "When should the disk be mounted?" 1 \
        "Automatically at every boot" \
        "Manually, only when I want (from this script's menu)"
    if (( MENU_INDEX == 1 )); then AUTOMOUNT=1; else AUTOMOUNT=0; fi

    if (( AUTOMOUNT && ENCRYPT )) && [[ "$UNLOCK" == "password" ]]; then
        echo "Note: the password for this disk will be asked during every boot."
    fi
}

ask_filesystem() {
    title "Filesystem"
    local names=(ext4 btrfs xfs exfat ntfs)
    local descs=(
        "ext4   - simple and reliable, best for Linux and Steam games"
        "btrfs  - snapshots, checksums and compression"
        "xfs    - fast with very large files"
        "exfat  - works on Windows and macOS too (no Linux permissions)"
        "ntfs   - Windows format (no Linux permissions)"
    )
    local i
    for i in "${!names[@]}"; do
        if ! command -v "$(fs_tool "${names[$i]}")" >/dev/null 2>&1; then
            descs[$i]="${descs[$i]}  [not installed: $(fs_package "${names[$i]}")]"
        fi
    done

    while true; do
        menu_select "Choose the filesystem:" 1 "${descs[@]}"
        FS_TYPE="${names[$((MENU_INDEX - 1))]}"
        if command -v "$(fs_tool "$FS_TYPE")" >/dev/null 2>&1; then
            break
        fi
        echo "Install the package '$(fs_package "$FS_TYPE")' first, or choose another filesystem."
    done

    if fs_is_foreign "$FS_TYPE"; then
        warn "$FS_TYPE does not support Linux permissions or symbolic links."
        warn "Steam games using Proton usually do not work on it."
    fi

    local max default_label
    max="$(fs_label_max "$FS_TYPE")"
    default_label="${DISK_NAME:0:$max}"
    while true; do
        ask_text "Filesystem label (max $max characters)" "$default_label"
        if [[ ! "$REPLY_TEXT" =~ ^[A-Za-z0-9_-]+$ ]]; then
            echo "Only letters a-z, numbers, - and _ are allowed."
            continue
        fi
        if (( ${#REPLY_TEXT} > max )); then
            echo "Too long. $FS_TYPE allows at most $max characters."
            continue
        fi
        FS_LABEL="$REPLY_TEXT"
        break
    done

    BTRFS_COMPRESS="none"
    if [[ "$FS_TYPE" == "btrfs" ]]; then
        menu_select "btrfs compression:" 1 \
            "zstd  - good compression, fast (recommended)" \
            "lzo   - faster, less compression" \
            "none  - no compression"
        case "$MENU_INDEX" in
            1) BTRFS_COMPRESS="zstd" ;;
            2) BTRFS_COMPRESS="lzo" ;;
            3) BTRFS_COMPRESS="none" ;;
        esac
    fi
}

ask_owner() {
    title "Owner and permissions"
    local default="${SUDO_USER:-}"
    [[ "$default" == "root" ]] && default=""
    while true; do
        ask_text "Owner user (empty = root)" "$default"
        if [[ -z "$REPLY_TEXT" ]]; then
            OWNER_USER=""
            break
        fi
        if id "$REPLY_TEXT" >/dev/null 2>&1; then
            OWNER_USER="$REPLY_TEXT"
            break
        fi
        echo "User '$REPLY_TEXT' does not exist."
    done

    menu_select "Who can access the files?" 1 \
        "Owner can read and write, others can only read (755)" \
        "Only the owner can access the files (700)" \
        "Owner and owner's group can read and write, others can only read (775)"
    case "$MENU_INDEX" in
        1) PERM_MODE="755"; PERM_UMASK="022" ;;
        2) PERM_MODE="700"; PERM_UMASK="077" ;;
        3) PERM_MODE="775"; PERM_UMASK="002" ;;
    esac
}

ask_header_backup() {
    HEADER_BACKUP=""
    (( ENCRYPT )) || return 0
    title "LUKS header backup"
    echo "The header is the small area at the start of the disk that holds the keys."
    echo "If it gets damaged, all data is lost even with the right password."
    echo "A backup lets you repair it. Copy the backup to another disk or USB stick."
    if ask_yes_no "Create a header backup?" y; then
        while true; do
            ask_text "Backup file path" "$DEFAULT_HEADER_DIR/$DISK_NAME-luks-header.img"
            if [[ "$REPLY_TEXT" != /* ]]; then
                echo "The path must start with /."
                continue
            fi
            if [[ "$REPLY_TEXT" == "$MOUNT_POINT"/* ]]; then
                echo "The backup cannot be stored on the disk itself."
                continue
            fi
            if [[ -e "$REPLY_TEXT" ]]; then
                echo "$REPLY_TEXT already exists."
                continue
            fi
            if [[ -e "$(dirname "$REPLY_TEXT")" && ! -d "$(dirname "$REPLY_TEXT")" ]]; then
                echo "$(dirname "$REPLY_TEXT") exists and is not a folder."
                continue
            fi
            HEADER_BACKUP="$REPLY_TEXT"
            break
        done
    fi
}

set_advanced_defaults() {
    CIPHER="aes-xts-plain64"
    KEY_BITS="512"
    HASH="sha256"
    PBKDF="argon2id"
    if is_ssd "$SELECTED_DEVICE"; then DISCARD=1; else DISCARD=0; fi
    KEY_SIZE_BYTES="4096"
    NOATIME=1
    EXT4_RESERVED="1"
    EXTRA_OPTS=""
}

ask_advanced() {
    title "Advanced settings"
    echo "Defaults are good for almost everyone."
    ask_yes_no "Change advanced settings?" n || return 0

    if (( ENCRYPT )); then
        menu_select "Encryption algorithm:" 1 \
            "aes-xts-plain64      - standard, very fast on modern CPUs (recommended)" \
            "serpent-xts-plain64  - conservative design, slower" \
            "twofish-xts-plain64  - alternative, slower"
        case "$MENU_INDEX" in
            1) CIPHER="aes-xts-plain64" ;;
            2) CIPHER="serpent-xts-plain64" ;;
            3) CIPHER="twofish-xts-plain64" ;;
        esac

        menu_select "Key size:" 1 \
            "512 bits (= 256-bit encryption in XTS mode, recommended)" \
            "256 bits (= 128-bit encryption in XTS mode)"
        if (( MENU_INDEX == 1 )); then KEY_BITS="512"; else KEY_BITS="256"; fi

        menu_select "Hash:" 1 "sha256" "sha512"
        if (( MENU_INDEX == 1 )); then HASH="sha256"; else HASH="sha512"; fi

        menu_select "Password protection (PBKDF):" 1 \
            "argon2id - strongest against password guessing (recommended)" \
            "pbkdf2   - older, needed only for some bootloaders"
        if (( MENU_INDEX == 1 )); then PBKDF="argon2id"; else PBKDF="pbkdf2"; fi

        local discard_default="n"
        if (( DISCARD )); then discard_default="y"; fi
        echo
        echo "TRIM keeps SSDs fast. It reveals which blocks are empty, which is"
        echo "a very small privacy trade-off. Useless on hard drives."
        if ask_yes_no "Allow TRIM (discard)?" "$discard_default"; then DISCARD=1; else DISCARD=0; fi

        if [[ "$UNLOCK" != "password" ]]; then
            while true; do
                ask_text "Keyfile size in bytes (64-8192)" "$KEY_SIZE_BYTES"
                if [[ "$REPLY_TEXT" =~ ^[0-9]+$ ]] && (( REPLY_TEXT >= 64 && REPLY_TEXT <= 8192 )); then
                    KEY_SIZE_BYTES="$REPLY_TEXT"
                    break
                fi
                echo "Enter a number between 64 and 8192."
            done
        fi
    else
        if ask_yes_no "Enable continuous TRIM (discard) mount option? (most systems use a weekly timer instead)" n; then
            DISCARD=1
        else
            DISCARD=0
        fi
    fi

    echo
    echo "noatime stops writing the 'last read' time on every file read."
    echo "It reduces disk writes and is safe for almost all uses."
    if ask_yes_no "Use noatime?" y; then NOATIME=1; else NOATIME=0; fi

    if [[ "$FS_TYPE" == "ext4" ]]; then
        echo
        echo "ext4 reserves space for root by default (5%). On a data disk 1% or 0% is"
        echo "enough. Example: on a 1 TB disk, 5% = 50 GB, 1% = 10 GB."
        while true; do
            ask_text "Reserved space in percent (0-50)" "$EXT4_RESERVED"
            if [[ "$REPLY_TEXT" =~ ^[0-9]+$ ]] && (( REPLY_TEXT <= 50 )); then
                EXT4_RESERVED="$REPLY_TEXT"
                break
            fi
            echo "Enter a whole number between 0 and 50."
        done
    fi

    echo
    while true; do
        ask_text "Extra mount options, comma separated (empty = none)" "$EXTRA_OPTS"
        if [[ -z "$REPLY_TEXT" || "$REPLY_TEXT" =~ ^[A-Za-z0-9_=:.,-]+$ ]]; then
            EXTRA_OPTS="$REPLY_TEXT"
            break
        fi
        echo "Invalid characters. Example: nodev,nosuid"
    done
}

ask_password() {
    DISK_PASSWORD=""
    (( ENCRYPT )) || return 0
    [[ "$UNLOCK" != "keyfile" ]] || return 0
    local p1 p2
    title "Password"
    echo "Choose a password for the disk and keep it safe."
    while true; do
        read -rsp "Password: " p1; echo
        if (( ${#p1} < 8 )); then
            echo "Use at least 8 characters."
            continue
        fi
        read -rsp "Password again: " p2; echo
        if [[ "$p1" != "$p2" ]]; then
            echo "Passwords do not match. Try again."
            continue
        fi
        DISK_PASSWORD="$p1"
        unset p1 p2
        return 0
    done
}

# ---------------------------------------------------------------------------
# Summary
# ---------------------------------------------------------------------------

build_mount_options() {
    local opts="defaults,nofail"
    if (( ! AUTOMOUNT )); then opts+=",noauto"; fi
    if (( NOATIME )); then opts+=",noatime"; fi
    if (( DISCARD && ! ENCRYPT )); then opts+=",discard"; fi
    if (( DISCARD && ENCRYPT )) && [[ "$FS_TYPE" != "exfat" && "$FS_TYPE" != "ntfs" ]]; then
        opts+=",discard"
    fi
    if [[ "$FS_TYPE" == "btrfs" && "$BTRFS_COMPRESS" != "none" ]]; then
        opts+=",compress=$BTRFS_COMPRESS"
    fi
    if fs_is_foreign "$FS_TYPE"; then
        local uid=0 gid=0
        if [[ -n "$OWNER_USER" ]]; then
            uid="$(id -u "$OWNER_USER")"
            gid="$(id -g "$OWNER_USER")"
        fi
        opts+=",uid=$uid,gid=$gid,umask=$PERM_UMASK"
    fi
    if [[ -n "$EXTRA_OPTS" ]]; then opts+=",$EXTRA_OPTS"; fi
    MOUNT_OPTS="$opts"

    case "$FS_TYPE" in
        ext4) FSCK_PASS=2 ;;
        *)    FSCK_PASS=0 ;;
    esac
    if [[ "$FS_TYPE" == "ntfs" ]]; then
        FSTAB_TYPE="$(ntfs_driver)"
    else
        FSTAB_TYPE="$FS_TYPE"
    fi
}

print_summary() {
    local size
    size="$(lsblk -dnro SIZE "$SELECTED_DEVICE")"
    title "Summary"
    echo "  Disk:              $SELECTED_DEVICE ($size)"
    if (( MAKE_PARTITION )); then
        echo "  Partitioning:      new GPT table, one partition: $(first_partition_path "$SELECTED_DEVICE")"
    elif [[ "$SELECTED_TYPE" == "disk" ]]; then
        echo "  Partitioning:      none, whole disk used directly"
    fi
    echo "  Name:              $DISK_NAME"
    echo "  Mount folder:      $MOUNT_POINT"
    if (( ENCRYPT )); then
        echo "  Encryption:        LUKS2, $CIPHER, $KEY_BITS-bit key, $HASH, $PBKDF"
        case "$UNLOCK" in
            both)     echo "  Unlock:            password + keyfile" ;;
            password) echo "  Unlock:            password only" ;;
            keyfile)  echo "  Unlock:            keyfile only (no password)" ;;
        esac
        if [[ "$KEY_FILE" != "-" ]]; then
            echo "  Keyfile:           $KEY_FILE ($KEY_SIZE_BYTES bytes)"
        fi
        echo "  Header backup:     ${HEADER_BACKUP:-no}"
    else
        echo "  Encryption:        none"
    fi
    if (( AUTOMOUNT )); then
        echo "  At boot:           mounted automatically"
    else
        echo "  At boot:           not mounted (use the menu to open it)"
    fi
    echo "  Filesystem:        $FS_TYPE, label '$FS_LABEL'"
    if [[ "$FS_TYPE" == "btrfs" ]]; then
        echo "  Compression:       $BTRFS_COMPRESS"
    fi
    if [[ "$FS_TYPE" == "ext4" ]]; then
        echo "  Reserved space:    $EXT4_RESERVED %"
    fi
    echo "  Owner:             ${OWNER_USER:-root}, permissions $PERM_MODE"
    if (( DISCARD )); then echo "  TRIM:              on"; else echo "  TRIM:              off"; fi
    echo "  Mount options:     $MOUNT_OPTS"
    echo
    if device_has_data "$SELECTED_DEVICE"; then
        printf '%s\n' "${C_YELLOW}${C_BOLD}Existing content that will be destroyed:${C_RESET}"
        lsblk -o NAME,SIZE,FSTYPE,LABEL "$SELECTED_DEVICE" | sed 's/^/  /'
        if grep -qiE '^(BitLocker|ntfs)$' <<< "$(lsblk -nro FSTYPE "$SELECTED_DEVICE")"; then
            echo
            warn "This disk contains Windows data (NTFS or BitLocker)."
            warn "If you use Windows on this computer, make sure this is not your Windows disk."
        fi
        echo
    fi
    printf '%s\n' "${C_RED}${C_BOLD}ALL DATA ON $SELECTED_DEVICE WILL BE PERMANENTLY ERASED.${C_RESET}"
}

# ---------------------------------------------------------------------------
# Setup execution
# ---------------------------------------------------------------------------

# State for cleanup on failure (used inside the action subshell)
OPENED_MAPPER=""
MOUNTED_NOW=""
CONFIG_WRITTEN=""
CREATED_KEYFILE=""
SETUP_DONE=0

setup_cleanup() {
    local status=$?
    unset DISK_PASSWORD 2>/dev/null || true
    if (( status == 0 || SETUP_DONE == 1 )); then
        return 0
    fi
    warn "Setup failed. Undoing the partial setup..."
    if [[ -n "$MOUNTED_NOW" ]]; then
        umount "$MOUNTED_NOW" 2>/dev/null || true
    fi
    if [[ -n "$OPENED_MAPPER" ]]; then
        cryptsetup close "$OPENED_MAPPER" 2>/dev/null || true
    fi
    if [[ -n "$CONFIG_WRITTEN" ]]; then
        remove_marker_entry /etc/crypttab "$CONFIG_WRITTEN"
        remove_marker_entry /etc/fstab "$CONFIG_WRITTEN"
        registry_remove "$CONFIG_WRITTEN"
        systemctl daemon-reload 2>/dev/null || true
    fi
    if [[ -n "$CREATED_KEYFILE" ]]; then
        rm -f "$CREATED_KEYFILE"
    fi
    warn "The disk itself may now be partly formatted. Run the setup again."
}

setup_disk() {
    SELECTED_DEVICE=""
    choose_device || return 0

    local short default_name
    short="$(basename "$SELECTED_DEVICE")"
    info "Selected: $SELECTED_DEVICE ($(lsblk -dnro SIZE "$SELECTED_DEVICE"))"

    default_name="$(lsblk_value "$SELECTED_DEVICE" LABEL | tr -cd 'A-Za-z0-9_-')"
    default_name="${default_name:-data-$short}"

    ask_partitioning
    ask_name "$default_name"
    ask_mountpoint
    ask_encryption
    ask_unlock_method
    ask_keyfile
    ask_automount
    ask_filesystem
    ask_owner
    ask_header_backup
    set_advanced_defaults
    ask_advanced
    build_mount_options
    print_summary

    echo
    local confirm
    read -rp "Type 'yes' to erase $SELECTED_DEVICE and continue (anything else cancels): " confirm
    if [[ "${confirm,,}" != "yes" ]]; then
        echo "Cancelled. Nothing was changed."
        pause
        return 0
    fi

    ask_password

    # Check again right before erasing
    if device_in_use "$SELECTED_DEVICE"; then
        die "$SELECTED_DEVICE became in use. Nothing was changed."
    fi

    local dev="$SELECTED_DEVICE"

    # 1. Partitioning
    info "Removing old signatures from $SELECTED_DEVICE..."
    if [[ "$SELECTED_TYPE" == "disk" ]]; then
        local p
        while read -r p; do
            [[ "$p" == "$SELECTED_DEVICE" ]] && continue
            wipefs -a "$p" >/dev/null 2>&1 || true
        done < <(lsblk -nrpo NAME "$SELECTED_DEVICE")
    fi
    wipefs -a "$SELECTED_DEVICE" >/dev/null

    if (( MAKE_PARTITION )); then
        info "Creating GPT partition table..."
        parted -s -a optimal "$SELECTED_DEVICE" mklabel gpt mkpart "$DISK_NAME" 1MiB 100%
        partprobe "$SELECTED_DEVICE" 2>/dev/null || true
        udevadm settle 2>/dev/null || true
        dev="$(first_partition_path "$SELECTED_DEVICE")"
        local tries=0
        while [[ ! -b "$dev" ]] && (( tries < 20 )); do
            sleep 0.5
            tries=$((tries + 1))
        done
        [[ -b "$dev" ]] || die "Partition $dev did not appear."
        wipefs -a "$dev" >/dev/null
        ok "Partition created: $dev"
    fi

    local target="$dev"
    local crypt_key="none"

    # 2. Encryption
    if (( ENCRYPT )); then
        if [[ "$KEY_FILE" != "-" ]]; then
            info "Creating keyfile $KEY_FILE..."
            if [[ "$(dirname "$KEY_FILE")" == "$DEFAULT_KEY_DIR" ]]; then
                install -d -m 700 "$BASE_DIR"
            fi
            install -d -m 700 "$(dirname "$KEY_FILE")"
            (umask 077; dd if=/dev/urandom of="$KEY_FILE" bs="$KEY_SIZE_BYTES" count=1 status=none)
            chmod 400 "$KEY_FILE"
            CREATED_KEYFILE="$KEY_FILE"
            crypt_key="$KEY_FILE"
            ok "Keyfile created."
        fi

        local luks_args=(--type luks2 --batch-mode --cipher "$CIPHER" --key-size "$KEY_BITS"
                         --hash "$HASH" --pbkdf "$PBKDF")
        info "Encrypting $dev (this can take a few seconds)..."
        if [[ "$UNLOCK" == "keyfile" ]]; then
            cryptsetup luksFormat "${luks_args[@]}" --key-file "$KEY_FILE" "$dev"
        else
            printf '%s' "$DISK_PASSWORD" |
                cryptsetup luksFormat "${luks_args[@]}" --key-file=- "$dev"
        fi
        ok "Encryption created."

        if [[ "$UNLOCK" == "both" ]]; then
            info "Adding the keyfile to the disk..."
            printf '%s' "$DISK_PASSWORD" |
                cryptsetup luksAddKey --key-file=- "$dev" "$KEY_FILE"
            ok "Keyfile added. Password and keyfile both open the disk."
        fi

        local open_args=()
        if (( DISCARD )); then open_args+=(--allow-discards); fi
        info "Opening the encrypted disk..."
        if [[ "$UNLOCK" == "password" ]]; then
            printf '%s' "$DISK_PASSWORD" |
                cryptsetup open "${open_args[@]}" --key-file=- "$dev" "$DISK_NAME"
        else
            cryptsetup open "${open_args[@]}" --key-file "$KEY_FILE" "$dev" "$DISK_NAME"
        fi
        OPENED_MAPPER="$DISK_NAME"
        target="/dev/mapper/$DISK_NAME"
        unset DISK_PASSWORD
    fi

    # 3. Filesystem
    info "Creating $FS_TYPE filesystem..."
    case "$FS_TYPE" in
        ext4)  mkfs.ext4 -q -F -L "$FS_LABEL" -m "$EXT4_RESERVED" "$target" ;;
        btrfs) mkfs.btrfs -q -f -L "$FS_LABEL" "$target" >/dev/null ;;
        xfs)   mkfs.xfs -q -f -L "$FS_LABEL" "$target" ;;
        exfat) mkfs.exfat -L "$FS_LABEL" "$target" >/dev/null ;;
        ntfs)  mkfs.ntfs -Q -q -F -L "$FS_LABEL" "$target" ;;
    esac
    udevadm settle 2>/dev/null || true
    ok "Filesystem created."

    # 4. Header backup
    if (( ENCRYPT )) && [[ -n "$HEADER_BACKUP" ]]; then
        install -d -m 700 "$(dirname "$HEADER_BACKUP")"
        (umask 077; cryptsetup luksHeaderBackup "$dev" --header-backup-file "$HEADER_BACKUP")
        ok "Header backup saved: $HEADER_BACKUP"
    fi

    # 5. crypttab and fstab
    local source fstab_source
    if (( ENCRYPT )); then
        source="UUID=$(cryptsetup luksUUID "$dev")"
        fstab_source="/dev/mapper/$DISK_NAME"
    else
        source="UUID=$(blkid -s UUID -o value "$target")"
        fstab_source="$source"
    fi

    CONFIG_WRITTEN="$DISK_NAME"
    if (( ENCRYPT )); then
        local crypt_opts="luks,nofail"
        if (( ! AUTOMOUNT )); then crypt_opts+=",noauto"; fi
        if (( DISCARD )); then crypt_opts+=",discard"; fi
        backup_file /etc/crypttab
        add_marker_entry /etc/crypttab "$DISK_NAME" "$DISK_NAME  $source  $crypt_key  $crypt_opts"
        ok "Added entry to /etc/crypttab"
    fi

    backup_file /etc/fstab
    add_marker_entry /etc/fstab "$DISK_NAME" \
        "$fstab_source  $MOUNT_POINT  $FSTAB_TYPE  $MOUNT_OPTS  0  $FSCK_PASS"
    ok "Added entry to /etc/fstab"

    local enc_flag="no" auto_flag="no" discard_flag="no"
    if (( ENCRYPT )); then enc_flag="yes"; fi
    if (( AUTOMOUNT )); then auto_flag="yes"; fi
    if (( DISCARD )); then discard_flag="yes"; fi
    registry_add "$DISK_NAME" "$enc_flag" "$source" "$MOUNT_POINT" "$KEY_FILE" \
        "$auto_flag" "$FS_TYPE" "$discard_flag" "$(date '+%Y-%m-%d %H:%M')"

    # 6. Mount
    info "Mounting to $MOUNT_POINT..."
    mkdir -p "$MOUNT_POINT"
    systemctl daemon-reload
    mount "$MOUNT_POINT"
    MOUNTED_NOW="$MOUNT_POINT"
    ok "Mounted."

    # 7. Owner and permissions
    if ! fs_is_foreign "$FS_TYPE"; then
        if [[ -n "$OWNER_USER" ]]; then
            chown "$OWNER_USER:$(id -gn "$OWNER_USER")" "$MOUNT_POINT"
        fi
        chmod "$PERM_MODE" "$MOUNT_POINT"
        ok "Owner ${OWNER_USER:-root}, permissions $PERM_MODE."
    fi

    SETUP_DONE=1

    echo
    printf '%s\n' "${C_GREEN}${C_BOLD}Done!${C_RESET} $SELECTED_DEVICE is ready and mounted at $MOUNT_POINT."
    if (( AUTOMOUNT )); then
        echo "It will be mounted automatically at every boot."
    else
        echo "It will not be mounted at boot. Use menu options 3 and 4 to open and close it."
    fi
    if [[ -n "$HEADER_BACKUP" ]]; then
        echo
        echo "Remember to copy $HEADER_BACKUP to another disk or USB stick."
    fi
    echo
    pause
}

# ---------------------------------------------------------------------------
# Managing configured disks
# ---------------------------------------------------------------------------

disk_state() {
    local name="$1" enc="$2" mp="$3"
    if findmnt -rno TARGET "$mp" >/dev/null 2>&1; then
        echo "mounted"
    elif [[ "$enc" == "yes" && -e "/dev/mapper/$name" ]]; then
        echo "open"
    else
        echo "closed"
    fi
}

# Prints the registry as a numbered table. Returns 1 if empty.
print_registry() {
    local i=0 name enc source mp key auto fstype state unlock color
    if (( $(registry_count) == 0 )); then
        echo
        echo "No disks have been configured with this script yet."
        return 1
    fi
    echo
    printf '%-4s %-16s %-9s %-24s %-6s %-9s %-8s %s\n' \
        "No." "NAME" "STATE" "MOUNT FOLDER" "FS" "ENCRYPT" "UNLOCK" "AT BOOT"
    printf '%s\n' "------------------------------------------------------------------------------------------"
    while IFS=$'\t' read -r name enc source mp key auto fstype _ _; do
        [[ -n "$name" ]] || continue
        i=$((i + 1))
        state="$(disk_state "$name" "$enc" "$mp")"
        case "$state" in
            mounted) color="$C_GREEN" ;;
            open)    color="$C_YELLOW" ;;
            *)       color="$C_RED" ;;
        esac
        if [[ "$enc" != "yes" ]]; then
            unlock="-"
        elif [[ "$key" == "-" ]]; then
            unlock="password"
        else
            unlock="keyfile"
        fi
        if [[ "$auto" == "yes" ]]; then auto="auto"; else auto="manual"; fi
        printf '%-4s %-16s %s%-9s%s %-24s %-6s %-9s %-8s %s\n' \
            "$i)" "$name" "$color" "$state" "$C_RESET" "$mp" "$fstype" "$enc" "$unlock" "$auto"
    done < "$REGISTRY"
    echo
    return 0
}

# Lets the user pick a configured disk. Sets R_* variables.
choose_registered() {
    local choice count line
    print_registry || return 1
    count="$(registry_count)"
    while true; do
        read -rp "Select a disk by number (q = back): " choice
        if [[ "$choice" == "q" ]]; then
            return 1
        fi
        if [[ "$choice" =~ ^[0-9]+$ ]] && (( choice >= 1 && choice <= count )); then
            line="$(grep . "$REGISTRY" | sed -n "${choice}p")"
            IFS=$'\t' read -r R_NAME R_ENC R_SOURCE R_MP R_KEY _ _ R_DISCARD _ <<< "$line"
            return 0
        fi
        echo "Invalid choice."
    done
}

show_configured() {
    title "Configured disks"
    print_registry || true
    echo "Registry file: $REGISTRY"
    echo
    pause
}

open_disk() {
    title "Open and mount"
    choose_registered || return 0

    if [[ "$R_ENC" == "yes" && ! -e "/dev/mapper/$R_NAME" ]]; then
        local dev="/dev/disk/by-uuid/${R_SOURCE#UUID=}"
        [[ -e "$dev" ]] || die "The disk was not found. Is it connected?"
        local open_args=()
        if [[ "$R_DISCARD" == "yes" ]]; then open_args+=(--allow-discards); fi
        if [[ "$R_KEY" != "-" && -r "$R_KEY" ]]; then
            info "Opening with keyfile $R_KEY..."
            cryptsetup open "${open_args[@]}" --key-file "$R_KEY" "$dev" "$R_NAME"
        else
            if [[ "$R_KEY" != "-" ]]; then
                warn "Keyfile $R_KEY not found. Trying with the password."
            fi
            cryptsetup open "${open_args[@]}" "$dev" "$R_NAME"
        fi
        ok "Opened."
    fi

    if findmnt -rno TARGET "$R_MP" >/dev/null 2>&1; then
        ok "Already mounted at $R_MP."
    else
        mkdir -p "$R_MP"
        mount "$R_MP"
        ok "Mounted at $R_MP."
    fi
    pause
}

close_disk() {
    title "Unmount and close"
    choose_registered || return 0

    if findmnt -rno TARGET "$R_MP" >/dev/null 2>&1; then
        info "Unmounting $R_MP..."
        if ! umount "$R_MP"; then
            error "Could not unmount. Close programs that use files on the disk (for example Steam) and try again."
            pause
            return 0
        fi
        ok "Unmounted."
    else
        echo "Not mounted."
    fi

    if [[ "$R_ENC" == "yes" && -e "/dev/mapper/$R_NAME" ]]; then
        cryptsetup close "$R_NAME"
        ok "Encryption closed. The disk is locked."
    fi
    pause
}

remove_disk() {
    title "Remove from configuration"
    echo "This removes the disk from /etc/crypttab, /etc/fstab and this script's list."
    echo "The data on the disk is NOT erased."
    choose_registered || return 0

    echo
    echo "Selected: $R_NAME ($R_MP)"
    ask_yes_no "Remove '$R_NAME' from the configuration?" n || return 0

    if findmnt -rno TARGET "$R_MP" >/dev/null 2>&1; then
        umount "$R_MP" || die "Could not unmount $R_MP. Close programs using it and try again."
        ok "Unmounted."
    fi
    if [[ "$R_ENC" == "yes" && -e "/dev/mapper/$R_NAME" ]]; then
        cryptsetup close "$R_NAME"
        ok "Encryption closed."
    fi

    if [[ "$R_ENC" == "yes" ]]; then
        backup_file /etc/crypttab
        remove_marker_entry /etc/crypttab "$R_NAME"
    fi
    backup_file /etc/fstab
    remove_marker_entry /etc/fstab "$R_NAME"
    registry_remove "$R_NAME"
    systemctl daemon-reload
    ok "Removed from the configuration."

    if [[ "$R_KEY" != "-" && -e "$R_KEY" ]]; then
        echo
        warn "If the disk has no password (keyfile only), deleting the keyfile makes"
        warn "the data permanently unreadable."
        if ask_yes_no "Delete the keyfile $R_KEY?" n; then
            if command -v shred >/dev/null 2>&1; then
                shred -u "$R_KEY"
            else
                rm -f "$R_KEY"
            fi
            ok "Keyfile deleted."
        else
            echo "Keyfile kept: $R_KEY"
        fi
    fi

    if [[ -d "$R_MP" && -z "$(ls -A "$R_MP" 2>/dev/null)" ]]; then
        if ask_yes_no "Delete the empty folder $R_MP?" y; then
            rmdir "$R_MP"
            ok "Folder deleted."
        fi
    fi
    pause
}

# ---------------------------------------------------------------------------
# Main menu
# ---------------------------------------------------------------------------

# Runs an action in a subshell so that an error returns to the menu
# instead of closing the whole script.
run_action() {
    local status
    set +e
    (
        set -e
        trap setup_cleanup EXIT
        "$@"
    )
    status=$?
    set -e
    if (( status != 0 )); then
        error "The action did not finish."
        pause
    fi
}

main_menu() {
    local choice
    while true; do
        clear 2>/dev/null || true
        printf '%s\n' "${C_BOLD}=== Disk setup (LUKS) ===${C_RESET}"
        echo
        echo "  1) Set up a new disk"
        echo "  2) Show configured disks"
        echo "  3) Open and mount a configured disk"
        echo "  4) Unmount and close a configured disk"
        echo "  5) Remove a disk from the configuration (data is kept)"
        echo "  6) Exit"
        echo
        read -rp "Choose: " choice
        case "$choice" in
            1) run_action setup_disk ;;
            2) run_action show_configured ;;
            3) run_action open_disk ;;
            4) run_action close_disk ;;
            5) run_action remove_disk ;;
            6|q) exit 0 ;;
            *) ;;
        esac
    done
}

require_root "$@"
require_commands
main_menu
