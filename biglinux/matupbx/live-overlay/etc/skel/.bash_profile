# MatuPBX lives on a terminal-only medium. On tty1, go straight to the
# installer; serial and other consoles keep a normal shell.
if [ -z "${MATUPBX_INSTALLER_STARTED:-}" ] \
    && [ -x /usr/bin/matupbx-install ] \
    && [ "$(tty 2>/dev/null)" = "/dev/tty1" ]; then
    export MATUPBX_INSTALLER_STARTED=1
    sudo /usr/bin/matupbx-install
fi
