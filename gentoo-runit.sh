#!/bin/bash
set -Eeuo pipefail
export LC_ALL=C
die(){ echo "Stopped! $*" >&2; exit 1; }
# The phase-aware error handler is installed below.
base=https://distfiles.gentoo.org/releases/amd64/autobuilds
fetch(){ curl --proto '=https' --retry 3 -fsSL "$1" -o "$2"; }
verify(){
    local status
    status=$(gpg --batch --status-fd 1 --verify "$@")
    grep -Eq '^\[GNUPG:\] VALIDSIG .* 13EBBDBEDE7A12775DFDB1BABB572E0E2D182910$' <<<"$status" || die "Unexpected signing key"
}
metadata(){
    export GNUPGHOME="$PWD/keys"
    mkdir -m700 keys
    fetch https://qa-reports.gentoo.org/output/service-keys.gpg services.gpg
    gpg --batch --import services.gpg
    fetch "$base/latest-stage3-amd64-desktop-openrc.txt" latest
    verify latest
    archive=$(awk '/^[0-9]+T/{print $1}' latest)
    [[ $archive =~ ^[0-9]{8}T[0-9]{6}Z/stage3-amd64-desktop-openrc-[0-9]{8}T[0-9]{6}Z.tar.xz$ ]] || die "Unknown stage format"
    fetch "$base/$archive.asc" stage.asc
    echo "$archive"
}
inventory(){
    lsblk -o NAME,SIZE,MODEL,SERIAL,TRAN,TYPE,FSTYPE,LABEL,MOUNTPOINTS
    if [[ -d /sys/firmware/efi ]]; then echo "UEFI boot"; else echo "UEFI boot required"; fi
    if command -v lspci >/dev/null; then lspci -nn | grep -Ei 'VGA|Network|Ethernet|3D controller' || true; fi
}
graphics(){
    local ids=$1 cards=""
    if grep -qiE ' (0300|0302|0380): 10de:' <<<"$ids"; then
        cards+=' nvidia'
    fi
    if grep -qiE ' (0300|0302|0380): 1002:' <<<"$ids"; then cards+=' amdgpu radeonsi'; fi
    if grep -qiE ' (0300|0302|0380): 8086:' <<<"$ids"; then cards+=' intel'; fi
    if grep -qiE ' (0300|0302|0380): 15ad:' <<<"$ids"; then cards+=' vmware'; fi
    if grep -qiE ' (0300|0302|0380): 80ee:' <<<"$ids"; then cards+=' virtualbox'; fi
    if grep -qiE ' (0300|0302|0380): 1b36:0100' <<<"$ids"; then cards+=' qxl'; fi
    if grep -qiE ' (0300|0302|0380): 1af4:' <<<"$ids"; then cards+=' virgl'; fi
    cards=${cards# }
    echo "${cards:-generic}"
}
threads(){
    local n=$1 limit=$(( $2 / 2097152 ))
    (( n <= limit )) || n=$limit
    (( n <= 12 )) || n=12
    (( n >= 1 )) || n=1
    echo "$n"
}
prefix_for(){
    case $1 in
        /dev/nvme*|/dev/mmcblk*) echo "${1}p" ;;
        *) echo "$1" ;;
    esac
}
allowed(){
    [[ $1 =~ ^/dev/(sd[a-z]+|vd[a-z]+|xvd[a-z]+|nvme[0-9]+n[0-9]+|mmcblk[0-9]+)$ ]]
}
detect(){
    local pci
    pci=$(lspci -n) || die "Install pciutils for hardware detection"
    cards=$(graphics "$pci")
    jobs=$(threads "$(nproc)" "$(awk '/^MemTotal:/{print $2}' /proc/meminfo)")
    cards=${cards# }
    if [[ $cards = generic ]]; then echo "Unrecognized display device. Using profile graphics defaults."; fi
    echo "Graphics: $cards | build jobs: $jobs | kernel: gentoo-kernel-bin"
    echo "UEFI / Limine / runit / Plasma / Btrfs / 16 GiB swap"
}
guard(){
    local types mounts active transport
    allowed "$disk" && [[ -b $disk ]] || die "Enter a whole supported disk path"
    [[ $(lsblk -dnro TYPE "$disk") = disk && $(lsblk -dnro RO "$disk") = 0 && $(lsblk -dnro RM "$disk") = 0 ]] || die "Select a writable fixed disk"
    transport=$(lsblk -dnro TRAN "$disk")
    [[ $transport != usb && $disk != /dev/mmcblk* ]] || die "USB and memory card targets disabled"
    types=$(lsblk -nr -o TYPE "$disk")
    [[ -n $types ]] && ! grep -qvE '^(disk|part)$' <<<"$types" || die "Target has active device mappings"
    mounts=$(lsblk -nr -o MOUNTPOINTS "$disk")
    [[ -z $mounts ]] || die "Target mounted or in use"
    local sources
    sources=$(findmnt -rn -o SOURCE)
    if grep -Eq "^$disk(p?[0-9]+)?(\[|$)" <<<"$sources"; then die "Mounted target"; fi
    active=$(swapon --noheadings --show=NAME)
    [[ $active != *"$disk"* ]] || die "Active swap"
    local signatures
    signatures=$(lsblk -nr -o FSTYPE "$disk")
    if grep -Eq '^(iso9660|squashfs)$' <<<"$signatures"; then die "Live media protected"; fi
    size=$(blockdev --getsize64 "$disk")
    ((size >= 96*1024*1024*1024)) || die "Need at least 96 GiB"
    identity=$(lsblk -bdnro MAJ:MIN,SIZE,MODEL,SERIAL,WWN "$disk")
    [[ -n $identity ]] || die "Cannot identify disk"
}
# All disk writes are behind explicit actions. Resume never calls partition().
phase=preflight
trap 'echo "Failed in $phase at line $LINENO ($BASH_COMMAND). Stop. Do not format again." >&2' ERR
media_check(){
    local dev fs extra count=0 messages
    ls /usr/bin >/dev/null
    local tree
    tree=$(lsblk -nrpo NAME,FSTYPE)
    while read -r dev fs extra; do
        [[ $dev == /dev/loop* && $fs == squashfs ]] || continue
        echo "Reading the full live image on $dev. This may take several minutes."
        dd if="$dev" of=/dev/null bs=4M status=progress
        count=$((count+1))
    done <<< "$tree"
    ((count>0)) || die "Expected a Gentoo LiveGUI SquashFS loop device"
    messages=$(dmesg --color=never)
    if grep -Ei 'squashfs error|I/O error, dev|buffer I/O error|BTRFS (error|critical)|uncorrectable error|medium error|blk_update_request:.*error' <<<"$messages"; then
        die "Disk or live image errors. Use a verified USB and check disk health first."
    fi
}
layout(){
    local p type label expected
    ids=()
    for p in "$esp" "$swap" "$root"; do
        [[ $(lsblk -dnro PKNAME "$p") = "${disk##*/}" ]] || die "Wrong parent for $p"
        case $p in
            "$esp") expected=vfat:GENTOOEFI ;;
            "$swap") expected=swap:GENTOOSWAP ;;
            "$root") expected=btrfs:GENTOO ;;
        esac
        type=$(blkid -p -s TYPE -o value "$p")
        label=$(blkid -p -s LABEL -o value "$p")
        [[ $type:$label == "$expected" ]] || die "Wrong filesystem or label on $p"
        local id
        id=$(blkid -p -s UUID -o value "$p")
        [[ $id =~ ^[0-9A-Fa-f-]+$ ]] || die "Missing UUID"
        ids+=("$id")
    done
}
partition(){
    local part
    phase=partitioning
    parted -s "$disk" mklabel gpt mkpart ESP fat32 1MiB 2049MiB set 1 esp on mkpart Swap linux-swap 2049MiB 18433MiB mkpart Gentoo btrfs 18433MiB 100%
    udevadm settle
    for part in "$esp" "$swap" "$root"; do
        [[ $(lsblk -dnro PKNAME "$part") = "${disk##*/}" ]] || die "Wrong partition parent"
    done
    guard
    [[ $identity = "$original" ]] || die "Disk changed"
    [[ $(blockdev --getsize64 "$esp") = 2147483648 && $(blockdev --getsize64 "$root") -gt $((size-18435*1048576)) && $(blockdev --getsize64 "$swap") = 17179869184 ]] || die "Partition reread failed"
    wipefs -a "$esp" "$swap" "$root"
    mkswap -L GENTOOSWAP "$swap"
    mkfs.fat -F32 -n GENTOOEFI "$esp"
    mkfs.btrfs -L GENTOO "$root"
    udevadm settle
}
fresh_policy(){
    local tree sig labels
    tree=$(lsblk -nrpo NAME "$disk")
    sig=$(wipefs -n --noheadings -o TYPE "$disk")
    labels=$(lsblk -nro LABEL "$disk")
    if grep -Eq '^(GENTOOEFI|GENTOOSWAP|GENTOO)$' <<<"$labels"; then
        die "Gentoo labels found. Never erase to retry. Check resume."
    fi
    if [[ $action == install && ( $tree != "$disk" || -n $sig ) ]]; then
        die "Disk is populated. Normal install refuses existing filesystems or partitions."
    fi
}
cleanup(){
    local code=$?
    trap - EXIT ERR
    cd /
    if mountpoint -q "$target"; then
        umount -R "$target" || { echo "Unmount failed. Inspect $target before rebooting."; exit 1; }
    fi
    if ((code==0)) && [[ $phase == complete ]]; then echo "Installation complete. Clean unmount. Power off and remove the live media."; fi
    exit "$code"
}
case ${1:-check} in
check) inventory; detect; exit ;;
download-check) cd "$(mktemp -d)"; metadata; exit ;;
plan|install|replace|resume) action=$1 ;;
*) die "Use check, download-check, plan, install, replace or resume" ;;
esac
[[ $EUID = 0 && $(uname -m) = x86_64 && -d /sys/firmware/efi/efivars ]] || die "Use amd64 Gentoo LiveGUI in UEFI mode as root"
for tool in lspci nproc curl gpg blockdev find blkid chroot lsblk tar parted udevadm wipefs mkfs.fat mkfs.btrfs btrfs mkswap swapon dmesg dd tee mountpoint xz cmp flock; do command -v "$tool" >/dev/null || die "Missing $tool"; done
exec 9>/run/gentoo-v3.lock
flock -n 9 || die "Installer already running"
sb=(/sys/firmware/efi/efivars/SecureBoot-*)
[[ ! -e ${sb[0]} || $(od -An -tu1 -j4 -N1 "${sb[0]}" | tr -d ' ') = 0 ]] || die "Secure Boot must be off"
inventory
detect
read -rp 'Dedicated target disk path (no default): ' disk
guard
original=$identity
prefix=$(prefix_for "$disk")
esp=${prefix}1
swap=${prefix}2
root=${prefix}3
lsblk -o NAME,MODEL,SERIAL,SIZE,FSTYPE,MOUNTPOINTS "$disk"
echo "Selected $disk / $esp EFI 2 GiB / $swap swap 16 GiB / $root Btrfs remaining space"
if [[ $action != resume && $cards = *nvidia* ]]; then
    read -rp 'NVIDIA open kernel modules (yes for RTX 5070)? [yes/no] ' gpu
    case $gpu in yes) ;; no) cards=${cards/nvidia/nouveau} ;; *) die "Cancelled" ;; esac
fi
echo "Graphics $cards"
media_check
if [[ $action == plan ]]; then echo "Plan only. No target changes."; exit; fi
work=$(mktemp -d)
cd "$work"
target=$work/system
mkdir "$target"
trap cleanup EXIT
if [[ $action == resume ]]; then
    phase=resume
    layout
    mount -o ro,subvol=@ "$root" "$target"
    marker=$target/.gentoo-v3
    [[ -f $marker && ! -L $marker ]] || die "No v3 checkpoint on this disk"
    mapfile -t state < "$marker"
    [[ ${state[0]} == "v3 ${ids[*]}" ]] || die "Disk UUIDs differ from original installation"
    login=${state[1]}
    cards=${state[2]}
    [[ $login =~ ^[a-z][a-z0-9_]{0,20}$ && $cards =~ ^[a-z0-9\ ]+$ ]] || die "Bad checkpoint"
    [[ ! -e $target/.gentoo-complete ]] || die "Installation already completed"
    echo "Resume $login on $disk with $cards. Only resume a trusted installation you started."
    read -rp "Type RESUME $disk: " answer
    [[ $answer == "RESUME $disk" ]] || die "Cancelled"
    umount "$target"
    guard
    [[ $identity == "$original" ]] || die "Disk changed"
    layout
    [[ ${state[0]} == "v3 ${ids[*]}" ]] || die "Partitions changed"
    mount -o subvol=@,compress=zstd:3,noatime "$root" "$target"
else
    fresh_policy
    read -rp 'New lowercase login name: ' login
    [[ $login =~ ^[a-z][a-z0-9_]{0,20}$ && $login != root ]] || die "Invalid login"
    phase=download
    metadata
    fetch "$base/$archive" stage.tar.xz
    verify stage.asc stage.tar.xz
    unset GNUPGHOME
    tar -tf stage.tar.xz >/dev/null
    guard
    [[ $identity == "$original" ]] || die "Disk changed"
    lsblk -o NAME,MODEL,SERIAL,SIZE,FSTYPE,LABEL,MOUNTPOINTS "$disk"
    if [[ $action == replace ]]; then
        serial=$(lsblk -dno SERIAL "$disk" | sed 's/^ *//;s/ *$//')
        [[ -n $serial ]] || die "Replacement requires a hardware serial"
        read -rp 'This deletes every partition including CachyOS. Type the displayed disk serial after verifying backups: ' entered
        [[ $entered == "$serial" ]] || die "Cancelled"
    fi
    read -rp "ALL DATA WILL BE LOST. Type ERASE $disk ALL: " answer
    [[ $answer == "ERASE $disk ALL" ]] || die "Cancelled"
    guard
    [[ $identity == "$original" ]] || die "Disk changed"
    fresh_policy
    partition
    phase=extraction
    layout
    mount "$root" "$target"
    btrfs subvolume create "$target/@"
    btrfs subvolume create "$target/@home"
    umount "$target"
    mount -o subvol=@,compress=zstd:3,noatime "$root" "$target"
    tar --xattrs --xattrs-include='*.*' --numeric-owner -xpf stage.tar.xz -C "$target"
    printf '%s\n' "v3 ${ids[*]}" "$login" "$cards" > "$target/.gentoo-v3.new"
    sync
    mv "$target/.gentoo-v3.new" "$target/.gentoo-v3"
    sync
    echo "Checkpoint saved. If interrupted from now on use resume."
fi
phase=setup
cd "$target"
mkdir -p home efi
mount -o subvol=@home,compress=zstd:3,noatime "$root" home
mount "$esp" efi
rootid=$(blkid -s UUID -o value "$root")
espid=$(blkid -s UUID -o value "$esp")
cat > etc/fstab <<FSTAB
UUID=$rootid / btrfs subvol=@,compress=zstd:3,noatime 0 0
UUID=$rootid /home btrfs subvol=@home,compress=zstd:3,noatime 0 0
UUID=$espid /efi vfat umask=0077 0 2
UUID=$(blkid -s UUID -o value "$swap") none swap sw 0 0
FSTAB
cp -L --remove-destination /etc/resolv.conf etc/resolv.conf
mount -t proc proc proc
for dir in sys dev; do mount --rbind "/$dir" "$dir"; mount --make-rslave "$dir"; done
cat > root/setup.sh <<'INNER'
#!/bin/bash
set -Ee -o pipefail
trap 'echo "Setup failed at line $LINENO: $BASH_COMMAND. Use resume, never format." >&2' ERR
source /etc/profile
cd /
state=/var/lib/gentoo-v3
mkdir -p "$state"
if [[ ! -f $state/base.conf ]]; then
    cp /etc/portage/make.conf "$state/base.tmp"
    mv "$state/base.tmp" "$state/base.conf"
fi
cp "$state/base.conf" /etc/portage/make.conf
cat >> /etc/portage/make.conf <<'CONF'

EMERGE_DEFAULT_OPTS="--getbinpkg --jobs=1 --load-average=14"

USE="${USE} dist-kernel elogind -systemd"
CONF
printf 'MAKEOPTS="-j%s"\n' "$2" >> /etc/portage/make.conf
if [[ $3 != generic ]]; then printf 'VIDEO_CARDS="%s"\n' "$3" >> /etc/portage/make.conf; fi
for path in /etc/portage/{package.use,package.license,package.accept_keywords}; do
    if [[ -f $path ]]; then mv "$path" "$path.orig"; mkdir "$path"; mv "$path.orig" "$path/00-stage"; else mkdir -p "$path"; fi
done
cat > /etc/portage/package.use/local-pc <<'USE'
sys-kernel/installkernel dracut -grub
sys-process/runit scripts
sys-boot/limine uefi-x86-64
x11-drivers/nvidia-drivers kernel-open
net-misc/networkmanager wifi -iwd
media-video/pipewire sound-server pipewire-alsa
USE
cat > /etc/portage/package.license/local-pc <<'LICENSE'
sys-kernel/linux-firmware @BINARY-REDISTRIBUTABLE
x11-drivers/nvidia-drivers @BINARY-REDISTRIBUTABLE
LICENSE
echo "sys-boot/limine ~amd64" > /etc/portage/package.accept_keywords/limine
if [[ ! -e $state/synced ]]; then
    emerge-webrsync
    touch "$state/synced"
fi
eselect profile set default/linux/amd64/23.0/desktop/plasma
echo gentoo > /etc/hostname
ln -sf /usr/share/zoneinfo/UTC /etc/localtime
grep -qxF 'en_US.UTF-8 UTF-8' /etc/locale.gen || echo 'en_US.UTF-8 UTF-8' >> /etc/locale.gen
locale-gen
echo LANG=en_US.UTF-8 > /etc/locale.conf
mkdir -p /etc/modprobe.d /etc/dracut.conf.d
if [[ $3 = *nvidia* ]]; then echo 'blacklist nouveau' > /etc/modprobe.d/nvidia-local.conf; fi
echo 'hostonly="no"' > /etc/dracut.conf.d/10-local.conf
run_step(){
    local step=$1
    shift
    if [[ -f $state/$step ]]; then echo "Already completed $step"; return 0; fi
    echo "Starting $step"
    "$@"
    touch "$state/$step"
}
command -v getuto || emerge --getbinpkg=n --oneshot app-portage/getuto
run_step keys getuto
run_step world emerge --update --deep --newuse @world
run_step kernel emerge sys-kernel/linux-firmware sys-process/runit sys-fs/btrfs-progs sys-boot/limine sys-auth/elogind gui-libs/display-manager-init sys-boot/efibootmgr sys-kernel/installkernel sys-kernel/gentoo-kernel-bin
if [[ $3 = *nvidia* ]]; then run_step nvidia emerge '>=x11-drivers/nvidia-drivers-570.124.04'; fi
run_step desktop emerge net-misc/networkmanager net-wireless/wpa_supplicant kde-plasma/plasma-nm media-video/pipewire media-video/wireplumber kde-plasma/plasma-pa app-admin/sudo kde-plasma/plasma-meta kde-apps/konsole kde-apps/dolphin gui-apps/sddm
test -x /sbin/runit
test -x /etc/runit/2
install -m755 /etc/runit/rc/1.openrc.example /etc/runit/rc/1.boot.sh
echo 'RUNLEVEL=3 /sbin/openrc default' >> /etc/runit/rc/1.boot.sh
install -m755 /etc/runit/rc/3.openrc.example /etc/runit/rc/3.shutdown.sh
mkdir -p /etc/service
for tty in 2 3 4 5 6; do
    test -x "/etc/sv/getty-tty$tty/run"
    ln -sfn "/etc/sv/getty-tty$tty" "/etc/service/getty-tty$tty"
done
if [[ -L /etc/service/getty-tty1 ]]; then unlink /etc/service/getty-tty1; fi
echo 'DISPLAYMANAGER="sddm"' > /etc/conf.d/display-manager
for svc in dbus elogind NetworkManager display-manager; do rc-update add "$svc" default; done
rc-update add swap boot
test -x /usr/bin/gentoo-pipewire-launcher
mkdir -p /etc/xdg/autostart
if ! grep -qs 'Exec=.*gentoo-pipewire-launcher' /etc/xdg/autostart/*.desktop; then
cat > /etc/xdg/autostart/gentoo-audio.desktop <<'AUDIO'
[Desktop Entry]
Type=Application
Name=PipeWire and WirePlumber
Exec=/usr/bin/gentoo-pipewire-launcher
AUDIO
fi
cat > /usr/local/sbin/update-limine <<'UPDATE'
#!/bin/bash
set -Eeuo pipefail
trap 'echo "Limine failed at line $LINENO: $BASH_COMMAND" >&2' ERR
mountpoint -q /efi
esp_uuid=$(awk '$2=="/efi"{print substr($1,6)}' /etc/fstab)
device=$(findmnt -rn -o SOURCE --mountpoint /efi)
[[ -n $esp_uuid && $(blkid -s UUID -o value "$device") == "$esp_uuid" ]] || { echo "Wrong EFI partition"; exit 1; }
efi=$(find /usr/share -iname BOOTX64.EFI -ipath '*limine*' -print -quit)
[[ -s $efi ]] || { echo "Limine EFI binary missing"; exit 1; }
kernel=
while read -r candidate; do
    version=${candidate#/boot/vmlinuz-}
    [[ $version != *.old && -d /lib/modules/$version && -s $candidate ]] || continue
    kernel=$candidate
    break
done < <(find /boot -maxdepth 1 -type f -name 'vmlinuz-*' ! -name '*.old' | sort -Vr)
[[ -n $kernel ]] || { echo "No kernel with matching modules in /boot"; exit 1; }
echo "Preparing Limine for $version"
uuid=$(awk '$2=="/"{print substr($1,6)}' /etc/fstab)
[[ $uuid =~ ^[0-9a-f-]{36}$ ]]
mkdir -p /efi/EFI/BOOT
image=/boot/initramfs-$version.img
if [[ ! -s $image ]]; then
    dracut --no-hostonly "$image" "$version"
fi
test -s "$image"
# Stage a complete pair on the unused slot before switching the menu.
slot=A
if [[ -f /efi/limine.conf ]] && [[ $(awk '$1=="path:"{print $2;exit}' /efi/limine.conf) == boot\(\):/vmlinuz-A ]]; then slot=B; fi
for item in "$efi:EFI/BOOT/BOOTX64.EFI.new" "$kernel:vmlinuz-$slot" "$image:initrd-$slot"; do
    src=${item%%:*}
    dst=/efi/${item#*:}
    cp "$src" "$dst"
    cmp "$src" "$dst"
done
sync
options=
if [[ -f /etc/modprobe.d/nvidia-local.conf ]]; then options="nvidia_drm.modeset=1 modprobe.blacklist=nouveau"; fi
cat > /efi/limine.conf.new <<MENU
timeout: 5
/Gentoo Linux (runit)
    protocol: linux
    path: boot():/vmlinuz-$slot
    module_path: boot():/initrd-$slot
    cmdline: root=UUID=$uuid rootfstype=btrfs rootflags=subvol=@ rw init=/sbin/runit $options
MENU
if [[ -s /efi/limine.conf ]] && grep -q '^    path: boot():/vmlinuz-[AB]$' /efi/limine.conf; then
    sed -n '/^\/Gentoo Linux (runit)$/,/^    cmdline:/p' /efi/limine.conf |
        sed 's@^/Gentoo Linux (runit)$@/Previous Gentoo boot files@' >> /efi/limine.conf.new
fi
mv -f /efi/EFI/BOOT/BOOTX64.EFI.new /efi/EFI/BOOT/BOOTX64.EFI
mv -f /efi/limine.conf.new /efi/limine.conf
sync
test -s /efi/EFI/BOOT/BOOTX64.EFI
test -s /efi/limine.conf
UPDATE
chmod 755 /usr/local/sbin/update-limine
/usr/local/sbin/update-limine
if [[ ! -f $state/entry ]]; then
    efibootmgr -c -d "$4" -p 1 -L 'Gentoo Limine' -l '\EFI\BOOT\BOOTX64.EFI' || echo "Select the disk UEFI fallback entry"
    touch "$state/entry"
fi
if [[ ! -e $state/account ]]; then
    if id "$1" >/dev/null 2>&1; then
        [[ -e $state/creating && $(id -u "$1") -ge 1000 && $(getent passwd "$1" | cut -d: -f6) == "/home/$1" ]] || { echo "Account name already in use"; exit 1; }
    else
        touch "$state/creating"
        useradd -m -G wheel,audio,video,plugdev -s /bin/bash "$1"
    fi
    touch "$state/account"
fi
mkdir -p /etc/sudoers.d
echo '%wheel ALL=(ALL:ALL) ALL' > /etc/sudoers.d/wheel-local
chmod 440 /etc/sudoers.d/wheel-local
visudo -c
echo "Checking password for $1"
run_step user-password passwd "$1"
echo "Checking separate root password"
run_step root-password passwd root
INNER
# Log normal output, leaving password prompts on the terminal.
chroot "$target" /bin/bash /root/setup.sh "$login" "$jobs" "$cards" "$disk" 2>&1 | tee -a "$target/root/gentoo-install.log"
sync
touch "$target/.gentoo-complete"
sync
phase=complete
