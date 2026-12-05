# SPDX-License-Identifier: GPL-2.0-or-later

use Mojo::Base 'basetest';
use testapi;
use atspi;

# The live medium is terminal-only. Prove it before the installer runs: no
# display manager, no desktop, and every tool the text installer needs.
sub test_flags {
    return {fatal => 1};
}

sub run {
    select_console 'user-virtio-terminal';

    my @checks = (
        'test -x /usr/bin/matupbx-install',
        'command -v dialog >/dev/null',
        'command -v sgdisk >/dev/null',
        'command -v partprobe >/dev/null',
        'command -v rsync >/dev/null',
        'command -v chroot >/dev/null',
        'command -v genfstab >/dev/null',
        'command -v unsquashfs >/dev/null',
        'command -v mkfs.ext4 >/dev/null',
        'command -v mkfs.vfat >/dev/null',
        'test ! -x /usr/sbin/sddm',
        'test ! -x /usr/bin/calamares',
        '! pgrep -x sddm >/dev/null 2>&1',
        '! pgrep -x plasmashell >/dev/null 2>&1',
        'systemctl is-active --quiet multi-user.target',
        'sudo -n /usr/bin/matupbx-install --check',
    );
    my $probe = join ' && ', @checks;

    my $exit = atspi->run_command($probe, 180);
    die 'the live medium is not terminal-only or is missing installer tools'
      unless defined $exit && $exit == 0;

    record_info 'Terminal live',
      'No display manager or desktop; the text installer and its disk tools are present';
}

1;
