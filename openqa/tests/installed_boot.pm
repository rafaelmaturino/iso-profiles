# SPDX-License-Identifier: GPL-2.0-or-later

use Mojo::Base 'basetest';
use testapi;
use installed_system;

sub test_flags {
    return {fatal => 1};
}

sub run {
    select_console 'sut';
    # The installed image boots its default entry without a visible GRUB menu.
    # Reaching a console login on the installed system, with the account the
    # installer created, proves the live medium was not booted again; the
    # headless check proves no desktop or display manager was installed.
    installed_system->assert_installed_boot;
}

# GRUB and the kernel publish no accessibility tree, so the screen is the only
# evidence of where the boot stopped. Diagnosis only.
sub post_fail_hook {
    eval { select_console 'sut'; save_screenshot; };
}

1;
