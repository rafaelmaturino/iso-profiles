# SPDX-License-Identifier: GPL-2.0-or-later

use Mojo::Base 'basetest';
use testapi;
use atspi;
use biglinux;

# Smoke test for the MatuPBX appliance.
#
# The generic openQA schedule proves that the desktop and the installer work;
# it says nothing about the product this edition ships. This module runs only
# when /var/www/html/matupbx exists, so the same release schedule still works
# for the KDE and XivaStudio editions.
#
# It is deliberately about the first-boot contract: per-installation secrets,
# the queryable admin hash, the services and a real HTTP login. Full SIP,
# queue and voicemail tests need a softphone and a second endpoint and belong
# in a dedicated integration job.
sub test_flags {
    return {fatal => 1};
}

sub run {
    my $present = atspi->run_command('test -d /var/www/html/matupbx', 30);
    die 'could not determine whether MatuPBX is installed' unless defined $present;
    return if $present != 0;

    unless (biglinux->become_root) {
        die 'the MatuPBX smoke test could not obtain root';
    }

    my @checks = (
        ['provisioning marker', q#test -f /etc/matupbx/.provisioned#],
        ['secrets file', q#test -s /etc/matupbx/secrets#],
        ['secrets mode', q#test "$(sudo -n stat -c %a /etc/matupbx/secrets)" = 600#],
        ['first-login file', q#test -s /var/lib/matupbx/first-login.txt#],
        ['first-login mode', q#test "$(sudo -n stat -c %a /var/lib/matupbx/first-login.txt)" = 600#],
        ['setup.conf rewritten', q#! sudo -n grep -q CHANGEME /var/www/html/matupbx/includes/setup.conf#],
        ['manager.conf rewritten', q#! sudo -n grep -q CHANGEME /etc/asterisk/manager.conf#],
        ['ari.conf rewritten', q#! sudo -n grep -q CHANGEME /etc/asterisk/ari.conf#],
        ['res_odbc.conf rewritten', q#! sudo -n grep -q CHANGEME /etc/asterisk/res_odbc.conf#],
        ['odbc.ini rewritten', q#! sudo -n grep -q CHANGEME /etc/odbc.ini#],
        ['odbc driver path', q#sudo -n grep -q /usr/lib/libmariadbodbc.so /etc/odbc.ini#],
        ['admin bcrypt hash', q#sudo -n mariadb -N snep -e "SELECT password FROM users WHERE name='admin'" | grep -Eq '^\$2[aby]\$'#],
        ['application grants', q#sudo -n mariadb -N -e "SHOW GRANTS FOR 'snep'@'localhost'" | grep -q 'ON .snep.'#],
        ['no global grants', q#! sudo -n mariadb -N -e "SHOW GRANTS FOR 'snep'@'localhost'" | grep -E '^GRANT .* ON \*\.\*' | grep -vq '^GRANT USAGE ON \*\.\*'#],
        ['services active', q#systemctl is-active --quiet httpd mariadb asterisk matupbx-provision matupbx-init#],
        ['services enabled', q#systemctl is-enabled --quiet httpd mariadb asterisk matupbx-provision matupbx-init#],
        ['asterisk 20', q#sudo -n asterisk -rx 'core show version' | grep -q 'Asterisk 20'#],
        ['voicemail ODBC module', q#sudo -n asterisk -rx 'module show like app_voicemail_odbc' | grep -q app_voicemail_odbc#],
        ['panel reachable', q#curl --fail --silent --show-error --max-time 20 -o /dev/null http://127.0.0.1/matupbx/#],
        ['admin login', q#pass=$(sudo -n awk '/^Senha:/{print $2}' /var/lib/matupbx/first-login.txt); ok=0; for u in http://127.0.0.1/matupbx/auth/login http://127.0.0.1/matupbx/index.php/auth/login; do [ "$(curl --silent --output /dev/null --write-out '%{http_code}' --data "user=admin" --data-urlencode "password=$pass" "$u")" = 302 ] && ok=1; done; test "$ok" = 1#],
        ['AMI/ARI loopback only', q#! ss -ltnH | awk '{print $4}' | grep -E ':(5038|8088)$' | grep -qvE '^(127\.|\[::1\])'#],
        ['firewall active', q#sudo -n ufw status | grep -q '^Status: active'#],
    );

    my @failures;
    for my $check (@checks) {
        my ($description, $command) = @$check;
        my $result = atspi->run_command($command, 90);
        push @failures, $description unless defined $result && $result == 0;
    }

    die 'MatuPBX smoke test failed: ' . join(', ', @failures) if @failures;

    record_info 'MatuPBX',
      'provisioning, credentials, services, Asterisk ODBC and the admin login are healthy';
}

1;
