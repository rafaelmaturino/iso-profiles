# SPDX-License-Identifier: GPL-2.0-or-later

use Mojo::Base 'basetest';
use testapi;
use atspi;
use biglinux;

# Drive the terminal installer on the live medium, then reboot into the disk.
# The administrator password is sent only after the installer turns echo off.
sub test_flags {
    return {fatal => 1};
}

sub run {
    select_console 'user-virtio-terminal';

    my $firmware = get_var('UEFI', '0') eq '1' ? 'uefi' : 'bios';
    my $disk = get_var('MATUPBX_TARGET_DISK', '/dev/vda');
    my $user = get_var('BIGLINUX_TEST_USER', 'openqa');
    my $host = get_var('BIGLINUX_TEST_HOSTNAME', 'biglinux-openqa');
    my $password = biglinux->test_password;

    my $command = join ' ',
        'sudo -n /usr/bin/matupbx-install --yes',
        "--disk $disk",
        "--firmware $firmware",
        "--username $user",
        "--hostname $host",
        '--locale en_US.UTF-8',
        '--keymap us',
        '--timezone UTC',
        '--password-stdin',
        '--no-reboot';
    type_string $command;
    send_key 'ret';

    my $prompt = wait_serial qr/__MATUPBX_PASSWORD__/, timeout => 120;
    die 'the terminal installer did not ask for the password' unless defined $prompt;
    type_password($password);
    send_key 'ret';

    my $result = wait_serial(
        qr/(?:__MATUPBX_INSTALL_DONE__|__MATUPBX_INSTALL_FAILED__[^\r\n]*)/,
        timeout => 1800,
    );
    die 'the terminal installer returned no completion marker' unless defined $result;
    die "the terminal installer failed: $result" if $result =~ /FAILED/;

    eval {
        atspi->run_command(
            'sudo -n cp /var/log/matupbx-install.log /tmp/matupbx-install.log', 30);
        atspi->upload_guest_file('/tmp/matupbx-install.log', 'matupbx-install.log');
    };

    # QEMU boots the live medium only once (-boot once=d), so this reaches the
    # installed disk. installed_boot waits for the authenticated console.
    type_string 'sudo -n systemctl reboot';
    send_key 'ret';
    reset_consoles;
}

1;
