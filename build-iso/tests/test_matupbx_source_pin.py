"""The MatuPBX edition must fetch a pinned application build.

The app is deployed with git so the checkout can be verified: a tarball URL
from a branch (or a moving tag) is not reproducible, and `curl | tar` was the
previous behaviour.
"""
from pathlib import Path
import re


ROOT = Path(__file__).resolve().parents[2]
CANONICAL_SETUP_SCRIPT = ROOT / "sources/editions/matupbx/overlays/root/opt/matupbx/chroot-setup.sh"
GENERATED_SETUP_SCRIPT = ROOT / "biglinux/matupbx/root-overlay/opt/matupbx/chroot-setup.sh"
SCRIPTS = (CANONICAL_SETUP_SCRIPT, GENERATED_SETUP_SCRIPT)


def _read(script):
    return script.read_text(encoding="utf-8")


def _default(script, variable):
    match = re.search(
        rf'^{variable}="\$\{{[A-Z0-9_]+:-([^}}]+)\}}"$',
        _read(script),
        re.MULTILINE,
    )
    assert match, f"{script} must define an overridable default for {variable}"
    return match.group(1)


def test_app_commit_pin_is_immutable():
    pins = [_default(script, "APP_COMMIT") for script in SCRIPTS]

    for script, pin in zip(SCRIPTS, pins):
        assert re.fullmatch(r"[0-9a-f]{40}", pin), (
            f"{script} must pin a 40-character commit, not a branch or moving tag"
        )

    assert pins[0] == pins[1], "canonical and generated overlays must use the same app commit"


def test_app_repository_is_fetched_with_git_and_verified():
    for script in SCRIPTS:
        text = _read(script)

        assert re.search(r'^APP_REPO="\$\{MATUPBX_REPO_URL:-https://', text, re.MULTILINE), (
            f"{script} must fetch the application over https"
        )
        assert "git clone" in text, f"{script} must clone the application"
        assert "git -C \"$APP\" rev-parse HEAD" in text or "rev-parse HEAD" in text, (
            f"{script} must verify the checked out commit"
        )
        assert "/archive/" not in text, (
            f"{script} must not deploy from a mutable archive URL"
        )
        assert "/master.tar.gz" not in text and "/main.tar.gz" not in text


def test_asterisk_archive_is_checksum_verified():
    for script in SCRIPTS:
        text = _read(script)
        digest = _default(script, "AST_SHA256")

        assert re.fullmatch(r"[0-9a-f]{64}", digest), (
            f"{script} must pin a SHA-256 for the Asterisk tarball"
        )
        assert "sha256sum" in text and "verify_sha256" in text, (
            f"{script} must verify the Asterisk tarball"
        )


def test_odbc_connector_pins_a_commit():
    for script in SCRIPTS:
        commit = _default(script, "ODBC_ODBC_COMMIT")

        assert re.fullmatch(r"[0-9a-f]{40}", commit), (
            f"{script} must pin the connector by commit: the 3.2.10 tag is mutable"
        )
