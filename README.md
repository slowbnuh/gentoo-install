# Gentoo v3 • One installer for VMware and physical hardware

**Keep your CachyOS installation while testing.** Use a new VMware guest with UEFI, Secure Boot disabled, 6 vCPUs, 12 GiB RAM, NAT and one blank 128 GiB virtual disk. Never attach physical disks to the guest. The full installation and boot of v3 have not yet been verified.

The target is amd64 UEFI, Limine, runit as PID 1, OpenRC for startup and desktop services, KDE Plasma, SDDM, NetworkManager, PipeWire and WirePlumber. The distribution kernel includes common storage and network drivers. Use Ethernet during setup. Defaults are US English and UTC. This is a whole-disk, unencrypted installation with a 2 GiB EFI partition, 16 GiB swap and Btrfs @ and @home subvolumes sharing the remainder. No hibernation.

## 1. Publish once from CachyOS

Extract the ZIP. Open https://github.com/slowbnuh/gentoo-install/upload/main and upload the individual files to the repository root, replacing gentoo-runit.sh and README.md. Confirm the filename has no (2) suffix. Commit to main. The old recover.sh and numbered installers are obsolete for v3. Do not mix them. Keep this guide and the original checksum offline.

## 2. Boot trusted live media

Download the official amd64 LiveGUI ISO at https://www.gentoo.org/downloads/ and compare its SHA-256 with Gentoo's published digest. Mount the ISO directly in VMware. On the PC use a different reliable USB stick, verify the written image and avoid the SD card/reader that produced I/O errors. Back up files to another drive, restore sample files to check them, and unplug the backup before any real installation.

Keep Secure Boot disabled for this installer. Do not run installation commands from your installed CachyOS. In LiveGUI, open Konsole. Omit sudo if already at a root prompt. Run one command at a time. Stop if anything fails.

## 3. Download and verify

Use the extracted local files or, after publishing, run:

~~~bash
curl -fL 'https://raw.githubusercontent.com/slowbnuh/gentoo-install/main/gentoo-runit.sh' -o gentoo-runit.sh
echo 'c337b60403becb6dc1cacf65e4afa534a218db235314e358254be0a2c2bc0df8  gentoo-runit.sh' | sha256sum -c -
~~~

The output must say OK. This pinned checksum applies only to this v3 release. For a local copy, run sha256sum -c SHA256SUMS in the extracted folder.

## 4. Preview

~~~bash
bash gentoo-runit.sh check
bash gentoo-runit.sh download-check
sudo bash gentoo-runit.sh plan
~~~

Enter a whole disk path from the inventory. Your earlier VM used /dev/sda and your Kingston used /dev/nvme0n1. These can change. Identify disks by model, size and serial. Verify that no target partitions are mounted or in use. Never select live media. Plan reads the live SquashFS loop device and checks kernel errors. No target writes. A successful read cannot guarantee future hardware reliability.

On your RTX 5070 answer yes to NVIDIA open kernel modules. Expect nvidia amdgpu radeonsi if both GPUs are enabled. VMware should detect its own GPU. The installer accepts redistributable firmware and NVIDIA licenses and enables Gentoo's testing keyword for Limine. Review the script and proceed only if you agree.

## 5. Choose exactly one action

**New blank virtual or physical disk** (minimum 96 GiB)

~~~bash
sudo bash gentoo-runit.sh install
~~~

This rejects existing partitions and signatures. Use a new blank disk for testing. A blank-looking disk can still hold recoverable data. Confirm the target again before typing the requested erase phrase.

**Deliberately replacing an existing system** (only after testing and backing up)

The separate command is `sudo bash gentoo-runit.sh replace`. This destroys CachyOS, its bootloader and all personal files if you select that drive. There is no automatic rollback. It requires the disk serial and typed erase phrase. It refuses existing installer labels. If you want to keep CachyOS, use a separate blank disk or VM instead.

Enter a new lowercase username. The stage signature and archive are checked before the final erase prompt. Keep power and Ethernet connected. After extraction, look for “Checkpoint saved”. At the password prompts enter your user password twice, then a different root password twice. Characters are hidden.

## 6. If something fails

**Never run install or replace to retry.** Save a photo of the failing command. If you see /usr/bin/ls: Input/output error, SquashFS errors or device errors, stop writes. Inspect dmesg and identify the affected device. For suspect live media, boot a fresh verified USB. For NVMe errors, investigate the disk before continuing. Never force past the checks.

Once “Checkpoint saved” appeared, you can retry setup with this same file from healthy LiveGUI media. Download and verify it again if needed. Use only a trusted disk where you started this exact version.

~~~bash
sudo bash gentoo-runit.sh resume
~~~

Select the same disk even if the device name changed. Review the detected disk and saved username before confirming RESUME. All target partitions must be unmounted and swap inactive. Resume checks the filesystem labels, three saved UUIDs and the v3 marker. It skips completed package groups and retries unfinished work. It updates boot files and completes account setup without partitioning or formatting. No recover.sh is involved.

Setup output is stored in /root/gentoo-install.log inside the installed Btrfs @ subvolume. Before the checkpoint, on a missing marker, a UUID mismatch, a completed install or a pre-v3 installation, stop and investigate. Resume cannot recreate lost data or fix broken hardware. A package conflict may still require manual correction.

## 7. Boot and verify

Wait for “Installation complete. Clean unmount.” Power off LiveGUI, remove the ISO or USB, then select Gentoo Limine or the UEFI disk entry. Log into Plasma and check:

~~~bash
sudo readlink -f /proc/1/exe
uname -r
findmnt /
findmnt /home
swapon --show
rc-status
nmcli device
wpctl status
~~~

Expect runit, both Btrfs mounts, 16 GiB swap, Ethernet and audio devices. Test Wi-Fi and nvidia-smi on the physical machine. Save work and test another boot with sudo runit-init 6.

After kernel or Limine upgrades, check findmnt /efi then run sudo /usr/local/sbin/update-limine before rebooting. It skips .old kernels and stages a verified kernel/initramfs pair on the alternate slot. Keep previous kernel modules installed for fallback. The previous menu entry is not a full system backup. The updater replaces the Limine configuration.

## Local checks

Run bash tests.sh in the extracted directory for syntax and simulated tests. No real disks are partitioned by those tests.
