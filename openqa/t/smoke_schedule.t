# SPDX-License-Identifier: GPL-2.0-or-later
use strict;
use warnings;
use Test::More;
use testapi;
BEGIN { $INC{'autotest.pm'} = 1; $INC{'biglinux.pm'} = 1; }
no warnings qw(redefine once);
my @loaded;
local *autotest::loadtest = sub { push @loaded, $_[0]; };
local *biglinux::new = sub { return bless {}, 'biglinux'; };
local *testapi::set_distribution = sub {};

my @core = qw(installed_boot installed_health installed_security installed_matupbx);
my @desktop = qw(installed_login installed_reader installed_critical_apps);

for my $schedule (qw(release release_uefi)) {
    for my $iso (
        'biglinux_matupbx_2026-12-05_k618.iso',
        'biglinux_kde_2026-12-05_k618.iso',
    ) {
        for my $deep (0, 1) {
            @loaded = ();
            local *testapi::get_var = sub {
                return $schedule if $_[0] eq 'BIGLINUX_SCHEDULE';
                return $deep if $_[0] eq 'BIGLINUX_DEEP_APPLICATION_TESTS';
                return $iso if $_[0] eq 'BIGLINUX_ISO_FILENAME';
                return $_[1];
            };
            my $ok = do './openqa/main.pm';
            die $@ || $! unless $ok;

            for my $module (@core) {
                ok(scalar(grep(/\Q$module\E/, @loaded)), "$schedule/$iso must run $module");
            }
            if ($iso =~ /matupbx/) {
                # Headless appliance: no greeter, AT-SPI reader or desktop apps.
                for my $module (@desktop, qw(nonvisual_tasks installed_brave)) {
                    ok(!scalar(grep(/\Q$module\E/, @loaded)),
                        "$schedule/$iso must not run $module on the headless target");
                }
            }
            else {
                for my $module (@desktop) {
                    ok(scalar(grep(/\Q$module\E/, @loaded)), "$schedule/$iso must run $module");
                }
                is(scalar grep(/nonvisual_tasks/, @loaded), $deep,
                    "$schedule/$iso deep tasks require explicit opt-in=$deep");
                is(scalar grep(/installed_brave/, @loaded), $deep,
                    "$schedule/$iso extended Brave test is optional=$deep");
            }
        }
    }
}
done_testing;
