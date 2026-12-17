#!/usr/bin/env bash
# Automatic Void Linux installer (glibc)
# UEFI, GPT, ext4 or btrfs, GRUB, kernel choice, swap file,
# GPU drivers, optional dual boot, selectable desktop(s) + login manager,
# reviewable package list.
set -Eeuo pipefail

# ───────────────────────── Colors & helpers ─────────────────────────
if [[ -t 1 ]]; then
    RED=$'\e[1;31m'; GREEN=$'\e[1;32m'; YELLOW=$'\e[1;33m'
    BLUE=$'\e[1;34m'; MAGENTA=$'\e[1;35m'; CYAN=$'\e[1;36m'
    BOLD=$'\e[1m'; DIM=$'\e[2m'; RESET=$'\e[0m'
else
    RED=""; GREEN=""; YELLOW=""; BLUE=""; MAGENTA=""; CYAN=""; BOLD=""; DIM=""; RESET=""
fi

STEP=0
TOTAL_STEPS=10

banner() {
    printf '%s' "$GREEN"
    cat <<'ART'
 __     __    _     _   ___           _        _ _
 \ \   / /__ (_) __| | |_ _|_ __  ___| |_ __ _| | | ___ _ __
  \ \ / / _ \| |/ _` |  | || '_ \/ __| __/ _` | | |/ _ \ '__|
   \ V / (_) | | (_| |  | || | | \__ \ || (_| | | |  __/ |
    \_/ \___/|_|\__,_| |___|_| |_|___/\__\__,_|_|_|\___|_|
ART
    printf '%s' "$RESET"
    printf '%*s%sBuilt by %sPerz%s\n\n' 36 "" "$DIM" "$BOLD$BLUE" "$RESET"
}

step()    { STEP=$((STEP + 1)); printf '\n%s[%d/%d]%s %s%s%s\n' "$MAGENTA" "$STEP" "$TOTAL_STEPS" "$RESET" "$BOLD" "$*" "$RESET"; }
info()    { printf '%s::%s %s\n' "$BLUE" "$RESET" "$*"; }
ok()      { printf '%s✔%s  %s\n' "$GREEN" "$RESET" "$*"; }
warn()    { printf '%s!%s  %s\n' "$YELLOW" "$RESET" "$*"; }
err()     { printf '%s✘%s  %s\n' "$RED" "$RESET" "$*" >&2; }
die()     { err "$*"; exit 1; }
ask()     { printf '%s?%s  %s' "$CYAN" "$RESET" "$1"; }

trap 'err "Failed at line $LINENO: $BASH_COMMAND"' ERR
trap 'unset USER_PASS USER_PASS_CONFIRM ROOT_PASS ROOT_PASS_CONFIRM 2>/dev/null || true' EXIT

in_list() {
    local needle="$1" item
    shift
    for item in "$@"; do
        if [[ "$item" == "$needle" ]]; then return 0; fi
    done
    return 1
}

choose() {
    local title="$1" default="$2" out="$3"
    shift 3
    local opts=("$@") i mark pick
    echo ""
    printf '%s%s%s\n' "$BOLD" "$title" "$RESET"
    for i in "${!opts[@]}"; do
        mark=""
        if (( i + 1 == default )); then mark=" ${GREEN}(default)${RESET}"; fi
        printf '  %s%d)%s %s%s\n' "$YELLOW" "$((i + 1))" "$RESET" "${opts[$i]}" "$mark"
    done
    while true; do
        ask "Enter choice [1-${#opts[@]}] [${default}]: "
        read -r pick
        pick="${pick:-$default}"
        if [[ "$pick" =~ ^[0-9]+$ ]] && (( 10#$pick >= 1 && 10#$pick <= ${#opts[@]} )); then
            printf -v "$out" '%d' "$((10#$pick))"
            return
        fi
        err "Invalid choice."
    done
}

free_gib() {
    local ss first last
    ss=$(blockdev --getss "$1")
    first=$(sgdisk -F "$1" | tail -n1)
    last=$(sgdisk -E "$1" | tail -n1)
    echo $(( (last - first + 1) * ss / 1073741824 ))
}

# ───────────────────────── Package list & helpers ─────────────────────────
REPO_URL="https://repo-default.voidlinux.org/current"
PACKAGES=()
PROTECTED=(base-system grub-x86_64-efi efibootmgr NetworkManager dbus)
ENABLE_SERVICES=(dbus NetworkManager)

add_pkgs() {
    local p
    for p in "$@"; do
        if ! in_list "$p" "${PACKAGES[@]}"; then PACKAGES+=("$p"); fi
    done
}

add_svc() {
    local s
    for s in "$@"; do
        if ! in_list "$s" "${ENABLE_SERVICES[@]}"; then ENABLE_SERVICES+=("$s"); fi
    done
}

pkg_exists() {
    xbps-query -R "$1" &>/dev/null
}

show_packages() {
    local i n=${#PACKAGES[@]}
    printf '\n%sPackages to install (%d):%s\n' "$BOLD" "$n" "$RESET"
    for i in "${!PACKAGES[@]}"; do
        printf '  %s%3d)%s %-26s' "$YELLOW" "$((i + 1))" "$RESET" "${PACKAGES[$i]}"
        if (( (i + 1) % 3 == 0 )); then echo ""; fi
    done
    if (( n % 3 != 0 )); then echo ""; fi
}

review_packages() {
    local choice input tok p
    local -a drop new
    while true; do
        show_packages
        echo ""
        ask "[c] continue   [a] add packages   [r] remove packages   (Enter = continue): "
        read -r choice
        case "${choice,,}" in
            ""|c)
                break
                ;;
            a)
                ask "Packages to add (space-separated): "
                read -r input
                for tok in $input; do
                    if in_list "$tok" "${PACKAGES[@]}"; then
                        warn "$tok is already in the list."
                    elif pkg_exists "$tok"; then
                        PACKAGES+=("$tok")
                        ok "Added $tok"
                    else
                        warn "'$tok' not found in the enabled repositories."
                    fi
                done
                ;;
            r)
                ask "Numbers or names to remove (space-separated): "
                read -r input
                drop=()
                for tok in $input; do
                    if [[ "$tok" =~ ^[0-9]+$ ]] && (( 10#$tok >= 1 && 10#$tok <= ${#PACKAGES[@]} )); then
                        drop+=("${PACKAGES[$((10#$tok - 1))]}")
                    else
                        if ! in_list "$tok" "${PACKAGES[@]}"; then warn "'$tok' isn't in the list."; fi
                        drop+=("$tok")
                    fi
                done
                new=()
                for p in "${PACKAGES[@]}"; do
                    if in_list "$p" "${drop[@]}"; then
                        if in_list "$p" "${PROTECTED[@]}"; then
                            warn "Keeping $p (required for a bootable system)."
                            new+=("$p")
                        else
                            info "Removed $p"
                        fi
                    else
                        new+=("$p")
                    fi
                done
                PACKAGES=("${new[@]}")
                ;;
            *)
                err "Please enter c, a or r."
                ;;
        esac
    done
}

# ───────────────────────── Pre-flight checks ─────────────────────────
banner

[[ $EUID -eq 0 ]]                  || die "Run this script as root."
[[ -d /sys/firmware/efi/efivars ]] || die "Not booted in UEFI mode. This script only supports UEFI."

info "Checking internet connection..."
ping -c 1 -W 3 repo-default.voidlinux.org &>/dev/null || die "No internet connection. Connect first."
ok "Online"

info "Syncing XBPS repository index..."
xbps-install -S || die "Failed to sync XBPS index."
ok "XBPS synced"

# ───────────────────────── Drive selection ─────────────────────────
step "Select target drive & install mode"

mapfile -t DISKS < <(lsblk -dpnro NAME,TYPE | awk '$2=="disk"{print $1}')
[[ ${#DISKS[@]} -gt 0 ]] || die "No disks found."

echo ""
for i in "${!DISKS[@]}"; do
    d="${DISKS[$i]}"
    size=$(lsblk -dnro SIZE "$d")
    model=$(lsblk -dno MODEL "$d" | sed 's/[[:space:]]*$//')
    printf '  %s%d)%s %s%-16s%s %s%-8s%s %s\n' \
        "$YELLOW" "$((i + 1))" "$RESET" "$BOLD" "$d" "$RESET" "$GREEN" "$size" "$RESET" "${model:-unknown}"
done
echo ""

while true; do
    ask "Enter choice [1-${#DISKS[@]}]: "
    read -r CHOICE
    if [[ "$CHOICE" =~ ^[0-9]+$ ]] && (( CHOICE >= 1 && CHOICE <= ${#DISKS[@]} )); then
        DISK="${DISKS[$((CHOICE - 1))]}"
        break
    fi
    err "Invalid choice."
done
ok "Selected ${BOLD}$DISK${RESET}"

choose "Installation mode" 1 MODE_CHOICE \
    "Erase entire disk ${DIM}(wipes everything on it)${RESET}" \
    "Dual boot ${DIM}(keep existing partitions, install into free space)${RESET}"

DUAL_BOOT=0
if (( MODE_CHOICE == 2 )); then DUAL_BOOT=1; fi

if (( DUAL_BOOT )); then
    [[ "$(lsblk -dnro PTTYPE "$DISK")" == "gpt" ]] \
        || die "Dual boot needs a GPT-partitioned disk, and $DISK isn't one."

    echo ""
    lsblk -o NAME,SIZE,FSTYPE,LABEL,PARTTYPENAME "$DISK"
    echo ""

    mapfile -t ESPS < <(lsblk -nrpo NAME,PARTTYPE "$DISK" | awk 'tolower($2)=="c12a7328-f81f-11d2-ba4b-00a0c93ec93b"{print $1}')
    (( ${#ESPS[@]} > 0 )) || die "No EFI System Partition found on $DISK."
    if (( ${#ESPS[@]} == 1 )); then
        EFI_PART="${ESPS[0]}"
    else
        choose "Which EFI System Partition should GRUB use?" 1 ESP_CHOICE "${ESPS[@]}"
        EFI_PART="${ESPS[$((ESP_CHOICE - 1))]}"
    fi
    ok "Will reuse ${BOLD}$EFI_PART${RESET} as the EFI partition"

    FREE_GIB=$(free_gib "$DISK")
    (( FREE_GIB >= 20 )) || die "Only ${FREE_GIB} GiB of unallocated space on $DISK (need at least 20)."
    info "Largest unallocated block: ${BOLD}${FREE_GIB} GiB${RESET}"

    while true; do
        ask "Size for Void in GiB [20-${FREE_GIB}, Enter = all free space]: "
        read -r ROOT_GIB
        if [[ -z "$ROOT_GIB" ]]; then
            ROOT_GIB="$FREE_GIB"; ROOT_END="0"; break
        fi
        if [[ "$ROOT_GIB" =~ ^[0-9]+$ ]] && (( 10#$ROOT_GIB >= 20 && 10#$ROOT_GIB <= FREE_GIB )); then
            ROOT_GIB=$((10#$ROOT_GIB)); ROOT_END="+${ROOT_GIB}G"; break
        fi
        err "Enter a whole number between 20 and ${FREE_GIB}."
    done
    warn "Turn off Windows Fast Startup (and suspend BitLocker) first, or Windows may not be detected."
else
    if [[ "$DISK" =~ [0-9]$ ]]; then PART_PREFIX="${DISK}p"; else PART_PREFIX="$DISK"; fi
    EFI_PART="${PART_PREFIX}1"
    ROOT_PART="${PART_PREFIX}2"
fi

# ───────────────────────── System configuration ─────────────────────────
step "System configuration"

ask "Hostname [void]: "; read -r HOSTNAME; HOSTNAME="${HOSTNAME:-void}"

while true; do
    ask "Timezone [America/Toronto] (type 'list' to browse): "
    read -r TIMEZONE
    TIMEZONE="${TIMEZONE:-America/Toronto}"
    if [[ "$TIMEZONE" == "list" ]]; then
        timedatectl list-timezones | less || true
        continue
    fi
    if [[ -f "/usr/share/zoneinfo/$TIMEZONE" ]]; then break; fi
    err "Invalid timezone: $TIMEZONE"
done

while true; do
    ask "Locale [en_CA.UTF-8]: "
    read -r LOCALE
    LOCALE="${LOCALE:-en_CA.UTF-8}"
    if grep -q "^#\?$LOCALE " /etc/default/libc-locales 2>/dev/null || [[ "$LOCALE" =~ ^[a-z]{2}_[A-Z]{2}\.UTF-8$ ]]; then break; fi
    err "Invalid locale: $LOCALE"
done

KEYMAPS_ALL=$(localectl list-keymaps 2>/dev/null || true)
while true; do
    ask "Keyboard layout [us] (type 'list' to browse): "
    read -r KEYMAP
    KEYMAP="${KEYMAP:-us}"
    if [[ "$KEYMAP" == "list" ]]; then
        printf '%s\n' "$KEYMAPS_ALL" | less || true
        continue
    fi
    if [[ -z "$KEYMAPS_ALL" ]] || grep -qxF -- "$KEYMAP" <<<"$KEYMAPS_ALL"; then break; fi
    err "Unknown keyboard layout: $KEYMAP"
done
if loadkeys "$KEYMAP" 2>/dev/null; then
    ok "Keyboard layout ${BOLD}$KEYMAP${RESET} applied to this session"
else
    warn "Couldn't apply $KEYMAP to this session (it will still be set on the installed system)."
fi

ask "Username: "; read -r USERNAME
while [[ ! "$USERNAME" =~ ^[a-z_][a-z0-9_-]{0,31}$ ]]; do
    err "Invalid username (lowercase letters, digits, - and _ only)."
    ask "Username: "; read -r USERNAME
done

read_password() {
    local pass confirm
    while true; do
        printf '%s?%s  Enter password for %s: ' "$CYAN" "$RESET" "$1"; read -rs pass; echo ""
        printf '%s?%s  Confirm password for %s: ' "$CYAN" "$RESET" "$1"; read -rs confirm; echo ""
        if [[ -n "$pass" && "$pass" == "$confirm" ]]; then
            printf -v "$2" '%s' "$pass"
            return
        fi
        err "Passwords do not match or are empty. Try again."
    done
}

read_password "$USERNAME" USER_PASS
read_password "root" ROOT_PASS

# ───────────────────────── Kernel choice ─────────────────────────
step "Kernel choice"

choose "Kernel package" 1 KERNEL_CHOICE \
    "linux ${DIM}(standard Void kernel)${RESET}" \
    "linux-lts ${DIM}(long-term support kernel)${RESET}"

KERNEL_PKG="linux"
(( KERNEL_CHOICE == 2 )) && KERNEL_PKG="linux-lts"

# ───────────────────────── Filesystem & swap ─────────────────────────
step "Filesystem & swap"

choose "Root filesystem" 1 FS_CHOICE \
    "ext4" \
    "btrfs"

FS_TYPE="ext4"
(( FS_CHOICE == 2 )) && FS_TYPE="btrfs"

ask "Swap file size in GiB [0 = none, default = 4]: "
read -r SWAP_GIB
SWAP_GIB="${SWAP_GIB:-4}"
[[ "$SWAP_GIB" =~ ^[0-9]+$ ]] || die "Invalid swap size."

# ───────────────────────── GPU drivers ─────────────────────────
step "GPU drivers"

choose "GPU driver" 1 GPU_CHOICE \
    "None / auto" \
    "NVIDIA" \
    "AMD" \
    "Intel"

# ───────────────────────── Desktop & login manager ─────────────────────────
step "Select desktop environment(s) and login manager"

DE_KEYS=(none plasma gnome xfce cinnamon mate lxqt i3 sway hyprland)
declare -A DE_LABEL=(
    [none]="None (terminal only)"
    [plasma]="KDE Plasma"
    [gnome]="GNOME"
    [xfce]="XFCE"
    [cinnamon]="Cinnamon"
    [mate]="MATE"
    [lxqt]="LXQt"
    [i3]="i3"
    [sway]="Sway"
    [hyprland]="Hyprland"
)

DE_LABELS=()
for k in "${DE_KEYS[@]}"; do DE_LABELS+=("${DE_LABEL[$k]}"); done
choose "Desktop / window manager" 1 DE_CHOICE "${DE_LABELS[@]}"
DE_PICK="${DE_KEYS[$((DE_CHOICE - 1))]}"

choose "Login manager" 1 DM_CHOICE \
    "None" \
    "sddm" \
    "gdm" \
    "lightdm"

# ───────────────────────── Package assembly & review ─────────────────────────
step "Review package list"

add_pkgs base-system "$KERNEL_PKG" grub-x86_64-efi efibootmgr NetworkManager dbus sudo nano git curl

(( FS_CHOICE == 2 )) && add_pkgs btrfs-progs
(( DUAL_BOOT )) && add_pkgs os-prober

if (( GPU_CHOICE == 2 )); then
    add_pkgs void-repo-nonfree void-repo-multilib void-repo-multilib-nonfree nvidia nvidia-libs-32bit
elif (( GPU_CHOICE == 3 )); then
    add_pkgs mesa-dri vulkan-loader mesa-vulkan-radeon
elif (( GPU_CHOICE == 4 )); then
    add_pkgs mesa-dri vulkan-loader mesa-vulkan-intel
fi

case "$DE_PICK" in
    plasma)   add_pkgs kde5 kde5-baseapps ;;
    gnome)    add_pkgs gnome gnome-terminal ;;
    xfce)     add_pkgs xfce4 xfce4-terminal ;;
    cinnamon) add_pkgs cinnamon gnome-terminal ;;
    mate)     add_pkgs mate mate-terminal ;;
    lxqt)     add_pkgs lxqt qterminal ;;
    i3)       add_pkgs xorg i3 i3status dmenu alacritty ;;
    sway)     add_pkgs sway swaylock swayidle foot wmenu ;;
    hyprland) add_pkgs hyprland kitty wofi ;;
esac

case "$DM_CHOICE" in
    2) add_pkgs sddm; add_svc sddm ;;
    3) add_pkgs gdm; add_svc gdm ;;
    4) add_pkgs lightdm lightdm-gtk3-greeter; add_svc lightdm ;;
esac

review_packages

# ───────────────────────── Confirmation ─────────────────────────
step "Confirm installation"

echo ""
ask "Proceed with installing Void Linux to $DISK? [y/N]: "
read -r CONFIRM
[[ "${CONFIRM,,}" == "y" ]] || die "Aborted."

# ───────────────────────── Partition, install & chroot ─────────────────────────
step "Partitioning, formatting, installing, and configuring"

if (( DUAL_BOOT )); then
    sgdisk -n "0:0:${ROOT_END}" -t "0:8300" -c "0:VoidLinux" "$DISK"
    partprobe "$DISK"
    sleep 1
    ROOT_PART=$(lsblk -nrpo NAME,PARTLABEL "$DISK" | awk '$2=="VoidLinux"{print $1}' | tail -n1)
else
    wipefs -af "$DISK"
    sgdisk -Z "$DISK"
    sgdisk -n 1:0:+512M -t 1:ef00 -c 1:EFI "$DISK"
    sgdisk -n 2:0:0     -t 2:8300 -c 2:VoidLinux "$DISK"
    partprobe "$DISK"
    sleep 1
    mkfs.fat -F32 "$EFI_PART"
fi

if [[ "$FS_TYPE" == "btrfs" ]]; then
    mkfs.btrfs -f "$ROOT_PART"
    mount "$ROOT_PART" /mnt
    btrfs subvolume create /mnt/@
    btrfs subvolume create /mnt/@home
    umount /mnt
    mount -o noatime,compress=zstd,subvol=@ "$ROOT_PART" /mnt
    mkdir -p /mnt/home /mnt/boot/efi
    mount -o noatime,compress=zstd,subvol=@home "$ROOT_PART" /mnt/home
else
    mkfs.ext4 -F "$ROOT_PART"
    mount "$ROOT_PART" /mnt
    mkdir -p /mnt/boot/efi
fi

mount "$EFI_PART" /mnt/boot/efi

mkdir -p /mnt/var/db/xbps/keys
cp /var/db/xbps/keys/* /mnt/var/db/xbps/keys/
XBPS_ARCH=x86_64 xbps-install -Sy -R "$REPO_URL" -r /mnt "${PACKAGES[@]}"

ROOT_UUID=$(blkid -s UUID -o value "$ROOT_PART")
EFI_UUID=$(blkid -s UUID -o value "$EFI_PART")

if [[ "$FS_TYPE" == "btrfs" ]]; then
    cat > /mnt/etc/fstab <<EOF
UUID=${ROOT_UUID} /         btrfs rw,noatime,compress=zstd,subvol=@     0 1
UUID=${ROOT_UUID} /home     btrfs rw,noatime,compress=zstd,subvol=@home 0 2
UUID=${EFI_UUID}  /boot/efi vfat  defaults                              0 2
EOF
else
    cat > /mnt/etc/fstab <<EOF
UUID=${ROOT_UUID} /         ext4  rw,relatime 0 1
UUID=${EFI_UUID}  /boot/efi vfat  defaults    0 2
EOF
fi

if (( SWAP_GIB > 0 )); then
    if [[ "$FS_TYPE" == "btrfs" ]]; then
        truncate -s 0 /mnt/swapfile
        chattr +C /mnt/swapfile
    fi
    fallocate -l "${SWAP_GIB}G" /mnt/swapfile
    chmod 600 /mnt/swapfile
    mkswap /mnt/swapfile
    echo "/swapfile none swap defaults 0 0" >> /mnt/etc/fstab
fi

for dir in /dev /proc /sys /run; do
    mount --rbind "$dir" "/mnt${dir}"
    mount --make-rslave "/mnt${dir}"
done

echo "$HOSTNAME" > /mnt/etc/hostname
sed -i "s/^#\(${LOCALE}\)/\1/" /mnt/etc/default/libc-locales || true
printf 'LANG=%s\nLC_COLLATE=C\n' "$LOCALE" > /mnt/etc/locale.conf

cat > /mnt/etc/rc.conf <<EOF
HOSTNAME="${HOSTNAME}"
TIMEZONE="${TIMEZONE}"
KEYMAP="${KEYMAP}"
EOF

ln -sf "/usr/share/zoneinfo/${TIMEZONE}" /mnt/etc/localtime

chroot /mnt useradd -m -G wheel,audio,video,input,storage,network -s /bin/bash "$USERNAME"
echo "root:${ROOT_PASS}" | chroot /mnt chpasswd
echo "${USERNAME}:${USER_PASS}" | chroot /mnt chpasswd
sed -i 's/^# %wheel ALL=(ALL:ALL) ALL/%wheel ALL=(ALL:ALL) ALL/' /mnt/etc/sudoers

for svc in "${ENABLE_SERVICES[@]}"; do
    if [[ -d "/mnt/etc/sv/${svc}" ]]; then
        ln -sfn "/etc/sv/${svc}" "/mnt/etc/runit/runsvdir/default/${svc}"
    fi
done

chroot /mnt xbps-reconfigure -f glibc-locales
if (( DUAL_BOOT )); then
    grep -q '^GRUB_DISABLE_OS_PROBER=false' /mnt/etc/default/grub || echo 'GRUB_DISABLE_OS_PROBER=false' >> /mnt/etc/default/grub
fi
chroot /mnt grub-install --target=x86_64-efi --efi-directory=/boot/efi --bootloader-id="Void"
chroot /mnt grub-mkconfig -o /boot/grub/grub.cfg
chroot /mnt xbps-reconfigure -fa

umount -R /mnt
ok "Void Linux installation complete!"
