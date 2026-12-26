#!/bin/bash
set -euo pipefail
cd "$(dirname "$0")"
for file in gentoo-runit.sh tests.sh; do bash -n "$file"; done
sed '1,/<<.INNER.$/d;/^INNER$/,$d' gentoo-runit.sh | bash -n
sed '1,/<<.UPDATE.$/d;/^UPDATE$/,$d' gentoo-runit.sh | bash -n
source <(sed '/^case .*:-check/,$d' gentoo-runit.sh)
[[ $(threads 16 32500000) = 12 && $(threads 8 8300000) = 3 && $(threads 2 1000000) = 1 ]]
[[ $(graphics $'01:00.0 0300: 10de:2f04\n0b:00.0 0300: 1002:13c0') = *'nvidia amdgpu radeonsi' ]]
[[ $(graphics '00:01.0 0300: 1af4:1050') = virgl ]]
[[ $(graphics '00:02.0 0300: 8086:1234') = *'intel' ]]
[[ $(graphics '00:02.0 0403: 10de:1234') = generic ]]
for dev in sda vda xvda nvme0n1 mmcblk0; do allowed "/dev/$dev"; done
for dev in sda1 vda2 nvme0n1p3 loop0 sr0 dm-0; do if allowed "/dev/$dev"; then exit 1; fi; done
[[ $(prefix_for /dev/nvme0n1) = /dev/nvme0n1p && $(prefix_for /dev/vda) = /dev/vda ]]
echo "Hardware detection, path filters, job limits and syntax passed"
[[ $(graphics '00:02.0 0300: 15ad:0405') = *vmware ]]
[[ $(graphics '00:02.0 0300: 80ee:beef') = *virtualbox ]]
[[ $(graphics '00:02.0 0300: 1b36:0100') = *qxl ]]
# Exercise the read-only disk policy against fixture data only.
source <(sed -n '/^guard(){/,/^}/p' gentoo-runit.sh | sed 's/\[\[ -b $disk \]\]/true/')
disk=/dev/vda
findmnt(){ echo overlay; }
blockdev(){ echo 137438953472; }
swapon(){ echo "${swapname:-}"; }
lsblk(){
    case "$*" in
        *MOUNTPOINTS*) echo "${mounts_fixture:-}" ;;
        *' -o TYPE '*) printf '%b\n' "${tree:-disk}" ;;
        *TYPE*) echo disk ;;
        *TRAN*) echo "${bus:-virtio}" ;;
        *MAJ*) echo test ;;
        *) echo 0 ;;
    esac
}
guard
if (mounts_fixture=/; guard) 2>/dev/null; then exit 1; fi
if (bus=usb; guard) 2>/dev/null; then exit 1; fi
if (tree='disk\npart\ncrypt'; guard) 2>/dev/null; then exit 1; fi
if (swapname=/dev/vda2; guard) 2>/dev/null; then exit 1; fi
echo "Mock disk protections passed"
fixture=$(mktemp -d)
v=6.18.68-gentoo-dist-bin
mkdir -p "$fixture/boot" "$fixture/lib/modules/$v"
echo current > "$fixture/boot/vmlinuz-$v"
echo old > "$fixture/boot/vmlinuz-$v.old"
source <(sed -n '/^kernel=$/,/^echo "Preparing Limine/p' gentoo-runit.sh | sed "s@/boot@$fixture/boot@g;s@/lib/modules@$fixture/lib/modules@g")
[[ $kernel = "$fixture/boot/vmlinuz-$v" && $version = "$v" ]]
action=install
wipefs(){ echo "${signature:-}"; }
lsblk(){ case "$*" in *NAME*) echo /dev/vda ;; *LABEL*) echo "${label:-}" ;; esac; }
fresh_policy
if (signature=gpt; fresh_policy) 2>/dev/null; then exit 1; fi
if (action=replace; label=GENTOO; fresh_policy) 2>/dev/null; then exit 1; fi
lsblk(){ echo '/dev/loop0 squashfs'; }
dd(){ :; }
dmesg(){ echo "${fault:-clean}"; }
media_check
if (fault="SQUASHFS error: failed to read"; media_check) >/dev/null 2>&1; then exit 1; fi
echo 'Live media and existing installation protection passed'
# Test the embedded boot writer on a temporary filesystem with synthetic files.
mkdir -p "$fixture"/{efi,etc,usr/share/limine}
echo boot > "$fixture/usr/share/limine/BOOTX64.EFI"
echo image > "$fixture/boot/initramfs-$v.img"
echo 'UUID=11111111-2222-3333-4444-555555555555 / btrfs defaults 0 0' > "$fixture/etc/fstab"
sed '1,/<<.UPDATE.$/d;/^UPDATE$/,$d' gentoo-runit.sh | sed '/^mountpoint /,/Wrong EFI partition/d' |
    sed "s@/usr/share@$fixture/usr/share@g;s@/lib/modules@$fixture/lib/modules@g;s@/etc/@$fixture/etc/@g;s@/boot/@$fixture/boot/@g;s@find /boot @find $fixture/boot @g;s@/efi/@$fixture/efi/@g" > "$fixture/writer"
for slot in A B A; do
    bash "$fixture/writer"
    grep -m1 '    path:' "$fixture/efi/limine.conf" | grep -q "vmlinuz-$slot$"
    cmp "$fixture/efi/vmlinuz-$slot" "$fixture/boot/vmlinuz-$v"
done
[[ $(grep -c '    path:' "$fixture/efi/limine.conf") = 2 ]]
echo "EFI slot switching passed"
source <(sed -n '/^run_step(){/,/^}/p' gentoo-runit.sh)
state=$fixture
run_step once touch "$fixture/ran"
run_step once false
[[ -f $fixture/ran ]]
if bash -ec 'source <(sed -n "/^run_step(){/,/^}/p" gentoo-runit.sh); state=$1; run_step fail false' _ "$fixture"; then exit 1; fi
[[ ! -e $fixture/fail ]]
echo "Resume checkpoint tests passed"
