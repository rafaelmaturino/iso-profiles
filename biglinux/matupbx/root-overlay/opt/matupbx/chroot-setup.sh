#!/bin/bash
# SPDX-License-Identifier: GPL-3.0-or-later
#
# MatuPBX rootfs setup — runs INSIDE the image chroot during the ISO build,
# invoked by build-iso.sh's mkiso_build_iso_cleanups hook (see that file for
# why the hook exists). Idempotent: the marker makes the second and third
# image (desktopfs/livefs) a no-op when they inherit this rootfs.
#
# What it does, in order:
#   1. installs the runtime stack (apache/php/mariadb) if missing
#   2. deploys the MatuPBX application from GitHub
#   3. builds mariadb-connector-odbc (not packaged for Arch)
#   4. builds Asterisk 20 LTS with ODBC voicemail storage
#   5. installs the SNEP/MatuPBX Asterisk configuration and sounds
#   6. bakes the database (schema + seed) so first boot needs no import
#   7. wires httpd, permissions and shared groups
#
# Per-installation secrets (DB, AMI, ARI, admin) are NOT created here: the
# image ships placeholders and /opt/matupbx/matupbx-provision.sh replaces them
# on first boot, so no two appliances share a credential.
set -euo pipefail

MARKER=/var/lib/matupbx-chroot-done
if [[ -f "$MARKER" ]]; then
    exit 0
fi

log() { echo "[MATUPBX] $*"; }
die() { echo "[MATUPBX] FATAL: $*" >&2; exit 1; }

# Robust download inside the build chroot: DNS/TLS can be flaky right after
# pacman, and a silent `wget -q` failure is impossible to diagnose. Prefer
# curl (follows GitHub 302 to codeload), fall back to wget, retry a few times.
fetch() {
    local url="$1" out="$2" i
    for i in 1 2 3 4 5; do
        log "download attempt $i: $url"
        if curl -fsSL --connect-timeout 20 --max-time 600 --retry 2 -o "$out" "$url"; then
            [[ -s "$out" ]] || { log "curl wrote empty file"; continue; }
            log "downloaded $(wc -c <"$out") bytes -> $out"
            return 0
        fi
        log "curl failed (exit $?)"
        if command -v wget >/dev/null 2>&1; then
            if wget -O "$out" "$url"; then
                [[ -s "$out" ]] || { log "wget wrote empty file"; continue; }
                log "downloaded via wget $(wc -c <"$out") bytes -> $out"
                return 0
            fi
            log "wget failed (exit $?)"
        fi
        # Show why: DNS? TLS? empty resolv.conf?
        log "diag: resolv.conf=$(cat /etc/resolv.conf 2>/dev/null | tr '\n' ' ')"
        log "diag: getent github.com -> $(getent hosts github.com 2>/dev/null | head -1)"
        sleep $((i * 2))
    done
    return 1
}

# Reject a download whose contents do not match the pinned digest. TLS alone
# only proves who answered, not that upstream still serves the reviewed bytes.
verify_sha256() {
    local file="$1" want="$2" got
    got=$(sha256sum "$file" | awk '{print $1}')
    if [[ "$got" != "$want" ]]; then
        echo "[MATUPBX] FATAL: sha256 mismatch for $file" >&2
        echo "  expected $want" >&2
        echo "  got      $got" >&2
        return 1
    fi
    log "sha256 ok: $(basename "$file")"
}

# Reviewed MatuPBX application commit. The commit hash is the integrity
# anchor: the checkout is verified against it, so a rewritten tarball or a
# moved branch cannot change what the image ships. Update only after the
# matching app commit is pushed (build fails loudly otherwise).
APP_REPO="${MATUPBX_REPO_URL:-https://github.com/rafaelmaturino/matupbx.git}"
APP_COMMIT="${MATUPBX_COMMIT:-6a2e838fa7e0606372cc89da5fa9b0997b4abda9}"
AST_VERSION="${MATUPBX_ASTERISK_VER:-20.22.0}"
AST_URL="https://downloads.asterisk.org/pub/telephony/asterisk/asterisk-${AST_VERSION}.tar.gz"
# sha256 of asterisk-20.22.0.tar.gz (upstream release tarballs are immutable).
AST_SHA256="${MATUPBX_ASTERISK_SHA256:-ca4a5cbfa0e8b4fa683ae6aa8302769244b6208f1cc466e6025f89457df418e5}"
ODBC_ODBC_VERSION="${MATUPBX_ODBC_ODBC_VER:-3.2.10}"
# Commit behind tag 3.2.10: the tag itself is mutable, the commit is not.
ODBC_ODBC_COMMIT="${MATUPBX_ODBC_COMMIT:-188eb199f0737c87a8f9e182a72470bd35767e0c}"

APP=/var/www/html/matupbx
DBDIR=$APP/install/database

# --- 0. mounts + network sanity for the chroot ------------------------------
# Without /proc, autoconf's config.status generation corrupts (stray
# `0a1,N` / `> ` lines) and some tools fail. Mount here and tear down
# before exit so manjaro-tools' rootfs clean never sees a live /proc.
MATUPBX_MOUNTED=0
if [[ ! -e /proc/self/uptime ]]; then
    log "mounting /proc /sys /dev /run in chroot"
    mkdir -p /proc /sys /dev /run
    mount -t proc proc /proc 2>/dev/null || true
    mount -t sysfs sysfs /sys 2>/dev/null || true
    mount -t devtmpfs devtmpfs /dev 2>/dev/null || mount -t devtmpfs none /dev 2>/dev/null || true
    mount -t tmpfs tmpfs /run 2>/dev/null || true
    MATUPBX_MOUNTED=1
fi
matupbx_umount_chroot() {
    if [[ "${MATUPBX_MOUNTED:-0}" = 1 ]]; then
        umount -l /run 2>/dev/null || true
        umount -l /dev 2>/dev/null || true
        umount -l /sys 2>/dev/null || true
        umount -l /proc 2>/dev/null || true
        MATUPBX_MOUNTED=0
    fi
}
trap matupbx_umount_chroot EXIT

# manjaro-tools usually bind-mounts resolv.conf; if it's missing/broken every
# HTTPS fetch dies instantly while pacman (mirrorlist) may still have worked.
if [[ ! -s /etc/resolv.conf ]] || ! grep -q nameserver /etc/resolv.conf 2>/dev/null; then
    log "fixing /etc/resolv.conf for chroot DNS"
    printf 'nameserver 1.1.1.1\nnameserver 8.8.8.8\n' > /etc/resolv.conf
fi

# pacman needs /etc/mtab to resolve mount points for free-space checks before
# committing a transaction. A symlink to /proc is wrong here: after chroot the
# host mount table still uses host paths, so /var/cache/pacman/pkg never
# matches ("could not determine cachedir mount point"). An empty file fails
# with "could not determine filesystem mount points". Write a synthetic
# single-entry mtab that treats the chroot root as one filesystem.
if [[ -L /etc/mtab || ! -e /etc/mtab ]] || ! grep -q ' / ' /etc/mtab 2>/dev/null; then
    log "writing synthetic /etc/mtab for pacman"
    rm -f /etc/mtab
    root_src=$(df -P / 2>/dev/null | awk 'NR==2{print $1}')
    root_fstype=$(stat -f -c %T / 2>/dev/null || echo rootfs)
    printf '%s / %s rw,relatime 0 0\n' "${root_src:-/dev/root}" "${root_fstype:-rootfs}" > /etc/mtab
fi

# --- 1. runtime packages ----------------------------------------------------
log "installing runtime packages"
pacman -S --noconfirm --needed \
    apache php-apache php-gd php-odbc unixodbc mariadb sox wget curl git ca-certificates

# MatuPBX uses AMI, not ARI. Removing uriparser before Asterisk configure keeps
# the newly built binary from linking it; ARI modules are disabled below. Save
# the library first: an older Asterisk carried by a lower image layer can still
# need it, and a file not owned by pacman survives the orphan cleanup.
uriparser_lib=$(find /usr/lib -maxdepth 1 -name 'liburiparser.so.1.*' -type f | head -1)
if [[ -n "$uriparser_lib" ]]; then
    cp -a "$uriparser_lib" /tmp/liburiparser.saved
fi
pacman -Rdd --noconfirm uriparser >/dev/null 2>&1 || true
rm -f /usr/lib/liburiparser.so* /usr/lib/pkgconfig/liburiparser.pc
ldconfig

# Arch's php.ini enables only curl and zip. The application needs PDO MySQL
# (Zend_Db) and mysqli (cidades/estados); without them the panel returns 500.
for extension in mysqli pdo_mysql; do
    grep -qE "^[[:space:]]*extension=${extension}(\.so)?[[:space:]]*$" /etc/php/php.ini \
        || echo "extension=${extension}" >> /etc/php/php.ini
done
php -m | grep -qi '^mysqli$' || die "PHP mysqli extension is not enabled"
php -m | grep -qi '^pdo_mysql$' || die "PHP pdo_mysql extension is not enabled"

# --- 2. deploy the application ---------------------------------------------
log "deploying MatuPBX application at commit $APP_COMMIT"
mkdir -p /var/www/html
rm -rf /tmp/matupbx-app "$APP"
git clone --quiet --no-checkout "$APP_REPO" /tmp/matupbx-app \
    || die "cannot clone MatuPBX repository"
git -C /tmp/matupbx-app checkout --quiet "$APP_COMMIT" \
    || die "cannot check out MatuPBX commit $APP_COMMIT"
head=$(git -C /tmp/matupbx-app rev-parse HEAD)
[[ "$head" = "$APP_COMMIT" ]] \
    || die "MatuPBX checkout is $head, expected $APP_COMMIT"
rm -rf /tmp/matupbx-app/.git
mv /tmp/matupbx-app "$APP"

mkdir -p /var/log/matupbx
touch /var/log/matupbx/ui.log /var/log/matupbx/agi.log
ln -sfn /var/log/matupbx "$APP/logs"
chmod +x "$APP"/agi/* 2>/dev/null || true

# --- 3. build tools (removed again at the end) ------------------------------
log "installing build dependencies"
pacman -S --noconfirm --needed \
    base-devel cmake \
    mariadb-connector-c libltdl \
    jansson libedit ncurses sqlite libxml2 libxslt openssl \
    libogg libvorbis speex opus libsrtp

# --- 4. mariadb-connector-odbc ---------------------------------------------
# No mariadb/mysql ODBC driver ships in the Arch/Manjaro/BigLinux repos, and
# voicemail ODBC_STORAGE needs one. Build the official connector from source.
if [[ ! -e /usr/lib/libmariadbodbc.so ]]; then
    log "building mariadb-connector-odbc $ODBC_ODBC_VERSION"
    rm -rf /tmp/odbc-odbc
    # GitHub's source tarball omits git submodules (libmariadb, driver/cppmini);
    # cmake then dies with "No MariaDB Connector/C++ mini branch". Clone
    # recursively instead of downloading the archive.
    git clone --depth 1 --branch "$ODBC_ODBC_VERSION" --recurse-submodules \
        --shallow-submodules \
        https://github.com/mariadb-corporation/mariadb-connector-odbc.git \
        /tmp/odbc-odbc \
        || die "cannot clone mariadb-connector-odbc"
    odbc_head=$(git -C /tmp/odbc-odbc rev-parse HEAD)
    [[ "$odbc_head" = "$ODBC_ODBC_COMMIT" ]] \
        || die "mariadb-connector-odbc tag $ODBC_ODBC_VERSION points at $odbc_head, expected $ODBC_ODBC_COMMIT"
    cmake -S /tmp/odbc-odbc -B /tmp/odbc-odbc/build \
        -DCMAKE_BUILD_TYPE=Release -DCMAKE_INSTALL_PREFIX=/usr \
        >/tmp/odbc-cmake.log 2>&1 \
        || { tail -60 /tmp/odbc-cmake.log; die "odbc cmake configure failed"; }
    cmake --build /tmp/odbc-odbc/build -j"$(nproc)" \
        >/tmp/odbc-make.log 2>&1 \
        || { tail -60 /tmp/odbc-make.log; die "odbc cmake build failed"; }
    cmake --install /tmp/odbc-odbc/build \
        >/tmp/odbc-install.log 2>&1 \
        || { tail -60 /tmp/odbc-install.log; die "odbc cmake install failed"; }
    tail -30 /tmp/odbc-install.log
    ldconfig
    # Upstream installs the driver as libmaodbc.so (often under lib/mariadb/);
    # odbcinst.ini/odbc.ini expect /usr/lib/libmariadbodbc.so — link it there.
    so=$(find /usr/lib /usr/local/lib \( -name 'libmaodbc.so*' -o -name 'libmariadbodbc.so*' \) 2>/dev/null | head -1)
    if [[ -z "$so" ]]; then
        echo "--- odbc install log ---" >&2
        cat /tmp/odbc-install.log >&2 || true
        find /usr -name '*maodbc*' 2>/dev/null | head -30 >&2 || true
        die "maodbc/libmariadbodbc.so not found anywhere after install"
    fi
    log "linking $so -> /usr/lib/libmariadbodbc.so"
    ln -sfn "$so" /usr/lib/libmariadbodbc.so
    base=$(basename "$so")
    if [[ "$base" != libmariadbodbc.so && ! -e /usr/lib/libmaodbc.so ]]; then
        ln -sfn "$so" /usr/lib/libmaodbc.so
    fi
    ldconfig
    rm -rf /tmp/odbc-odbc
fi
[[ -e /usr/lib/libmariadbodbc.so ]] || die "libmariadbodbc.so missing after build"

# Strip autoconf config.status corruption seen only in this build chroot:
# stray `0a1,N` sed-append fragments and a bogus `> ` line prefix (breaks
# here-docs so cache assignments get executed as commands). Host build of
# the same tarball is clean. No process substitution: /dev/fd is broken here.
repair_config_status() {
    local f list=/tmp/cs-list.$$
    find /tmp/asterisk -name config.status -type f 2>/dev/null >"$list" || true
    while read -r f; do
        [[ -n "$f" && -f "$f" ]] || continue
        if ! bash -n "$f" 2>/dev/null || grep -qE '^0a[0-9]|^> ' "$f" 2>/dev/null; then
            log "repairing $f"
            sed -i -E \
                -e '/^0a[0-9]+(,[0-9]+)?$/d' \
                -e '/^[[:space:]]*>[[:space:]]*$/d' \
                -e 's/^> //' \
                "$f"
            bash -n "$f" || { sed -n '590,640p' "$f" >&2; die "still corrupt: $f"; }
        fi
    done <"$list"
    rm -f "$list"
}

# --- 5. Asterisk ------------------------------------------------------------
if [[ ! -x /usr/sbin/asterisk ]]; then
    log "building Asterisk $AST_VERSION"
    rm -rf /tmp/asterisk
    mkdir -p /tmp/asterisk
    fetch "$AST_URL" /tmp/asterisk.tar.gz || die "cannot download Asterisk tarball"
    verify_sha256 /tmp/asterisk.tar.gz "$AST_SHA256" || die "Asterisk tarball rejected"
    tar -xzf /tmp/asterisk.tar.gz -C /tmp/asterisk --strip-components=1
    cd /tmp/asterisk
    # chan_sip only (SNEP); bundled pjproject is for res_pjsip.
    # Shipped configure writes a corrupt config.status in this chroot
    # (`0a1,540`, literal `_ASBOX`). Host build of the same tarball is fine —
    # the chroot env (locale/shell opts/PATH) poisons generation. Run under
    # env -i with a minimal, explicit environment.
    export LANG=C LC_ALL=C
    export CONFIG_SHELL=/bin/bash SHELL=/bin/bash
    set +e
    set +u
    set +o pipefail

    # Keep a pristine copy of the shipped configure before any autoreconf.
    cp -a configure configure.shipped 2>/dev/null || true

    if [[ -f configure.ac ]]; then
        log "trying system autoconf on configure.ac"
        if autoconf >/tmp/asterisk-autoconf.log 2>&1; then
            log "autoconf regenerated configure"
        else
            log "autoconf failed; restoring shipped configure"
            tail -30 /tmp/asterisk-autoconf.log || true
            if [[ -f configure.shipped ]]; then
                mv -f configure.shipped configure
            fi
        fi
    fi

    log "running configure under env -i"
    set +e
    env -i \
        PATH=/usr/sbin:/usr/bin:/sbin:/bin \
        HOME=/tmp \
        TERM=dumb \
        LANG=C LC_ALL=C \
        CONFIG_SHELL=/bin/bash \
        SHELL=/bin/bash \
        CFLAGS='-O2 -pipe -march=x86-64 -mtune=generic' \
        CXXFLAGS='-O2 -pipe -march=x86-64 -mtune=generic' \
        /bin/bash ./configure --with-odbc --with-pjproject=no \
        >/tmp/asterisk-configure.log 2>&1
    conf_rc=$?
    set -euo pipefail

    if [[ -f config.status ]]; then
        if ! bash -n config.status 2>/dev/null; then
            log "repairing corrupt config.status (conf_rc=$conf_rc)"
            repair_config_status
            bash -n config.status \
                || { sed -n '520,580p' config.status >&2; die "config.status still corrupt after repair"; }
            log "config.status repaired"
        fi
        /bin/bash config.status >/tmp/asterisk-config-status.log 2>&1 \
            || { tail -40 /tmp/asterisk-config-status.log; die "config.status execution failed"; }
    else
        tail -60 /tmp/asterisk-configure.log
        die "asterisk configure failed (no config.status, rc=$conf_rc)"
    fi
    if [[ ! -f makeopts ]]; then
        tail -60 /tmp/asterisk-configure.log
        die "asterisk configure did not produce makeopts (rc=$conf_rc)"
    fi
    # The runner CPU may have AVX-512 that the QEMU guest does not; never ship
    # an Asterisk built for the build host's -march=native.
    export CFLAGS='-O2 -pipe -march=x86-64 -mtune=generic'
    export CXXFLAGS="$CFLAGS"

    # menuselect ships its own configure; it also writes a corrupt
    # config.status in this chroot. Pre-run it with repair so the
    # menuselect/makeopts rule finds a fresh file and skips re-configure.
    if [[ -x menuselect/configure ]]; then
        log "pre-configuring menuselect"
        (
            cd menuselect
            set +e
            env -i \
                PATH=/usr/sbin:/usr/bin:/sbin:/bin \
                HOME=/tmp TERM=dumb LANG=C LC_ALL=C \
                CONFIG_SHELL=/bin/bash SHELL=/bin/bash \
                /bin/bash ./configure >/tmp/asterisk-menuselect-conf.log 2>&1
            true
        )
        repair_config_status
        # config.status must run with CWD=menuselect so it finds autoconfig.h.in
        if [[ -f menuselect/config.status ]]; then
            (
                cd menuselect
                /bin/bash ./config.status >/tmp/asterisk-menuselect-cs.log 2>&1
            ) || { tail -40 /tmp/asterisk-menuselect-cs.log; die "menuselect config.status failed"; }
        fi
        [[ -f menuselect/makeopts || -f menuselect.makeopts ]] \
            || die "menuselect makeopts missing after pre-configure"
        log "menuselect pre-configured"
    fi

    # Build menuselect binary + menuselect-tree + menuselect.makeopts.
    # menuselect/config.status is already repaired above, so this should
    # not re-enter the broken configure path.
    make menuselect.makeopts >/tmp/asterisk-menuselect-opts.log 2>&1 \
        || { tail -60 /tmp/asterisk-menuselect-opts.log; die "make menuselect.makeopts failed"; }
    [[ -f menuselect-tree ]] || die "menuselect-tree missing"
    [[ -x menuselect/menuselect ]] || die "menuselect binary missing"

    # BUILD_NATIVE is default-enabled by Asterisk's menuselect, and
    # Makefile.rules appends -march=native *after* CONFIG_CFLAGS. That silently
    # overrides the -march=x86-64 above, so a runner with AVX ships a binary
    # the QEMU guest cannot execute (SIGILL in the installed system).
    menuselect/menuselect --disable BUILD_NATIVE menuselect.makeopts \
        || die "menuselect --disable BUILD_NATIVE failed"
    if sed -n 's/^MENUSELECT_CFLAGS=//p' menuselect.makeopts \
        | tr ' ' '\n' | grep -qx BUILD_NATIVE; then
        die "BUILD_NATIVE is still enabled in menuselect.makeopts"
    fi

    # SNEP stores voicemail in MySQL through ODBC (see voicemail.conf).
    # Asterisk 20 ships ODBC voicemail as the separate module app_voicemail_odbc
    # (the old ODBC_STORAGE build-option no longer exists in the real tree).
    menuselect/menuselect --enable app_voicemail_odbc menuselect.makeopts \
        || die "menuselect --enable app_voicemail_odbc failed"
    # ARI/Stasis need liburiparser; MatuPBX disables ARI and uses AMI instead.
    for module in res_ari res_ari_events res_ari_mailboxes res_ari_model \
        res_ari_recordings res_ari_sounds res_stasis res_stasis_device_state \
        res_stasis_playback res_stasis_recording res_stasis_snoop \
        res_stasis_test res_http_websocket; do
        # Module names vary between Asterisk releases; an absent one is not
        # an error, the configure step already dropped it with liburiparser.
        menuselect/menuselect --disable "$module" menuselect.makeopts || true
    done
    # Do not override CFLAGS on the make command line. Asterisk's Makefile
    # appends per-target include paths (menuselect needs -I/usr/include/libxml2
    # from LIBXML2_INCLUDE), and a command-line CFLAGS wins over those appends.
    # The generic flags are already in makeopts from configure, and BUILD_NATIVE
    # is disabled above, so no -march=native can leak back in.
    make -j"$(nproc)" >/tmp/asterisk-make.log 2>&1 \
        || { tail -60 /tmp/asterisk-make.log; die "asterisk make failed"; }
    make install >/tmp/asterisk-install.log 2>&1 \
        || { tail -40 /tmp/asterisk-install.log; die "asterisk make install failed"; }
    # systemd unit from the source tree (no `make config`: sysv-only).
    if [[ -f contrib/systemd/asterisk.service ]]; then
        install -Dm644 contrib/systemd/asterisk.service /etc/systemd/system/asterisk.service
        # /var/run is a tmpfs on Arch and the packaged unit ships this line
        # commented out. Without it Asterisk cannot create the control socket,
        # so `asterisk -rx`, AMI and the module checks all fail.
        sed -i 's/^#RuntimeDirectory=asterisk/RuntimeDirectory=asterisk/' \
            /etc/systemd/system/asterisk.service
        grep -q '^RuntimeDirectory=asterisk' /etc/systemd/system/asterisk.service || \
            sed -i '/^\[Service\]/a RuntimeDirectory=asterisk' \
                /etc/systemd/system/asterisk.service
    fi
    rm -rf /tmp/asterisk /tmp/asterisk.tar.gz
fi
[[ -x /usr/sbin/asterisk ]] || die "asterisk binary missing after build"
missing_libs=$(ldd /usr/sbin/asterisk 2>/dev/null | awk '/not found/{print $1}' | sort -u) || true
[[ -z "$missing_libs" ]] || die "Asterisk has missing shared libraries: $missing_libs"
/usr/sbin/asterisk -V >/dev/null 2>&1 || die "Asterisk cannot start (missing runtime dependency?)"
# AVX is selected by the VEX/EVEX encoding prefix, but raw byte matching is
# unreliable: code sections contain jump tables and literal data whose bytes
# can start with c4/c5/62. Look only at instructions objdump actually decoded,
# where AVX/AVX-512 mnemonics start with "v". Exclude the handful of non-AVX
# VMX/segment instructions that also start with v.
avx_scan() {
    local bin=$1 bad
    objdump -d "$bin" >/dev/null 2>&1 || die "cannot disassemble $bin"
    bad=$(objdump -d "$bin" 2>/dev/null | awk -F'\t' '
        NF >= 3 {
            m = $3
            sub(/^[[:space:]]+/, "", m)
            split(m, f, /[[:space:]]+/)
            mn = f[1]
            if (mn ~ /^v/ && mn !~ /^(verr|verw|vmcall|vmlaunch|vmresume|vmxoff|vmxon|vmread|vmwrite|vmptrld|vmptrst|vmclear|vmfunc|vmmcall|vmload|vmsave|invlpga)$/) {
                print $0
                exit 1
            }
        }') || true
    if [[ -n "$bad" ]]; then
        printf '%s\n' "$bad" >&2
        die "$bin contains AVX/AVX-512 instructions unavailable in the guest"
    fi
}
avx_scan /usr/sbin/asterisk
for module in /usr/lib/asterisk/modules/*.so; do
    [[ -e "$module" ]] || continue
    avx_scan "$module"
done
if [[ -f /tmp/liburiparser.saved && -n "${uriparser_lib:-}" ]]; then
    uriparser_name=$(basename "$uriparser_lib")
    install -Dm755 /tmp/liburiparser.saved "/usr/lib/$uriparser_name"
    ln -sfn "$uriparser_name" /usr/lib/liburiparser.so.1
    ldconfig
    rm -f /tmp/liburiparser.saved
fi

# Runtime user for the systemd unit. The group must exist before useradd -g,
# otherwise the first attempt fails and the fallback creates the group anyway.
getent group asterisk >/dev/null || groupadd -r asterisk
id -u asterisk >/dev/null 2>&1 || \
    useradd -r -M -s /usr/bin/nologin -d /var/lib/asterisk -g asterisk asterisk

# --- 6. SNEP/MatuPBX Asterisk configuration + sounds ------------------------
log "installing MatuPBX Asterisk configuration"
rm -rf /etc/asterisk
cp -a "$APP/install/etc/asterisk" /etc/asterisk
# /etc/odbc.ini and /etc/odbcinst.ini come from the edition overlay: the copies
# shipped inside the app still carry Debian paths
# (Driver=/usr/lib/odbc/libmyodbc.so), and copying them over the overlay broke
# voicemail ODBC (res_odbc dsn => MySQL-snep) with "Data source name not found".
# Never copy $APP/install/etc/odbc.ini here.
[[ -f /etc/odbc.ini ]] || die "overlay /etc/odbc.ini missing (see sources/editions/matupbx/overlays/root/etc/odbc.ini)"
[[ -f /etc/odbcinst.ini ]] || die "overlay /etc/odbcinst.ini missing"
grep -q 'libmariadbodbc.so' /etc/odbc.ini \
    || die "/etc/odbc.ini does not point at the Arch driver /usr/lib/libmariadbodbc.so"
[[ -e /usr/lib/libmariadbodbc.so ]] || die "ODBC driver missing at /usr/lib/libmariadbodbc.so"

log "installing sounds"
for lang in en es pt_BR; do
    mkdir -p "/var/lib/asterisk/sounds/$lang"
done
tar -xzf "$APP/install/sounds/asterisk-core-sounds-en-wav-current.tar.gz" -C /var/lib/asterisk/sounds/en
tar -xzf "$APP/install/sounds/asterisk-extra-sounds-en-wav-current.tar.gz" -C /var/lib/asterisk/sounds/en
tar -xzf "$APP/install/sounds/asterisk-core-sounds-es-wav-current.tar.gz" -C /var/lib/asterisk/sounds/es
tar -xzf "$APP/install/sounds/asterisk-core-sounds-pt_BR-wav.tgz" -C /var/lib/asterisk/sounds/pt_BR
mkdir -p /var/lib/asterisk/moh/tmp /var/lib/asterisk/moh/backup

# Symlinks the SNEP install guide defines.
mkdir -p "$APP/sounds"
ln -sfn /var/lib/asterisk/moh "$APP/sounds/moh"
ln -sfn /var/lib/asterisk/sounds/pt_BR "$APP/sounds/pt_BR"
ln -sfn /var/www/html/matupbx/agi /var/lib/asterisk/agi-bin/snep
mkdir -p /var/spool/asterisk
ln -sfn /var/www/html/matupbx/arquivos /var/spool/asterisk/monitor

# --- 7. users and permissions ------------------------------------------------
# http (the web app) and asterisk share the recordings/sounds/config trees:
# the web UI writes Asterisk configs and sounds, Asterisk writes recordings.
id -u http >/dev/null 2>&1 || useradd -r -M -s /usr/bin/nologin http
usermod -aG asterisk http

# Application code stays owned by root and is only group-readable: the web
# server must not be able to rewrite its own PHP, or any file-write bug turns
# into persistent code execution. `asterisk` is the shared group because the
# AGI scripts run as asterisk while the UI runs as http (http is a member).
chown -R root:asterisk "$APP"
chmod -R u+rwX,g+rX,g-w,o-rwx "$APP"
chown -R http:http /var/log/matupbx
chown -R asterisk:asterisk /var/lib/asterisk /var/spool/asterisk /etc/asterisk
chmod -R g+rwX /var/lib/asterisk /var/spool/asterisk /etc/asterisk
# AMI, ARI, ODBC and DSN credentials live in these files: group (asterisk,
# which owns http) keeps read access, everyone else loses all access.
chmod -R o-rwx /etc/asterisk
chown root:asterisk /etc/odbc.ini /etc/odbcinst.ini 2>/dev/null || true
chmod 0640 /etc/odbc.ini /etc/odbcinst.ini 2>/dev/null || true
# Writable paths, and only these:
#   arquivos/        recordings and uploaded sounds (http writes, asterisk
#                    writes through the /var/spool/asterisk/monitor symlink)
#   includes/setup.conf  rewritten by the parameters screen
mkdir -p "$APP/arquivos"
chown http:asterisk "$APP/arquivos"
chmod 2775 "$APP/arquivos"
chown root:asterisk "$APP/includes/setup.conf"
chmod 0660 "$APP/includes/setup.conf"

# --- 8. bake the database ---------------------------------------------------
log "initializing MariaDB and importing schema"
if [[ ! -d /var/lib/mysql/mysql ]]; then
    # unix_socket auth: root has no password to leak, only the local root
    # user can administer MariaDB (the old --auth-root-authentication-method
    # =normal left root@localhost with an empty password).
    mariadb-install-db --user=mysql --datadir=/var/lib/mysql \
        --auth-root-authentication-method=socket >/var/log/matupbx/mysql-install.log 2>&1 \
        || die "mariadb-install-db failed"
fi
mkdir -p /run/mysqld
chown mysql:mysql /run/mysqld
# MariaDB 13 defaults to STRICT mode; SNEP's 2017 schema omits columns
# like `users.dashboard` without defaults (ERROR 1364). Import non-strict.
mariadbd --user=mysql --datadir=/var/lib/mysql --skip-networking \
    --sql-mode= \
    --socket=/run/mysqld/mysqld.sock --pid-file=/run/mysqld/mysqld.pid \
    >/var/log/matupbx/mariadb-build.log 2>&1 &
MYSQL_PID=$!
for _ in $(seq 1 60); do
    mysqladmin --socket=/run/mysqld/mysqld.sock ping >/dev/null 2>&1 && break
    sleep 1
done
mysqladmin --socket=/run/mysqld/mysqld.sock ping >/dev/null 2>&1 \
    || die "mariadbd did not come up (see /var/log/matupbx/mariadb-build.log)"

# Non-strict for the legacy SNEP schema (missing defaults on newer MariaDB).
mysql --socket=/run/mysqld/mysqld.sock -e "SET GLOBAL sql_mode='';"

mysql --socket=/run/mysqld/mysqld.sock < "$DBDIR/database.sql"
mysql --socket=/run/mysqld/mysqld.sock snep < "$DBDIR/schema.sql"
mysql --socket=/run/mysqld/mysqld.sock snep < "$DBDIR/system_data.sql"
mysql --socket=/run/mysqld/mysqld.sock snep < "$DBDIR/core-cnl.sql"
if [[ -f $APP/modules/billing/install/schema.sql ]]; then
    mysql --socket=/run/mysqld/mysqld.sock snep < "$APP/modules/billing/install/schema.sql"
fi
if [[ -f $APP/modules/loguser/install/schema.sql ]]; then
    mysql --socket=/run/mysqld/mysqld.sock snep < "$APP/modules/loguser/install/schema.sql"
fi
# The legacy SNEP seed grants ALL ON *.* WITH GRANT OPTION to the application
# account. Reduce it to its own schema here so images baked from an older app
# commit are not shipped with a database superuser. matupbx-provision.sh
# re-applies the same grant with the per-installation password on first boot.
mysql --socket=/run/mysqld/mysqld.sock <<'SQL' || die "cannot reduce snep grants"
REVOKE ALL PRIVILEGES, GRANT OPTION FROM 'snep'@'localhost';
GRANT SELECT, INSERT, UPDATE, DELETE, CREATE, DROP, INDEX, ALTER, CREATE TEMPORARY TABLES,
      LOCK TABLES, EXECUTE, CREATE VIEW, SHOW VIEW, CREATE ROUTINE, ALTER ROUTINE,
      REFERENCES ON `snep`.* TO 'snep'@'localhost';
FLUSH PRIVILEGES;
SQL

mysqladmin --socket=/run/mysqld/mysqld.sock shutdown
wait "$MYSQL_PID" 2>/dev/null || true

# --- 9. httpd ----------------------------------------------------------------
log "configuring Apache"
# libphp is not thread-safe: the package's libphp.so only works with the
# prefork MPM, and the stock Arch config enables event.
sed -i -E 's|^([[:space:]]*)LoadModule mpm_event_module|#\1LoadModule mpm_event_module|' \
    /etc/httpd/conf/httpd.conf
sed -i -E 's|^[[:space:]]*#[[:space:]]*LoadModule mpm_prefork_module|LoadModule mpm_prefork_module|' \
    /etc/httpd/conf/httpd.conf
if ! grep -qE '^[[:space:]]*LoadModule mpm_prefork_module' /etc/httpd/conf/httpd.conf; then
    echo 'LoadModule mpm_prefork_module modules/mod_mpm_prefork.so' >> /etc/httpd/conf/httpd.conf
fi

# php-apache ships the handler file but not the module load. Both, and the
# include of matupbx.conf's php_value directives, must come after the module.
grep -qE '^[[:space:]]*LoadModule php_module' /etc/httpd/conf/httpd.conf || \
    echo 'LoadModule php_module modules/libphp.so' >> /etc/httpd/conf/httpd.conf
grep -qE '^[[:space:]]*AddHandler php-script' /etc/httpd/conf/httpd.conf || \
    echo 'AddHandler php-script .php' >> /etc/httpd/conf/httpd.conf
if [[ -f /etc/httpd/conf/extra/php_module.conf ]]; then
    grep -qE '^[[:space:]]*Include conf/extra/php_module.conf' /etc/httpd/conf/httpd.conf || \
        echo 'Include conf/extra/php_module.conf' >> /etc/httpd/conf/httpd.conf
else
    {
        echo '<FilesMatch "\.php$">'
        echo '    SetHandler application/x-httpd-php'
        echo '</FilesMatch>'
    } >> /etc/httpd/conf/httpd.conf
fi
if ! grep -q 'Include conf/matupbx.conf' /etc/httpd/conf/httpd.conf; then
    echo 'Include conf/matupbx.conf' >> /etc/httpd/conf/httpd.conf
fi
if ! /usr/bin/httpd -t >/tmp/matupbx-httpd-test.log 2>&1; then
    cat /tmp/matupbx-httpd-test.log >&2
    die 'Apache configuration test failed'
fi

# Identity for the installed system (calamares may still override it).
echo matupbx > /etc/hostname

# The provisioning unit runs with ProtectSystem=full and only gets write
# access through ReadWritePaths=; the directory has to exist before boot.
install -d -m 0700 /etc/matupbx

# First-boot units ship in the overlay; fail the build if they are missing
# instead of producing an image with placeholder credentials.
for unit in matupbx-provision.service matupbx-init.service; do
    [[ -f /etc/systemd/system/$unit ]] || die "overlay unit $unit missing"
done
[[ -x /opt/matupbx/matupbx-provision.sh ]] || chmod 0755 /opt/matupbx/matupbx-provision.sh
[[ -x /opt/matupbx/matupbx-db-init.sh ]] || chmod 0755 /opt/matupbx/matupbx-db-init.sh

# enable_systemd in profile.conf runs before this hook installs Apache,
# MariaDB and Asterisk, so those units did not exist then and were silently
# skipped. Enable the runtime stack after installing it.
for unit in httpd mariadb asterisk matupbx-provision matupbx-init; do
    systemctl enable "$unit" >/dev/null 2>&1 || die "cannot enable $unit"
done

# --- 10. drop build-only tools ---------------------------------------------
# Nothing runtime links against gcc/cmake; -Rdd skips dependency checks so a
# shared library some runtime package happens to need is never pulled out.
log "removing build-only tools"
pacman -Rdd --noconfirm gcc make cmake autoconf automake m4 patch pkgconf \
    >/dev/null 2>&1 || true

touch "$MARKER"
log "done"
