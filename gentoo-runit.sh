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
case ${1:-check} in
check) inventory; exit ;;
download-check) cd "$(mktemp -d)"; metadata; exit ;;
install) ;;
*) die "Use check, download-check or install" ;;
esac
[[ $EUID = 0 && $(uname -m) = x86_64 && -d /sys/firmware/efi/efivars ]] || die "Boot the amd64 Gentoo live USB in UEFI mode as root"
for tool in curl gpg blockdev find blkid chroot lsblk tar; do command -v "$tool" || die "Missing $tool"; done
sb=(/sys/firmware/efi/efivars/SecureBoot-*)
[[ $(od -An -tu1 -j4 -N1 "${sb[0]}" | tr -d ' ') = 0 ]] || die "Secure Boot must be off"
inventory
for tool in parted udevadm wipefs mkfs.fat mkfs.btrfs btrfs mkswap swapon; do command -v "$tool" || die "Missing $tool"; done
disk=/dev/nvme0n1
esp=${disk}p1
swap=${disk}p2
root=${disk}p3
guard(){
    local model size nodes swaps
    model=$(lsblk -dno MODEL "$disk" | sed 's/ *$//')
    size=$(blockdev --getsize64 "$disk")
    [[ $model = 'KINGSTON SNV3S2000G' && $size -ge 1999000000000 && $size -lt 2002000000000 ]] || die "Unexpected disk"
    [[ $(blockdev --getsize64 "$esp") = 1073741824 ]] || die "Expected original 1 GiB Void EFI partition"
    nodes=$(lsblk -nrpo NAME "$disk")
    [[ $nodes = "$disk"$'\n'"$esp"$'\n'"$swap"$'\n'"$root" ]] || die "Expected original three partitions"
    [[ $(blkid -p -s TYPE -o value "$esp") = vfat && $(blkid -p -s TYPE -o value "$swap") = swap && $(blkid -p -s TYPE -o value "${disk}p3") = btrfs ]] || die "Unexpected Void layout"
    swaps=$(swapon --noheadings --show=NAME)
    [[ -z $(lsblk -nro MOUNTPOINTS "$disk") && $swaps != *"$disk"* ]] || die "Mounted or active swap on target"
}
guard
serial=$(lsblk -dnro SERIAL "$disk")
[[ -n $serial ]] || die "No serial"
read -rp 'New lowercase login name: ' login
[[ $login =~ ^[a-z][a-z0-9_]{0,20}$ ]] || die "Invalid login"
work=$(mktemp -d)
cd "$work"
metadata
fetch "$base/$archive" stage.tar.xz
verify stage.asc stage.tar.xz
lsblk -o NAME,MODEL,SERIAL,SIZE,FSTYPE,MOUNTPOINTS "$disk"
echo "This destroys Void, swap, EFI and ALL files on $disk."
read -rp "After verifying your external backup type ERASE $serial ALL: " answer
[[ $answer = "ERASE $serial ALL" ]] || die "Cancelled"
guard
[[ $(lsblk -dnro SERIAL "$disk") = "$serial" ]] || die "Disk changed"
parted -s "$disk" mklabel gpt mkpart ESP fat32 1MiB 2049MiB set 1 esp on mkpart Swap linux-swap 2049MiB 18433MiB mkpart Gentoo btrfs 18433MiB 100%
udevadm settle
[[ $(blockdev --getsize64 "$esp") = 2147483648 && $(blockdev --getsize64 "$root") -gt 1970000000000 && $(blockdev --getsize64 "$swap") = 17179869184 ]] || die "Partition reread failed"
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
MAKEOPTS="-j12"
EMERGE_DEFAULT_OPTS="--getbinpkg --jobs=1 --load-average=14"
VIDEO_CARDS="nvidia amdgpu radeonsi"
USE="${USE} dist-kernel elogind -systemd"
CONF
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
echo 'blacklist nouveau' > /etc/modprobe.d/nvidia-local.conf
echo 'hostonly="no"' > /etc/dracut.conf.d/10-local.conf
command -v getuto || emerge --getbinpkg=n --oneshot app-portage/getuto
getuto
emerge --update --deep --newuse @world
emerge sys-kernel/linux-firmware sys-process/runit sys-fs/btrfs-progs sys-boot/limine sys-auth/elogind gui-libs/display-manager-init sys-boot/efibootmgr sys-kernel/installkernel sys-kernel/gentoo-kernel-bin
emerge '>=x11-drivers/nvidia-drivers-570.124.04' net-misc/networkmanager net-wireless/wpa_supplicant kde-plasma/plasma-nm media-video/pipewire media-video/wireplumber kde-plasma/plasma-pa app-admin/sudo kde-plasma/plasma-meta kde-apps/konsole kde-apps/dolphin gui-apps/sddm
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
cat > /efi/limine.conf <<MENU
timeout: 5
/Gentoo Linux (runit)
    protocol: linux
    path: boot():/vmlinuz
    module_path: boot():/initrd
    cmdline: root=UUID=$uuid rootfstype=btrfs rootflags=subvol=@ rw init=/sbin/runit nvidia_drm.modeset=1 modprobe.blacklist=nouveau
MENU
sync
UPDATE
chmod 755 /usr/local/sbin/update-limine
/usr/local/sbin/update-limine
efibootmgr -c -d /dev/nvme0n1 -p 1 -L 'Gentoo Limine' -l '\EFI\BOOT\BOOTX64.EFI' || echo "Select the Kingston UEFI fallback entry"
useradd -m -G wheel,audio,video -s /bin/bash "$1"
echo '%wheel ALL=(ALL:ALL) ALL' > /etc/sudoers.d/wheel-local
chmod 440 /etc/sudoers.d/wheel-local
visudo -c
echo "Set password for $1"
passwd "$1"
echo "Set a separate root recovery password"
passwd root
INNER
chroot "$target" /bin/bash /root/setup.sh "$login"
sync
echo "Setup completed. After unmounting, reboot and select Gentoo in the UEFI boot menu."
