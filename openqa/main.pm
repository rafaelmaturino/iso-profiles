# SPDX-License-Identifier: GPL-2.0-or-later

use Mojo::Base -strict;
use autotest;
use File::Basename 'dirname';
use lib dirname(__FILE__) . '/lib';
use biglinux;
use testapi;

testapi::set_distribution(biglinux->new);

# GRUB is intentionally not validated: if the boot loader is broken nothing
# boots and the first module below fails with an obvious timeout.

# The MatuPBX appliance is headless: its installed system has no display
# manager, desktop or AT-SPI session. The KDE and XivaStudio editions still
# ship a desktop, so they keep the graphical modules. The ISO name is the only
# edition marker available to the schedule; biglinux.pm derives the live user
# from it the same way.
my $iso = get_var('BIGLINUX_ISO_FILENAME', '');
my $headless = $iso =~ m{\Abiglinux_matupbx_} ? 1 : 0;

# Install and the installed system, shared by both firmware plans.
my @install = map { "openqa/tests/$_.pm" } qw(
    installer_launch installer_partitions installer_user installer_install
    installed_boot installed_health installed_security
);
# Desktop-only coverage: greeter login, AT-SPI and the installed applications.
# Not applicable to a headless appliance, where none of them exist.
push @install, map { "openqa/tests/$_.pm" } qw(
    installed_login installed_reader nonvisual_tasks installed_critical_apps installed_brave
) unless $headless;
# Skips itself when the edition does not ship the PBX.
push @install, 'openqa/tests/installed_matupbx.pm';

my $live = 'openqa/tests/live_desktop.pm';
my $applications = 'openqa/tests/applications.pm';

my %schedules = (
    live => [$live],
    applications => [$live, $applications],
    release => [$live, $applications, @install],
    release_uefi => [$live, @install],
);

my $schedule = get_var('BIGLINUX_SCHEDULE', 'live');
die "Unknown openQA schedule '$schedule'" unless exists $schedules{$schedule};
my $deep = get_var('BIGLINUX_DEEP_APPLICATION_TESTS', '0');
die 'BIGLINUX_DEEP_APPLICATION_TESTS must be 0 or 1' unless $deep =~ /\A[01]\z/;
# The default application contract is open -> accessible content -> shortcut -> exit.
# Task-specific tests and Orca instrumentation are explicit opt-ins only.
for my $module (@{$schedules{$schedule}}) {
    next if !$deep && $module =~ m{/(?:nonvisual_tasks|installed_brave)\.pm\z};
    autotest::loadtest($module);
}

1;
