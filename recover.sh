#!/bin/bash
set -Eeuo pipefail
trap 'echo "Stopped on line $LINENO at $BASH_COMMAND" >&2' ERR
fail(){ echo "$*" >&2; exit 1; }
[[ $EUID = 0 ]] || fail 'Use sudo bash recover.sh'
disk=/dev/sda
lsblk -o NAME,MODEL,SIZE,FSTYPE,LABEL,MOUNTPOINTS "$disk"
for spec in 1:GENTOOEFI:vfat 2:GENTOOSWAP:swap 3:GENTOO:btrfs; do
    IFS=: read -r n label type <<<"$spec"
    p=$disk$n
    [[ $(blkid -s LABEL -o value "$p") = "$label" && $(blkid -s TYPE -o value "$p") = "$type" ]] || fail "Unexpected $p"
done
[[ -z $(lsblk -nr -o MOUNTPOINTS "$disk") ]] || fail "Target still mounted or in use"
t=$(mktemp -d)
mount -o ro,subvol=@ /dev/sda3 "$t"
trap 'cd /; umount -R "$t" && rmdir "$t"' EXIT
[[ $(sed -n '102p' "$t/root/setup.sh") = /usr/local/sbin/update-limine ]] || fail "Different setup script"
for n in 1 2 3; do
    id=$(blkid -s UUID -o value "/dev/sda$n")
    grep -Fq "UUID=$id " "$t/etc/fstab" || fail "Wrong disk UUID"
done
ls -l "$t/boot" "$t/usr/lib/modules"
find "$t/usr" -iname BOOTX64.EFI
cat "$t/usr/local/sbin/update-limine"
[[ ${1:-check} = finish ]] || exit 0
read -rp 'Confirm this is your partially installed Gentoo disk by typing RESUME /dev/sda: ' answer
[[ $answer = 'RESUME /dev/sda' ]] || fail Cancelled
read -rp 'Desired new username: ' login
[[ $login =~ ^[a-z][a-z0-9_]{0,20}$ ]] || fail 'Invalid login'
umount "$t"
mount -o subvol=@,compress=zstd:3 /dev/sda3 "$t"
mount -o subvol=@home,compress=zstd:3 /dev/sda3 "$t/home"
mount /dev/sda1 "$t/efi"
mount -t proc proc "$t/proc"
for d in dev sys; do mount --rbind "/$d" "$t/$d"; mount --make-rslave "$t/$d"; done
chroot "$t" /bin/bash -s -- "$login" <<'CHROOT'
set -Eeuo pipefail
if id "$1" >/dev/null 2>&1; then echo 'User already exists. Stop for inspection.'; exit 1; fi
helper=/usr/local/sbin/update-limine
tmp=$(mktemp)
trap 'rm -f "$tmp"' EXIT
cat > "$tmp" <<'HEAD'
#!/bin/bash
set -euo pipefail
mountpoint -q /efi
efi=$(find /usr/share -iname BOOTX64.EFI -ipath '*limine*' -print -quit)
test -s "$efi"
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
cp "$efi" /efi/EFI/BOOT/BOOTX64.EFI
cp "$kernel" /efi/vmlinuz.new
cp "$image" /efi/initrd.new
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
HEAD
grep -q 'init=/sbin/runit' "$tmp"
bash -n "$tmp"
bash -x "$tmp"
test -s /efi/EFI/BOOT/BOOTX64.EFI
test -s /efi/vmlinuz
test -s /efi/initrd
test -s /efi/limine.conf
install -m755 "$tmp" "$helper"
efibootmgr -c -d /dev/sda -p 1 -L 'Gentoo Limine' -l '\EFI\BOOT\BOOTX64.EFI' || echo 'Use the UEFI fallback entry'
useradd -m -G wheel,audio,video -s /bin/bash "$1"
mkdir -p /etc/sudoers.d
echo '%wheel ALL=(ALL:ALL) ALL' > /etc/sudoers.d/wheel-local
chmod 440 /etc/sudoers.d/wheel-local
visudo -c
passwd "$1" </dev/tty
passwd root </dev/tty
CHROOT
sync
echo 'Recovery commands completed. Check for unmount errors before restarting.'
