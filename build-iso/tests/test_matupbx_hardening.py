"""Security invariants of the MatuPBX appliance image.

Each test pins one decision that the audit found missing in the shipped image.
They are static checks on the build assets, so they run without root, without
a container and without network access.
"""
from pathlib import Path
import re


ROOT = Path(__file__).resolve().parents[2]
OVERLAY = ROOT / "sources/editions/matupbx/overlays/root"
GENERATED = ROOT / "biglinux/matupbx/root-overlay"

CHROOT_SETUP = OVERLAY / "opt/matupbx/chroot-setup.sh"
DB_INIT = OVERLAY / "opt/matupbx/matupbx-db-init.sh"
PROVISION = OVERLAY / "opt/matupbx/matupbx-provision.sh"
PROVISION_UNIT = OVERLAY / "etc/systemd/system/matupbx-provision.service"
INIT_UNIT = OVERLAY / "etc/systemd/system/matupbx-init.service"
HTTPD_CONF = OVERLAY / "etc/httpd/conf/matupbx.conf"
ODBC_INI = OVERLAY / "etc/odbc.ini"


def _text(path):
    return path.read_text(encoding="utf-8")


def test_provisioning_unit_is_enabled_and_skips_the_live_media():
    profile = _text(ROOT / "biglinux/matupbx/profile.conf")
    enabled = [line for line in profile.splitlines() if line.startswith("enable_systemd=(")]

    assert enabled, "profile.conf must declare enable_systemd"
    assert "'matupbx-provision'" in enabled[0], (
        "without the unit enabled the image ships placeholder credentials"
    )

    for unit in (PROVISION_UNIT, ROOT / "biglinux/matupbx/root-overlay/etc/systemd/system/matupbx-provision.service"):
        text = unit.read_text()
        assert "ConditionPathExists=!/run/miso/bootmnt" not in text, (
            f"{unit} must not use the installation medium mount to detect the live session: "
            "an installed system can still have that mount"
        )
        assert "ExecCondition=" in text and "overlay|squashfs" in text, (
            f"{unit} must skip only an overlay/squashfs live root"
        )


def test_first_boot_provisioning_exists_and_is_idempotent():
    script = _text(PROVISION)

    assert "chmod 700 \"$SECRETS_DIR\"" in script or "chmod 700 $SECRETS_DIR" in script
    assert "umask 077" in script
    assert ".provisioned" in script, "provisioning must be idempotent across reboots"
    for secret in ("DB_PASSWORD", "AMI_SECRET", "ARI_SECRET", "SESSION_SECRET", "ADMIN_PASSWORD"):
        assert secret in script, f"provisioning must generate {secret}"


def test_provisioning_unit_can_write_the_files_it_owns():
    units = (
        PROVISION_UNIT,
        ROOT / "biglinux/matupbx/root-overlay/etc/systemd/system/matupbx-provision.service",
    )

    for unit in units:
        text = _text(unit)
        # full would make /etc read-only; the script must write Asterisk, ODBC
        # and ufw configuration. yes still protects /usr and /boot.
        assert "ProtectSystem=yes" in text, f"{unit} must keep system binaries read-only"
        assert "ProtectHome=true" in text, f"{unit} must keep /home and /root protected"
        assert "StateDirectory=matupbx" in text, f"{unit} needs /var/lib/matupbx"
        assert "RuntimeDirectory=ufw" in text, f"{unit} needs a writable /run/ufw"
        assert "Environment=HOME=/var/lib/matupbx" in text, (
            f"{unit} must not depend on /root while ProtectHome=true"
        )

    script = _text(PROVISION)
    assert "FIRST_LOGIN=/var/lib/matupbx/first-login.txt" in script, (
        "the first-login handoff must live outside the ProtectHome= sandbox"
    )
    assert "/root/matupbx-first-login.txt" not in script


def test_provisioning_rewrites_every_shipped_credential():
    script = _text(PROVISION)

    # Asterisk: AMI, ARI and the ODBC connection.
    assert 'set_ini_key "$ASTERISK_ETC/manager.conf" snep secret' in script
    assert 'set_ini_key "$ASTERISK_ETC/ari.conf" snepari password' in script
    # res_odbc.conf sections are named after the connection ([snep]); the DSN
    # name (MySQL-snep) only appears in odbc.ini.
    assert 'set_ini_key "$ASTERISK_ETC/res_odbc.conf" snep password' in script
    assert "MySQL-snep Password" in script, "odbc.ini holds the same DSN password"
    # Application config.
    assert 'set_conf_key ambiente db.password' in script
    assert 'set_conf_key ambiente pass_sock' in script
    assert 'set_conf_key system session_secret' in script
    # The parameters screen runs as http (group asterisk) and must be able to
    # save setup.conf after provisioning rotated the credentials.
    assert 'chmod 0660 "$SETUP"' in script


def test_provisioning_restricts_database_privileges():
    script = _text(PROVISION)

    assert "REVOKE ALL PRIVILEGES, GRANT OPTION" in script
    assert "ON \\`snep\\`.*" in script or "ON `snep`.*" in script
    assert "WITH GRANT OPTION" not in script.replace("REVOKE ALL PRIVILEGES, GRANT OPTION", ""), (
        "the application account must not be granted GRANT OPTION"
    )
    assert "GRANT ALL" not in script


def test_firewall_never_opens_ami_or_ari():
    script = _text(PROVISION)
    allow_lines = [line for line in script.splitlines() if re.search(r"\bufw allow\b", line)]

    assert allow_lines, "provisioning must install firewall rules"
    for line in allow_lines:
        assert "port 80" in line, f"only the web UI may be opened: {line.strip()}"
        for closed in ("5038", "8088", "3306"):
            assert closed not in line, f"{closed} must stay closed: {line.strip()}"


def test_mariadb_root_uses_socket_authentication():
    script = _text(CHROOT_SETUP)

    assert "--auth-root-authentication-method=socket" in script
    assert "--auth-root-authentication-method=normal" not in script


def test_odbc_ini_uses_the_arch_driver_path():
    generated = GENERATED / "etc/odbc.ini"
    for path in (ODBC_INI, generated):
        configured = _text(path)
        driver = re.search(r"^Driver\s*=\s*(\S+)", configured, re.MULTILINE)

        assert driver, f"{path} must configure a driver"
        assert driver.group(1) == "/usr/lib/libmariadbodbc.so", (
            "the Debian path /usr/lib/odbc/libmyodbc.so does not exist on Arch"
        )
        assert "CHANGEME" in configured, f"{path} must ship placeholder credentials"
        assert "sneppass" not in configured, f"{path} still contains the shared password"
    # The image must not overwrite this file with the Debian copy.
    assert "install/etc/odbc.ini /etc/odbc.ini" not in _text(CHROOT_SETUP)


def test_application_tree_is_not_writable_by_the_web_server():
    script = _text(CHROOT_SETUP)

    assert 'chown -R root:asterisk "$APP"' in script
    assert 'chown -R http:http "$APP"' not in script
    assert 'chmod -R u+rwX,g+rX,g-w,o-rwx "$APP"' in script
    # Only the upload directory is writable by http.
    assert 'chown http:asterisk "$APP/arquivos"' in script
    assert "chmod -R o-rwx /etc/asterisk" in script
    assert "chmod 0640 /etc/odbc.ini" in script


def test_installer_directories_are_not_served():
    conf = _text(HTTPD_CONF)

    assert "Options -Indexes" in conf
    for directory in ("install", "configs", "docs", "lib", "bin"):
        assert re.search(
            rf'<Directory "/var/www/html/matupbx/{directory}">\s*Require all denied',
            conf,
        ), f"{directory}/ must not be served"


def test_asterisk_runtime_libraries_are_checked():
    script = _text(CHROOT_SETUP)

    assert "pacman -Rdd --noconfirm uriparser" in script, (
        "MatuPBX does not use ARI; do not link the Asterisk binary to liburiparser"
    )
    assert "rm -f /usr/lib/liburiparser.so*" in script, (
        "a failed package removal must not leave the library for configure to find"
    )
    assert "/tmp/liburiparser.saved" in script, (
        "an older Asterisk in a lower image layer may still need the library"
    )
    assert "menuselect/menuselect --disable \"$module\"" in script
    assert "res_ari" in script and "res_stasis" in script
    assert "march=x86-64" in script, (
        "the build host may expose instructions the QEMU guest does not"
    )
    assert "libxml2 libxslt" in script or "sqlite libxml2 libxslt" in script, (
        "menuselect compiles against libxml2 headers; the dev package must be "
        "installed before configure"
    )
    assert 'make -j"$(nproc)" >/tmp/asterisk-make.log' in script, (
        "CFLAGS on the make command line overrides the include paths Asterisk "
        "appends for menuselect (libxml2) and breaks the build"
    )
    assert "CFLAGS=\"$CFLAGS\" CXXFLAGS=" not in script, (
        "the generic flags already come from configure's makeopts"
    )
    assert "menuselect/menuselect --disable BUILD_NATIVE" in script, (
        "Asterisk enables -march=native by default, which overrides -march=x86-64"
    )
    assert "avx_scan /usr/sbin/asterisk" in script, (
        "the build must reject AVX/AVX-512 instructions the QEMU guest cannot run"
    )
    assert "mn ~ /^v/" in script and "vmcall" in script, (
        "scan decoded AVX mnemonics, not raw c4/c5/62 bytes in jump tables"
    )
    assert "ldd /usr/sbin/asterisk" in script, (
        "the build must refuse an Asterisk binary with missing shared libraries"
    )
    assert "/usr/sbin/asterisk -V" in script


def test_asterisk_gets_a_runtime_directory():
    script = _text(CHROOT_SETUP)

    assert "RuntimeDirectory=asterisk" in script, (
        "the Asterisk unit ships this line commented out and /run is a tmpfs, "
        "so the control socket and AMI never appear"
    )


def test_php_has_the_application_database_extensions():
    script = _text(CHROOT_SETUP)

    for extension in ("mysqli", "pdo_mysql"):
        assert f"extension=${{extension}}" in script or f"extension={extension}" in script, (
            f"Arch's php.ini does not enable {extension}; the application dies without it"
        )
    assert "php -m" in script, "the build must verify the enabled PHP modules"


def test_apache_uses_prefork_and_loads_php_module():
    script = _text(CHROOT_SETUP)

    assert "LoadModule mpm_prefork_module" in script, (
        "libphp.so only works with the prefork MPM; the stock Arch config uses event"
    )
    assert "LoadModule php_module" in script, (
        "php_module.conf only contains the handler; the module itself must be loaded"
    )
    assert "Include conf/extra/php_module.conf" in script
    assert "/usr/bin/httpd -t" in script, (
        "the build must fail on an invalid Apache configuration instead of shipping a broken httpd.service"
    )


def test_runtime_services_are_enabled_after_installation():
    script = _text(CHROOT_SETUP)

    for unit in ("httpd", "mariadb", "asterisk", "matupbx-provision", "matupbx-init"):
        assert unit in script, f"the build must enable {unit} after installing it"
    assert 'systemctl enable "$unit"' in script, (
        "profile.conf enable_systemd runs before the runtime packages exist; "
        "the chroot hook has to enable them explicitly"
    )


def test_installed_system_is_headless():
    generator = _text(ROOT / "sources/editions/matupbx/special-commands.sh")
    profile = _text(ROOT / "biglinux/matupbx/profile.conf")
    desktop = _text(ROOT / "biglinux/matupbx/Packages-Desktop")
    live = _text(ROOT / "biglinux/matupbx/Packages-Live")
    live_remove = _text(ROOT / "sources/editions/matupbx/Live-remove")

    assert 'displaymanager="none"' in profile, (
        "the target must not enable a display manager"
    )
    assert "Packages-Desktop >> biglinux/matupbx/Packages-Live" not in generator, (
        "the terminal live medium no longer inherits the desktop list"
    )
    assert re.search(r"^filesystem$", desktop, re.MULTILINE), (
        "keep one harmless package so the desktopfs layer still exists"
    )
    for package in ("plasma-desktop", "sddm", "dolphin", "calamares"):
        assert not re.search(rf"^{package}$", desktop, re.MULTILINE), (
            f"{package} must never reach the installed system"
        )
        assert not re.search(rf"^{package}$", live, re.MULTILINE), (
            f"{package} must not be installed on the terminal live medium"
        )
    for package in ("dialog", "gptfdisk", "parted", "squashfs-tools",
                    "arch-install-scripts"):
        assert re.search(rf"^{package}$", live, re.MULTILINE), (
            f"{package} is needed by the text installer"
        )
    assert re.search(r"^calamares$", live_remove, re.MULTILINE), (
        "the common live base still adds Calamares; Live-remove drops it"
    )
    assert "enable_systemd_live=('NetworkManager')" in profile, (
        "the live medium boots to a console, not a display manager"
    )


def test_live_medium_runs_the_terminal_installer():
    installer = ROOT / "biglinux/matupbx/live-overlay/usr/bin/matupbx-install"
    canonical = ROOT / "sources/editions/matupbx/overlays/live/usr/bin/matupbx-install"
    profile = _text(ROOT / "biglinux/matupbx/live-overlay/etc/skel/.bash_profile")

    assert installer.is_file() and installer.stat().st_mode & 0o111, (
        "the live medium must ship an executable terminal installer"
    )
    assert installer.read_text(encoding="utf-8") == canonical.read_text(encoding="utf-8"), (
        "matupbx-install drifted between sources and the generated live overlay"
    )
    text = installer.read_text(encoding="utf-8")
    for token in ("--yes", "--password-stdin", "--firmware", "--no-reboot",
                  "grub-install", "mkinitcpio -P", "systemctl set-default multi-user.target"):
        assert token in text, f"the terminal installer is missing {token}"
    assert 'sudo /usr/bin/matupbx-install' in profile, (
        "tty1 must land in the terminal installer"
    )


def test_first_boot_units_have_enough_time():
    for unit in (PROVISION_UNIT, INIT_UNIT):
        assert "TimeoutStartSec=300" in _text(unit), (
            f"{unit} must not hit the default 90 s timeout while MariaDB starts"
        )


def test_systemd_units_form_no_ordering_cycle():
    provision = _text(PROVISION_UNIT)
    init = _text(INIT_UNIT)

    assert "Before=matupbx-init.service" in provision
    init_before = re.search(r"^Before=(.*)$", init, re.MULTILINE)
    assert init_before, "matupbx-init.service must declare an order"
    assert "matupbx-provision.service" not in init_before.group(1), (
        "init must not run before provisioning while provisioning runs before init"
    )
    assert "After=mariadb.service matupbx-provision.service" in init


def test_generated_edition_matches_the_canonical_overlay():
    pairs = [
        "opt/matupbx/chroot-setup.sh",
        "opt/matupbx/matupbx-db-init.sh",
        "opt/matupbx/matupbx-provision.sh",
        "etc/systemd/system/matupbx-init.service",
        "etc/systemd/system/matupbx-provision.service",
        "etc/httpd/conf/matupbx.conf",
        "etc/odbc.ini",
        "etc/odbcinst.ini",
    ]

    for relative in pairs:
        canonical = OVERLAY / relative
        generated = GENERATED / relative
        assert generated.exists(), f"{generated} must be generated from the canonical overlay"
        assert canonical.read_text(encoding="utf-8") == generated.read_text(encoding="utf-8"), (
            f"{relative} drifted between sources/editions/matupbx and biglinux/matupbx"
        )


INSTALLER = ROOT / "biglinux/matupbx/live-overlay/usr/bin/matupbx-install"


def test_installer_creates_the_squashfs_mount_points_before_mounting():
    text = _text(INSTALLER)

    assert 'install -d -m 0755 "$WORK" "$WORK/rootfs" "$WORK/desktopfs"' in text, (
        "mount -t squashfs fails when $WORK/rootfs or $WORK/desktopfs does not exist"
    )
    assert 'install -d -m 0755 "$TARGET/run/udev"' in text, (
        "the tmpfs on $TARGET/run hides the udev directory created before it, "
        "so the bind mount needs the directory recreated"
    )


def test_installer_keeps_service_log_directories():
    text = _text(INSTALLER)

    assert 'rm -rf "$TARGET"/var/log/*' not in text, (
        "deleting /var/log/* removes the directories httpd and asterisk need "
        "to open their logs, and they fail on first boot"
    )
    assert 'find "$TARGET/var/log" -mindepth 1 -type f -delete' in text, (
        "clear the log files but keep the directory tree and its ownership"
    )


def test_serial_command_helper_drops_the_heredoc_trailing_newline():
    atspi = _text(ROOT / "openqa/lib/atspi.pm")

    assert "chomp $command;" in atspi, (
        "a heredoc carries a trailing newline; appending '; code=$?' then "
        "starts a line with ';' and bash rejects the whole wrapped command"
    )


def test_installer_pulls_getty_target_into_the_installed_system():
    text = _text(INSTALLER)

    assert (
        'ln -sfn /usr/lib/systemd/system/getty.target \\\n'
        '    "$TARGET/etc/systemd/system/multi-user.target.wants/getty.target"'
    ) in text, "getty.target has no [Install]; multi-user.target must want it"
    assert 'serial-getty@hvc0.service serial-getty@hvc1.service' in text, (
        "the installed system is administered over the serial console"
    )


def test_installer_binds_efivars_onto_sysfs_without_creating_it():
    text = _text(INSTALLER)

    assert 'install -d -m 0755 "$TARGET/sys/firmware/efi/efivars"' not in text, (
        "$TARGET/sys is a sysfs mount; creating or chmodding efivars there "
        "fails with EPERM and aborts the UEFI install"
    )
    assert 'mount --bind /sys/firmware/efi/efivars "$TARGET/sys/firmware/efi/efivars"' in text


def test_installer_completion_marker_comes_after_cleanup():
    text = _text(INSTALLER)

    assert 'trap - EXIT INT TERM\nlog "install finished"' in text, (
        "the EXIT trap must be disabled before the completion marker; otherwise "
        "the caller's next command races a cleanup still running in the shell"
    )


def test_installer_clears_a_stale_grub_saved_entry():
    text = _text(INSTALLER)

    assert 'rm -f "$TARGET/boot/grub/grubenv"' in text, (
        "a grubenv from the build can pin a live/memtest entry; the installed "
        "system must boot the first installed kernel entry"
    )


def test_installed_kernel_keeps_a_serial_console():
    generated = _text(ROOT / "biglinux/matupbx/root-overlay/etc/default/grub")
    generator = _text(ROOT / "sources/editions/matupbx/special-commands.sh")

    for text in (generated, generator):
        assert 'console=tty0 console=hvc0' in text, (
            "the installed appliance must leave boot evidence on the serial "
            "console used by the release gate and by headless servers"
        )


def test_headless_image_does_not_ship_the_mhwd_driver_repository():
    for path in (ROOT / "biglinux/matupbx/Packages-Mhwd",
                 ROOT / "sources/editions/matupbx/special-commands.sh"):
        text = _text(path)
        if path.name == "Packages-Mhwd":
            packages = [line.strip() for line in text.splitlines()
                        if line.strip() and not line.lstrip().startswith("#")]
            assert packages == [], (
                "the offline mhwd driver layer is ~1.5 GB and a headless PBX "
                "does not use NVIDIA/AMD/Vulkan/Xorg drivers"
            )
        else:
            assert 'cat > biglinux/matupbx/Packages-Mhwd <<\'MHWD\'' in text


def test_slim_appliance_removes_documentation_and_unused_filesystems():
    text = _text(ROOT / "biglinux/matupbx/Root-remove")

    for package in ("man-pages", "man-db", "texinfo", "btrfs-progs",
                    "cryptsetup", "lvm2", "mdadm", "os-prober",
                    "extra-biglinux-wallpapers", "timeshift"):
        assert re.search(rf"^{package}$", text, re.MULTILINE), (
            f"{package} is not needed by the terminal PBX and only inflates the ISO"
        )
    assert "GRUB_DISABLE_OS_PROBER=true" in _text(
        ROOT / "biglinux/matupbx/root-overlay/etc/default/grub")
