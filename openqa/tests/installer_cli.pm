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

    # The marker is the last thing the installer writes: do not type into the
    # tty until the shell owns it again, or the command is echoed by the tty
    # while the installer's cleanup still runs and is lost with the prompt.
    # The extra Enter guarantees a prompt after the marker instead of matching
    # one that a previous wait may have consumed.
    send_key 'ret';
    wait_serial qr/\n# $/, timeout => 120;

    eval {
        atspi->run_command(
            'sudo -n cp /var/log/matupbx-install.log /tmp/matupbx-install.log', 60);
        atspi->upload_guest_file('/tmp/matupbx-install.log', 'matupbx-install.log');
    };

    # QEMU boots the live medium only once (-boot once=d), so this reaches the
    # installed disk. Schedule the reboot with a transient timer: the command
    # returns before the console is reset, and the timer runs independently of
    # the serial session. A bare "systemctl reboot" typed just before
    # reset_consoles is discarded with the console buffer.
    my $reboot = atspi->run_command(
        'sudo -n systemd-run --on-active=2 --unit=openqa-reboot systemctl reboot', 30);
    die 'could not schedule the reboot of the live medium'
      unless defined $reboot && $reboot == 0;
    reset_consoles;
}

1;
