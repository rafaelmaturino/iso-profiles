# SPDX-License-Identifier: GPL-2.0-or-later

use Mojo::Base 'basetest';
use testapi;
use atspi;
use installed_system;

sub test_flags {
    return {fatal => 1};
}

# The greeter process can exist before its compositor maps a surface and
# accepts keyboard input. If the password is typed during that window the
# first keys are lost, the greeter stays up and the session never starts.
# Wake a possibly blanked output, replace any partially typed password and
# try again.
sub _type_login {
    my ($password) = @_;
    select_console 'sut';
    send_key 'shift';
    send_key 'ctrl-a';
    send_key 'backspace';
    type_password($password);
    send_key 'ret';
}

sub run {
    # The greeter is ready when its process is up, which the serial console can
    # answer without knowing what the theme looks like. The screenshot is kept
    # only as evidence in the job, never as the condition: SDDM's theme and
    # language are free to change between builds.
    installed_system->assert_greeter;
    save_screenshot;

    my $password = installed_system->test_password;
    my $error;
    my $logged_in = 0;
    for my $attempt (1 .. 2) {
        # Give the greeter's first paint and input focus time to settle.
        sleep 5 if $attempt == 1;
        _type_login($password);
        $logged_in = eval { installed_system->assert_desktop; 1 };
        last if $logged_in;
        $error = $@;
        # Only retry while the greeter still owns the screen. If it is gone,
        # the credentials were accepted and the failing check is the session
        # probe; typing the password again would leak it into the desktop.
        my $greeter = atspi->run_command_until(
            'pgrep -f "sddm-greeter" >/dev/null 2>&1', 10);
        last unless defined $greeter && $greeter == 0;
        record_info 'Login retry',
          "The greeter still owns the screen after attempt $attempt; retrying the keyboard login";
        sleep 3;
    }
    die $error unless $logged_in;

    record_info 'Coverage boundary', 'SDDM keyboard login is functional evidence, not reader certification';
}

1;
