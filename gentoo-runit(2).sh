#!/bin/bash
set -Eeuo pipefail
export LC_ALL=C
die(){ echo "Stopped! $*" >&2; exit 1; }
trap 'echo "Failed at line $LINENO. Do not reformat. Save the error and command for troubleshooting." >&2' ERR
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
    [[ $transport != usb ]] || die "USB targets disabled"
    types=$(lsblk -nr -o TYPE "$disk")
    [[ -n $types ]] && ! grep -qvE '^(disk|part)$' <<<"$types" || die "Target has active device mappings"
    mounts=$(lsblk -nr -o MOUNTPOINTS "$disk")
    [[ -z $mounts ]] || die "Target mounted or in use"
    active=$(swapon --noheadings --show=NAME)
    [[ $active != *"$disk"* ]] || die "Active swap"
    size=$(blockdev --getsize64 "$disk")
    ((size >= 96*1024*1024*1024)) || die "Need at least 96 GiB"
    identity=$(lsblk -bdnro MAJ:MIN,SIZE,MODEL,SERIAL,WWN "$disk")
    [[ -n $identity ]] || die "Cannot identify disk"
}
case ${1:-check} in
check) inventory; detect; exit ;;
download-check) cd "$(mktemp -d)"; metadata; exit ;;
plan|install) action=$1 ;;
*) die "Use check, download-check, plan or install" ;;
esac
[[ $EUID = 0 && $(uname -m) = x86_64 && -d /sys/firmware/efi/efivars ]] || die "Boot the amd64 Gentoo live USB in UEFI mode as root"
for tool in lspci nproc curl gpg blockdev find blkid chroot lsblk tar; do command -v "$tool" || die "Missing $tool"; done
sb=(/sys/firmware/efi/efivars/SecureBoot-*)
[[ ! -e ${sb[0]} || $(od -An -tu1 -j4 -N1 "${sb[0]}" | tr -d ' ') = 0 ]] || die "Secure Boot must be off"
inventory
for tool in parted udevadm wipefs mkfs.fat mkfs.btrfs btrfs mkswap swapon; do command -v "$tool" || die "Missing $tool"; done
detect
read -rp 'Dedicated target disk path (no default): ' disk
guard
original=$identity
prefix=$(prefix_for "$disk")
esp=${prefix}1
swap=${prefix}2
root=${prefix}3
lsblk -o NAME,MODEL,SERIAL,SIZE,FSTYPE,MOUNTPOINTS "$disk"
echo "Replace everything on $disk with $esp EFI 2 GiB, $swap swap 16 GiB, $root Btrfs remaining space."
if [[ $cards = *nvidia* ]]; then
    read -rp 'Use NVIDIA open kernel modules (Turing or newer, including RTX 5070)? [yes/no] ' gpu
    case $gpu in
        yes) ;;
        no) cards=${cards/nvidia/nouveau} ;;
        *) die "Cancelled" ;;
    esac
fi
echo "Selected graphics: $cards"
if [[ $action = plan ]]; then echo "Plan only. No disk changes."; exit; fi
read -rp 'New lowercase login name: ' login
[[ $login =~ ^[a-z][a-z0-9_]{0,20}$ ]] || die "Invalid login"
work=$(mktemp -d)
cd "$work"
metadata
fetch "$base/$archive" stage.tar.xz
verify stage.asc stage.tar.xz
unset GNUPGHOME
lsblk -o NAME,MODEL,SERIAL,SIZE,FSTYPE,MOUNTPOINTS "$disk"
echo "This destroys ALL partitions and files on $disk."
read -rp "After verifying your external backup type ERASE $disk ALL: " answer
[[ $answer = "ERASE $disk ALL" ]] || die "Cancelled"
guard
[[ $identity = "$original" ]] || die "Disk changed"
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
target=$work/system
mkdir "$target"
mount "$root" "$target"
trap 'cd /; umount -R "$target" || echo "Check mounts before reboot"' EXIT
btrfs subvolume create "$target/@"
btrfs subvolume create "$target/@home"
umount "$target"
mount -o subvol=@,compress=zstd:3,noatime "$root" "$target"
tar --xattrs --xattrs-include='*.*' --numeric-owner -xpf stage.tar.xz -C "$target"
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
trap 'echo "Setup failed at line $LINENO" >&2' ERR
source /etc/profile
cd /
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
emerge-webrsync
eselect profile set default/linux/amd64/23.0/desktop/plasma
echo gentoo > /etc/hostname
ln -sf /usr/share/zoneinfo/UTC /etc/localtime
echo 'en_US.UTF-8 UTF-8' >> /etc/locale.gen
locale-gen
echo LANG=en_US.UTF-8 > /etc/locale.conf
mkdir -p /etc/modprobe.d /etc/dracut.conf.d
if [[ $3 = *nvidia* ]]; then echo 'blacklist nouveau' > /etc/modprobe.d/nvidia-local.conf; fi
echo 'hostonly="no"' > /etc/dracut.conf.d/10-local.conf
command -v getuto || emerge --getbinpkg=n --oneshot app-portage/getuto
getuto
emerge --update --deep --newuse @world
emerge sys-kernel/linux-firmware sys-process/runit sys-fs/btrfs-progs sys-boot/limine sys-auth/elogind gui-libs/display-manager-init sys-boot/efibootmgr sys-kernel/installkernel sys-kernel/gentoo-kernel-bin
if [[ $3 = *nvidia* ]]; then emerge '>=x11-drivers/nvidia-drivers-570.124.04'; fi
emerge net-misc/networkmanager net-wireless/wpa_supplicant kde-plasma/plasma-nm media-video/pipewire media-video/wireplumber kde-plasma/plasma-pa app-admin/sudo kde-plasma/plasma-meta kde-apps/konsole kde-apps/dolphin gui-apps/sddm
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
set -euo pipefail
mountpoint -q /efi
efi=$(find /usr/share -iname BOOTX64.EFI -ipath '*limine*' -print -quit)
test -s "$efi"
kernel=$(find /boot -maxdepth 1 -type f -name 'vmlinuz-*' | sort -V | tail -1)
test -s "$kernel"
version=${kernel#/boot/vmlinuz-}
test -d "/lib/modules/$version"
uuid=$(awk '$2=="/"{print substr($1,6)}' /etc/fstab)
[[ $uuid =~ ^[0-9a-f-]{36}$ ]]
mkdir -p /efi/EFI/BOOT
dracut --force --no-hostonly --add-drivers btrfs /boot/limine-initrd.img "$version"
cp "$efi" /efi/EFI/BOOT/BOOTX64.EFI
cp "$kernel" /efi/vmlinuz.new
cp /boot/limine-initrd.img /efi/initrd.new
mv /efi/vmlinuz.new /efi/vmlinuz
mv /efi/initrd.new /efi/initrd
options=
if [[ -f /etc/modprobe.d/nvidia-local.conf ]]; then options="nvidia_drm.modeset=1 modprobe.blacklist=nouveau"; fi
cat > /efi/limine.conf <<MENU
timeout: 5
/Gentoo Linux (runit)
    protocol: linux
    path: boot():/vmlinuz
    module_path: boot():/initrd
    cmdline: root=UUID=$uuid rootfstype=btrfs rootflags=subvol=@ rw init=/sbin/runit $options
MENU
sync
UPDATE
chmod 755 /usr/local/sbin/update-limine
/usr/local/sbin/update-limine
efibootmgr -c -d "$4" -p 1 -L 'Gentoo Limine' -l '\EFI\BOOT\BOOTX64.EFI' || echo "Select the disk UEFI fallback entry"
useradd -m -G wheel,audio,video -s /bin/bash "$1"
echo '%wheel ALL=(ALL:ALL) ALL' > /etc/sudoers.d/wheel-local
chmod 440 /etc/sudoers.d/wheel-local
visudo -c
echo "Set password for $1"
passwd "$1"
echo "Set a separate root recovery password"
passwd root
INNER
chroot "$target" /bin/bash /root/setup.sh "$login" "$jobs" "$cards" "$disk"
sync
echo "Setup completed. After unmounting, reboot and select Gentoo in the UEFI boot menu."
