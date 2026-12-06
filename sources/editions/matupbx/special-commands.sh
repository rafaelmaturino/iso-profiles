#!/bin/bash
# SPDX-License-Identifier: GPL-3.0-or-later
#
# Runs from the repository root. The workflow invokes this with bash, so it
# does not inherit the step's -e: without this line a failed sed is invisible
# and a half-built profile gets committed.
set -euo pipefail

# --- Desktop: same graft as the kde edition ---------------------------------
# Packages-Desktop is the one list with no Manjaro base: Desktop-add IS the
# list. These four sections come verbatim from upstream -- this is where
# xorg-server and the printing stack arrive, so look here before concluding a
# package is missing from Desktop-add.
upstreamDesktop=manjaro-iso-profiles/manjaro/kde/Packages-Desktop
generatedDesktop=biglinux/matupbx/Packages-Desktop

sections=(
    "## Printing"
    "## Xorg Server and Graphics"
    "## Xorg Input Drivers"
    "## Misc"
)
sectionContents=()
for section in "${sections[@]}"; do
    content=$(sed -n "/^${section}[[:space:]]*$/,/^[[:space:]]*$/p" "$upstreamDesktop")
    if [[ -z "$content" ]]; then
        printf 'ERROR: missing section "%s" in %s\n' "$section" "$upstreamDesktop" >&2
        exit 1
    fi
    if [[ "$section" != "## Misc" ]] && ! grep -q '^[[:space:]]*[^#[:space:]]' <<< "$content"; then
        printf 'ERROR: no packages in section "%s" in %s\n' "$section" "$upstreamDesktop" >&2
        exit 1
    fi
    sectionContents+=("$content")
done
printf '%s\n\n' "${sectionContents[@]}" >> "$generatedDesktop"

# The void driver claims input devices and nothing uses it.
sed -i '/^xf86-input-void$/d' "$generatedDesktop"

# --- Installed system is headless ------------------------------------------
# manjaro-tools installs rootfs + desktopfs; livefs never reaches the target.
# MatuPBX is terminal-only and installs with /usr/bin/matupbx-install, so the
# live medium does not use the assembled desktop list at all. Keep one harmless
# package in Packages-Desktop so the desktopfs layer still exists for Calamares'
# unpackfs-era machinery.
cat > biglinux/matupbx/Packages-Desktop <<'HEADLESS'
# The installed system is headless: MatuPBX is administered through its web UI.
# One package keeps desktopfs a real layer; it is already part of rootfs and
# pulls nothing. The terminal live medium does not install a desktop.
filesystem
HEADLESS

# No display manager anywhere: the live medium boots to a console and the
# installed appliance boots to multi-user.target.
sed -i 's/^displaymanager=.*/displaymanager="none"/' biglinux/matupbx/profile.conf
grep -q '^displaymanager="none"' biglinux/matupbx/profile.conf

# mhwd-live is a desktop live-session service; the terminal live does not use
# it.
sed -i "s/^disable_systemd_live=('/disable_systemd_live=('mhwd-live' /" biglinux/matupbx/profile.conf
grep -q "^disable_systemd_live=('mhwd-live'" biglinux/matupbx/profile.conf

# A headless PBX needs no offline mhwd driver repository. The live and the
# installed system get their drivers from the kernel and linux-firmware;
# NVIDIA/AMD/Vulkan/Xorg packages here only inflated mhwdfs.sfs by ~1.5 GB.
cat > biglinux/matupbx/Packages-Mhwd <<'MHWD'
# Intentionally empty: this edition ships no offline mhwd driver repository.
MHWD

# --- MatuPBX runtime packages ----------------------------------------------
# The telephony stack is not in Manjaro/BigLinux repos (there is no asterisk
# package); apache/mariadb/php arrive here and /opt/matupbx/chroot-setup.sh
# compiles Asterisk 20 LTS inside the rootfs chroot during the image build.
cat >> biglinux/matupbx/Packages-Root <<'PACKAGES'
apache
php-apache
php-gd
php-odbc
unixodbc
mariadb
sox
PACKAGES

# --- Edition overlays -------------------------------------------------------
# make-profiles copies only sources/common/overlays; per-edition files are
# grafted onto the generated profile here. This has to happen BEFORE the
# branding seds below: they edit files this copy brings in (grub, theme art).
cp -a sources/editions/matupbx/overlays/root/. biglinux/matupbx/root-overlay/
if [[ -d sources/editions/matupbx/overlays/live ]]; then
    cp -a sources/editions/matupbx/overlays/live/. biglinux/matupbx/live-overlay/
fi
for removal in Root-remove Live-remove; do
    [[ -f "sources/editions/matupbx/$removal" ]] || continue
    cp -a "sources/editions/matupbx/$removal" "biglinux/matupbx/$removal"
done
test -f biglinux/matupbx/root-overlay/opt/matupbx/chroot-setup.sh
test -x biglinux/matupbx/live-overlay/usr/bin/matupbx-install

# The appliance boots to a text console; Plymouth would hide it.
if [[ -f biglinux/matupbx/root-overlay/etc/mkinitcpio.conf ]]; then
    sed -i 's/ plymouth//' biglinux/matupbx/root-overlay/etc/mkinitcpio.conf
fi

# The live medium has no graphical boot screen either. Drop the Plymouth
# splash from the generated live GRUB entries; the console shows boot text.
if [[ -f biglinux/matupbx/live-overlay/usr/share/grub/cfg/kernels.cfg ]]; then
    sed -i 's/ splash//g' biglinux/matupbx/live-overlay/usr/share/grub/cfg/kernels.cfg
    sed -i '/^[[:space:]]*linux /s/$/ console=tty0 console=hvc0/' \
        biglinux/matupbx/live-overlay/usr/share/grub/cfg/kernels.cfg
fi

# --- Branding ---------------------------------------------------------------
# GRUB distributor string.
if [[ -f biglinux/matupbx/root-overlay/etc/default/grub ]]; then
    sed -i '/GRUB_DISTRIBUTOR=/s/GRUB_DISTRIBUTOR=.*/GRUB_DISTRIBUTOR="MatuPBX"/' \
        biglinux/matupbx/root-overlay/etc/default/grub
    # The installed appliance is administered from a console. Keep the kernel
    # console on tty0 and mirror it to the virtio serial port, so a serial
    # login is visible and a failed boot leaves evidence there. On hardware
    # without hvc0 the kernel keeps tty0.
    sed -i '/^GRUB_CMDLINE_LINUX_DEFAULT=/s/.*/GRUB_CMDLINE_LINUX_DEFAULT="console=tty0 console=hvc0"/' \
        biglinux/matupbx/root-overlay/etc/default/grub
    # No dual-boot: do not pull os-prober into the image or scan other disks.
    sed -i '/^GRUB_DISABLE_OS_PROBER=/s/.*/GRUB_DISABLE_OS_PROBER=true/' \
        biglinux/matupbx/root-overlay/etc/default/grub
fi

# Live session identity (same pattern as xivastudio).
if [[ -f biglinux/matupbx/live-overlay/etc/sddm.conf ]]; then
    # Anchored: an unanchored /User=/ also matches RememberLastUser=.
    sed -i '/^User=/s/.*/User=matupbx/' biglinux/matupbx/live-overlay/etc/sddm.conf
    # biglinux-livecd ships livecd.desktop (X11) and livecdWayland.desktop.
    # The openQA gate deliberately requires the delivered Wayland session, and
    # BigLinux is dropping X11, so the live media must start the Wayland one.
    sed -i '/^Session=/s/.*/Session=livecdWayland.desktop/' \
        biglinux/matupbx/live-overlay/etc/sddm.conf
fi
if [[ -f biglinux/matupbx/live-overlay/etc/lxdm/lxdm.conf ]]; then
    sed -i '/autologin=/s/autologin=.*/autologin=matupbx/' biglinux/matupbx/live-overlay/etc/lxdm/lxdm.conf
fi
sed -i '/hostname=/s/hostname=.*/hostname="matupbx"/' biglinux/matupbx/profile.conf
sed -i '/username=/s/username=.*/username="matupbx"/' biglinux/matupbx/profile.conf
sed -i '/password=/s/password=.*/password="matupbx"/' biglinux/matupbx/profile.conf
sed -i '/ExecStart=/s/biglinux/matupbx/' biglinux/matupbx/live-overlay/usr/lib/systemd/system/getty@.service 2>/dev/null || true

# Boot menu artwork: build-iso.sh repoints variable.cfg at <distro>-live/theme.txt,
# so the live menu loads biglinux-live even for this edition. The image has to
# be there before the theme references it.
theme_root=biglinux/matupbx/live-overlay/usr/share/grub/themes
if [[ -f "$theme_root/manjaro-live/theme.txt" ]]; then
    sed -i 's/file = "biglinux-grub.png"/file = "matupbx.png"/' "$theme_root/manjaro-live/theme.txt"
fi
if [[ -d "$theme_root/biglinux-live" ]]; then
    cp "$theme_root/manjaro-live/matupbx.png" "$theme_root/biglinux-live/matupbx.png"
    if [[ -f "$theme_root/biglinux-live/theme.txt" ]]; then
        sed -i 's/file = "biglinux-grub.png"/file = "matupbx.png"/' "$theme_root/biglinux-live/theme.txt"
    fi
fi

# --- Services: terminal appliance + live installer session ------------------
# The installed system only needs the PBX stack, networking and the firewall.
# Bluetooth, printing, Samba, Avahi and the desktop helpers are not part of a
# headless appliance and would only add failed units in a VM.
sed -i "s|^enable_systemd=.*|enable_systemd=('matupbx-provision' 'httpd' 'mariadb' 'asterisk' 'matupbx-init' 'NetworkManager' 'cronie' 'ufw' 'fstrim.timer' 'pkgfile-update.timer')|" \
    biglinux/matupbx/profile.conf
grep -q "^enable_systemd=('matupbx-provision'" biglinux/matupbx/profile.conf

# The live medium boots to a console; the overlay getty logs the live user in
# on tty1, and no display manager or PBX service is started from the ISO.
sed -i "s|^enable_systemd_live=.*|enable_systemd_live=('NetworkManager')|" \
    biglinux/matupbx/profile.conf
grep -q "^enable_systemd_live=('NetworkManager')" biglinux/matupbx/profile.conf
