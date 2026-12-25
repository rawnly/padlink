#!/usr/bin/env python3
"""Exercise notarize.sh in a temporary release tree without Apple service calls."""

import plistlib
import subprocess
import tempfile
import unittest
from pathlib import Path

PACKAGE = Path(__file__).resolve().parents[1]
SIGNATURE = """CodeDirectory v=20500 size=8192 flags=0x10000(runtime) hashes=64+7
Authority=Developer ID Application: Example (TESTTEAM)
Timestamp=Jan 1, 2026
"""

STUB = r'''#!/bin/bash
set -eu
cmd=${0##*/}
echo "$cmd $*" >> calls
case "$cmd $1" in
    'codesign --verify') [[ ${FAIL:-} != signature ]] ;;
    'codesign -dv') echo "$SIGNATURE" >&2 ;;
    'codesign -d') cat signed.plist ;;
    'ditto -c')
        [[ "$*" == '-c -k --sequesterRsrc --keepParent Build/release/PadLink.app '* ]] || exit 1
        if [[ -f ticket ]]; then echo stapled; else echo unstapled; fi > "$6" ;;
    'xcrun notarytool')
        [[ $2 == submit && $(cat "$3") == unstapled && $4 == --keychain-profile ]] || exit 1
        [[ $5 == 'test profile' && $6 == --wait && $7 == --output-format && $8 == json ]] || exit 1
        echo "${RESULT:-}"
        [[ ${FAIL:-} != submit ]] ;;
    'xcrun stapler')
        [[ $3 == Build/release/PadLink.app && ${FAIL:-} != "$2" ]] || exit 1
        case "$2" in
            staple) echo stapled > ticket ;;
            validate) [[ -f ticket ]] ;;
            *) exit 1 ;;
        esac ;;
    'spctl --assess') [[ $* == '--assess --type execute --verbose=2 Build/release/PadLink.app' && ${FAIL:-} != assess ]] ;;
    *) exit 1 ;;
esac
'''


class NotarizeTests(unittest.TestCase):
    def setUp(self):
        temp = tempfile.TemporaryDirectory(prefix="padlink-notary.")
        self.addCleanup(temp.cleanup)
        self.root = Path(temp.name)
        self.release = self.root / "Build/release"
        contents = self.release / "PadLink.app/Contents"
        contents.mkdir(parents=True)
        self.profile = contents / "embedded.provisionprofile"
        self.profile.write_text("fixture")
        self.archive = self.release / "PadLink.zip"
        self.ticket = self.root / "ticket"
        self.signed = self.root / "signed.plist"
        self.signed.write_bytes((PACKAGE / "PadLink.entitlements").read_bytes())
        for tool in ("codesign", "ditto", "xcrun", "spctl"):
            stub = self.root / tool
            stub.write_text(STUB)
            stub.chmod(0o755)

    def invoke(self, mode="submit", success=False, **overrides):
        env = {"PATH": f"{self.root}:/usr/bin:/bin", "SIGNATURE": SIGNATURE,
               "RESULT": '{"status":"Accepted"}'}
        if mode == "submit":
            env["PADLINK_NOTARY_PROFILE"] = "test profile"
        log = self.root / "calls"
        log.write_text("")
        result = subprocess.run(
            ["/bin/bash", str(PACKAGE / "notarize.sh"), mode], cwd=self.root,
            env={**env, **overrides}, capture_output=True, text=True,
        )
        self.assertEqual(result.returncode == 0, success, result.stdout + result.stderr)
        self.assertFalse(list(self.release.glob(".notarize.*")))
        return log.read_text()

    def test_submit_distributes_only_the_validated_stapled_app(self):
        calls = self.invoke(success=True)
        self.assertIn("codesign --verify --deep --strict", calls)
        self.assertEqual([line.split()[0] for line in calls.splitlines()],
                         ["codesign"] * 3 + ["ditto", "xcrun", "xcrun", "xcrun", "spctl", "ditto"])
        self.assertEqual(self.archive.read_text(), "stapled\n")

    def test_verify_requires_ticket_but_no_credentials_or_upload(self):
        self.invoke("verify")
        self.ticket.touch()
        calls = self.invoke("verify", success=True)
        self.assertIn("xcrun stapler validate", calls)
        self.assertIn("spctl --assess", calls)
        for action in ("notarytool", "stapler staple", "ditto"):
            self.assertNotIn(action, calls)
        self.assertFalse(self.archive.exists())

    def test_missing_inputs_stop_before_upload(self):
        self.assertEqual(self.invoke("invalid"), "")
        self.assertEqual(self.invoke(PADLINK_NOTARY_PROFILE=""), "")
        self.profile.unlink()
        self.assertEqual(self.invoke(), "")

    def test_rejects_bad_signatures_before_archiving(self):
        self.assertNotIn("ditto", self.invoke(FAIL="signature"))
        for field in ("Authority=", "Developer ID Application", "runtime", "Timestamp="):
            with self.subTest(field=field):
                calls = self.invoke(SIGNATURE=SIGNATURE.replace(field, "Apple Development"))
                self.assertNotIn("ditto", calls)

    def test_checks_the_signed_entitlements(self):
        signed = plistlib.loads(self.signed.read_bytes())
        for key in signed:
            with self.subTest(key=key):
                self.signed.write_bytes(plistlib.dumps({**signed, key: False}))
                self.assertNotIn("ditto", self.invoke())
        self.signed.write_bytes(plistlib.dumps({**signed, "com.apple.security.get-task-allow": True}))
        self.assertNotIn("ditto", self.invoke())

    def test_requires_successful_submission_and_exact_accepted_status(self):
        for result in ('{"status":"Invalid","message":"Accepted"}', '{}', 'not json'):
            with self.subTest(result=result):
                calls = self.invoke(RESULT=result)
                self.assertIn("notarytool submit", calls)
                self.assertNotIn("stapler", calls)
        self.assertNotIn("stapler", self.invoke(FAIL="submit"))
        self.assertFalse(self.archive.exists())

    def test_staple_validation_and_gatekeeper_failures_stop_distribution(self):
        for step in ("staple", "validate", "assess"):
            with self.subTest(step=step):
                self.ticket.unlink(missing_ok=True)
                calls = self.invoke(FAIL=step)
                self.assertEqual(calls.count("ditto"), 1)
                self.assertFalse(self.archive.exists())


if __name__ == "__main__":
    unittest.main()
