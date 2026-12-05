# SPDX-License-Identifier: GPL-2.0-or-later

use Mojo::Base 'basetest';
use testapi;
use atspi;
use guest_shell qw(marker_format);

# Smoke test for the MatuPBX appliance.
#
# The generic openQA schedule proves that the desktop and the installer work;
# it says nothing about the product this edition ships. This module runs only
# when /var/www/html/matupbx exists, so the same release schedule still works
# for the KDE and XivaStudio editions.
#
# The probe runs as one sudo shell instead of several sudo commands: the
# installed system may set timestamp_timeout=0, and an interactive sudo
# fallback tries to cancel itself with Ctrl-C, which the virtio backend cannot
# map when the tty layout is not en-US.
sub test_flags {
    return {fatal => 1};
}

sub run {
    my $present = atspi->run_command('test -d /var/www/html/matupbx', 30);
    die 'could not determine whether MatuPBX is installed' unless defined $present;
    return if $present != 0;

    select_console 'user-virtio-terminal';

    my $probe = <<'SHELL';
[ -d /var/www/html/matupbx ] || { printf '__OA_MATUPBX_ABSENT__\n'; exit 0; }
uid=$(id -u)
provisioned=0; [ -f /etc/matupbx/.provisioned ] && provisioned=1
secrets=0; [ -s /etc/matupbx/secrets ] && secrets=1
secrets_mode=0; [ "$(stat -c %a /etc/matupbx/secrets 2>/dev/null)" = 600 ] && secrets_mode=1
login_file=0; [ -s /var/lib/matupbx/first-login.txt ] && login_file=1
login_mode=0; [ "$(stat -c %a /var/lib/matupbx/first-login.txt 2>/dev/null)" = 600 ] && login_mode=1
setup_bad=0; grep -q CHANGEME /var/www/html/matupbx/includes/setup.conf 2>/dev/null && setup_bad=1
manager_bad=0; grep -q CHANGEME /etc/asterisk/manager.conf 2>/dev/null && manager_bad=1
ari_bad=0; grep -q CHANGEME /etc/asterisk/ari.conf 2>/dev/null && ari_bad=1
odbc_bad=0; grep -q CHANGEME /etc/asterisk/res_odbc.conf 2>/dev/null && odbc_bad=1
odbcini_bad=0; grep -q CHANGEME /etc/odbc.ini 2>/dev/null && odbcini_bad=1
odbc_driver=0; grep -q /usr/lib/libmariadbodbc.so /etc/odbc.ini 2>/dev/null && odbc_driver=1
admin=0
hash=$(mariadb -N snep -e "SELECT password FROM users WHERE name='admin'" 2>/dev/null || true)
case "$hash" in
    \$2a\$* | \$2b\$* | \$2y\$*) admin=1 ;;
esac
grants=$(mariadb -N -e "SHOW GRANTS FOR 'snep'@'localhost'" 2>/dev/null || true)
grant=0; printf '%s\n' "$grants" | grep -q 'ON .snep.' && grant=1
global=0; printf '%s\n' "$grants" | grep -E '^GRANT .* ON \*\.\*' | grep -qv '^GRANT USAGE ON \*\.\*' && global=1
active=0; systemctl is-active --quiet httpd mariadb asterisk matupbx-provision matupbx-init && active=1
enabled=0; systemctl is-enabled --quiet httpd mariadb asterisk matupbx-provision matupbx-init && enabled=1
ast20=0; /usr/sbin/asterisk -rx 'core show version' 2>/dev/null | grep -q 'Asterisk 20' && ast20=1
vm=0; /usr/sbin/asterisk -rx 'module show like app_voicemail_odbc' 2>/dev/null | grep -q app_voicemail_odbc && vm=1
panel=0; curl --fail --silent --show-error --max-time 20 -o /dev/null http://127.0.0.1/matupbx/ && panel=1
login=0
pass=$(awk '/^Senha:/{print $2}' /var/lib/matupbx/first-login.txt 2>/dev/null || true)
if [ -n "$pass" ]; then
    for u in http://127.0.0.1/matupbx/auth/login http://127.0.0.1/matupbx/index.php/auth/login; do
        code=$(curl --silent --output /dev/null --write-out '%{http_code}' --max-time 20 \
            --data "user=admin" --data-urlencode "password=$pass" "$u" 2>/dev/null || true)
        printf '%s -> %s\n' "$u" "$code" >>/tmp/openqa-matupbx-login.log
        [ "$code" = 302 ] && login=1
    done
fi
loop=0
! ss -ltnH 2>/dev/null | awk '{print $4}' | grep -E ':(5038|8088)$' \
    | grep -qvE '^(127\.|\[::1\])' && loop=1
fw=0; ufw status 2>/dev/null | grep -q '^Status: active' && fw=1
curl --silent --show-error --max-time 20 -i http://127.0.0.1/matupbx/ >/tmp/openqa-matupbx-panel.log 2>&1 || true
tail -120 /var/log/httpd/error_log >/tmp/openqa-matupbx-httpd.log 2>&1 || true
{
    printf '=== asterisk -rx core show version ===\n'
    /usr/sbin/asterisk -rx 'core show version' 2>&1 || true
    printf '=== asterisk -rx module show app_voicemail_odbc ===\n'
    /usr/sbin/asterisk -rx 'module show like app_voicemail_odbc' 2>&1 || true
    printf '=== systemctl status asterisk ===\n'
    systemctl status asterisk --no-pager --lines=60 2>&1 || true
    printf '=== journalctl asterisk ===\n'
    journalctl --no-pager --lines=120 -u asterisk 2>&1 || true
    printf '=== asterisk runtime ===\n'
    ls -l /run/asterisk /var/run/asterisk 2>&1 || true
    ss -ltnp 2>/dev/null | grep -E ':(5038|5060|8088)\b' || true
} >/tmp/openqa-matupbx-asterisk.log 2>&1 || true
printf '__OA_MATUPBX_FORMAT__uid=%s;provisioned=%s;secrets=%s;secrets_mode=%s;login_file=%s;login_mode=%s;setup_bad=%s;manager_bad=%s;ari_bad=%s;odbc_bad=%s;odbcini_bad=%s;odbc_driver=%s;admin=%s;grant=%s;global=%s;active=%s;enabled=%s;ast20=%s;vm=%s;panel=%s;login=%s;loop=%s;fw=%s__\n' \
    "$uid" "$provisioned" "$secrets" "$secrets_mode" "$login_file" "$login_mode" \
    "$setup_bad" "$manager_bad" "$ari_bad" "$odbc_bad" "$odbcini_bad" "$odbc_driver" \
    "$admin" "$grant" "$global" "$active" "$enabled" "$ast20" "$vm" "$panel" "$login" "$loop" "$fw"
SHELL
    $probe =~ s/__OA_MATUPBX_FORMAT__/marker_format('__OA_MATUPBX__')/e;

    type_string "sudo -n bash -s <<'OA_MATUPBX_PROBE'\n$probe" . "OA_MATUPBX_PROBE\n";
    my $pattern = qr/__OA_MATUPBX__uid=(\d+);provisioned=(\d+);secrets=(\d+);secrets_mode=(\d+);login_file=(\d+);login_mode=(\d+);setup_bad=(\d+);manager_bad=(\d+);ari_bad=(\d+);odbc_bad=(\d+);odbcini_bad=(\d+);odbc_driver=(\d+);admin=(\d+);grant=(\d+);global=(\d+);active=(\d+);enabled=(\d+);ast20=(\d+);vm=(\d+);panel=(\d+);login=(\d+);loop=(\d+);fw=(\d+)__/;
    my $result = wait_serial $pattern, timeout => 180;
    select_console 'sut';
    for my $log (
        ['/tmp/openqa-matupbx-panel.log', 'matupbx-panel.log'],
        ['/tmp/openqa-matupbx-login.log', 'matupbx-login.log'],
        ['/tmp/openqa-matupbx-httpd.log', 'matupbx-httpd.log'],
        ['/tmp/openqa-matupbx-asterisk.log', 'matupbx-asterisk.log'],
    ) {
        eval { atspi->upload_guest_file($log->[0], $log->[1]) };
    }

    unless (defined $result) {
        die 'the MatuPBX smoke probe returned no result';
    }

    my ($uid, $provisioned, $secrets, $secrets_mode, $login_file, $login_mode,
        $setup_bad, $manager_bad, $ari_bad, $odbc_bad, $odbcini_bad,
        $odbc_driver, $admin, $grant, $global, $active, $enabled, $ast20,
        $vm, $panel, $login, $loop, $fw) = $result =~ $pattern;

    my @failures;
    my $check = sub {
        my ($ok, $message) = @_;
        push @failures, $message unless $ok;
    };
    $check->($uid == 0, 'the probe did not run as root');
    $check->($provisioned, 'first-boot provisioning marker is missing');
    $check->($secrets, 'per-installation secrets file is missing');
    $check->($secrets_mode, 'secrets file is not mode 600');
    $check->($login_file, 'first-login file is missing');
    $check->($login_mode, 'first-login file is not mode 600');
    $check->(!$setup_bad, 'setup.conf still contains CHANGEME');
    $check->(!$manager_bad, 'manager.conf still contains CHANGEME');
    $check->(!$ari_bad, 'ari.conf still contains CHANGEME');
    $check->(!$odbc_bad, 'res_odbc.conf still contains CHANGEME');
    $check->(!$odbcini_bad, '/etc/odbc.ini still contains CHANGEME');
    $check->($odbc_driver, '/etc/odbc.ini does not use the Arch ODBC driver');
    $check->($admin, 'admin password is not a bcrypt hash');
    $check->($grant, 'snep has no grant on its own schema');
    $check->(!$global, 'snep has a real global grant');
    $check->($active, 'one of the MatuPBX services is not active');
    $check->($enabled, 'one of the MatuPBX services is not enabled');
    $check->($ast20, 'Asterisk 20 is not running');
    $check->($vm, 'app_voicemail_odbc is not loaded');
    $check->($panel, 'the panel is not reachable on loopback');
    $check->($login, 'the admin login did not return a redirect');
    $check->($loop, 'AMI or ARI listens beyond loopback');
    $check->($fw, 'ufw is not active');

    die 'MatuPBX smoke test failed: ' . join(', ', @failures) if @failures;

    record_info 'MatuPBX',
      'provisioning, credentials, services, Asterisk ODBC, firewall and the admin login are healthy';
}

1;
