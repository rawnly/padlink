#!/usr/bin/env python3
"""Independent packaging tests for macos/package/build.sh.

The UI lane's PadLinkApp is replaced with a tiny compiled Mach-O fixture so
these tests do not depend on macos/app being ready. The tests do build the real
macos/share binary through its Makefile and bundle the real libusb dylib.
"""

import os
import plistlib
import shutil
import stat
import subprocess
import tempfile
import unittest
from pathlib import Path

ROOT = Path(__file__).resolve().parents[3]
PKG_DIR = ROOT / "macos" / "package"
BUILD_SH = PKG_DIR / "build.sh"
INFO_PLIST = PKG_DIR / "Info.plist"
ENTITLEMENTS = PKG_DIR / "PadLink.entitlements"
DYLIB_REL = Path("Contents/Frameworks/libusb-1.0.0.dylib")
SHARE_REL = Path("Contents/MacOS/padlink-share")
APP_REL = Path("Contents/MacOS/PadLinkApp")
NEW_DEP = "@executable_path/../Frameworks/libusb-1.0.0.dylib"


def run_otool(args, binary):
    result = subprocess.run(["otool", *args, str(binary)], capture_output=True, text=True)
    if result.returncode != 0:
        raise AssertionError(f"otool {' '.join(args)} failed for {binary}: {result.stderr}")
    return result.stdout


def otool_l_dependencies(binary):
    lines = run_otool(["-L"], binary).splitlines()[1:]
    deps = []
    for line in lines:
        dep = line.strip().split(" (compatibility version", 1)[0]
        if dep:
            deps.append(dep)
    return deps


def otool_d_id(binary):
    lines = run_otool(["-D"], binary).splitlines()[1:]
    return [line.strip() for line in lines if line.strip()]


def otool_minos(binary):
    output = run_otool(["-l"], binary)
    lines = output.splitlines()
    for index, line in enumerate(lines):
        if "cmd LC_BUILD_VERSION" in line:
            for following in lines[index + 1:index + 8]:
                if following.strip().startswith("minos "):
                    return tuple(int(part) for part in following.split()[1].split("."))
        if "cmd LC_VERSION_MIN_MACOSX" in line:
            for following in lines[index + 1:index + 8]:
                if following.strip().startswith("version "):
                    return tuple(int(part) for part in following.split()[1].split("."))
    raise AssertionError(f"could not find minimum macOS version in {binary}")


class PackageTests(unittest.TestCase):
    @classmethod
    def setUpClass(cls):
        cls.fixture_dir = tempfile.TemporaryDirectory(prefix="padlink-pkg-fixture.")
        fixture_base = Path(cls.fixture_dir.name)
        source = fixture_base / "fixture.c"
        source.write_text('#include <stdio.h>\nint main(void) { puts("PadLinkApp fixture"); return 0; }\n')
        cls.fixture_app = fixture_base / "PadLinkApp"
        subprocess.run(
            ["cc", "-mmacosx-version-min=14.0", "-o", str(cls.fixture_app), str(source)],
            check=True,
            capture_output=True,
            text=True,
        )
        # A throwaway self-signed key just to produce CMS-shaped profile
        # fixtures; no real signing identity or user keychain is involved.
        cls.profile_key = fixture_base / "profile-key.pem"
        cls.profile_cert = fixture_base / "profile-cert.pem"
        subprocess.run(
            [
                "openssl",
                "req",
                "-x509",
                "-newkey",
                "rsa:2048",
                "-keyout",
                str(cls.profile_key),
                "-out",
                str(cls.profile_cert),
                "-days",
                "1",
                "-nodes",
                "-subj",
                "/CN=PadLink Packaging Test Profile",
            ],
            check=True,
            capture_output=True,
            text=True,
        )

    @classmethod
    def tearDownClass(cls):
        cls.fixture_dir.cleanup()

    def setUp(self):
        self.work_dir = tempfile.TemporaryDirectory(prefix="padlink-pkg-test.")
        self.work = Path(self.work_dir.name)
        self.output = self.work / "PadLink.app"

    def tearDown(self):
        self.work_dir.cleanup()

    def build_bundle(self, extra_args=(), expect_success=True):
        command = [
            "bash",
            str(BUILD_SH),
            "--app-binary",
            str(self.fixture_app),
            "--output",
            str(self.output),
            *extra_args,
        ]
        result = subprocess.run(command, capture_output=True, text=True)
        if expect_success:
            self.assertEqual(
                result.returncode,
                0,
                msg=f"build.sh failed\nstdout:\n{result.stdout}\nstderr:\n{result.stderr}",
            )
        return result

    def build_accessory(self, extra_args=(), expect_success=True, include_app_binary=True):
        command = ["bash", str(BUILD_SH), "--accessory"]
        if include_app_binary:
            command += ["--app-binary", str(self.fixture_app)]
        command += ["--output", str(self.output), *extra_args]
        result = subprocess.run(command, capture_output=True, text=True)
        if expect_success:
            self.assertEqual(
                result.returncode,
                0,
                msg=f"build.sh failed\nstdout:\n{result.stdout}\nstderr:\n{result.stderr}",
            )
        return result

    def assert_accessory_fails(self, extra_args, expected_error, include_app_binary=True):
        result = self.build_accessory(
            extra_args,
            expect_success=False,
            include_app_binary=include_app_binary,
        )
        self.assertNotEqual(
            result.returncode,
            0,
            msg=f"build.sh unexpectedly succeeded\nstdout:\n{result.stdout}\nstderr:\n{result.stderr}",
        )
        self.assertIn(expected_error, result.stderr)
        self.assertFalse(self.output.exists(), msg="failed build left an output bundle behind")

    def make_profile(
        self,
        name,
        grants_accessory=True,
        app_id="TESTTEAM123.com.padlink.macos",
    ):
        entitlements = {}
        if grants_accessory:
            entitlements["com.apple.developer.accessory-access.usb"] = True
        if app_id is not None:
            entitlements["com.apple.application-identifier"] = app_id
        plist_path = self.work / f"{name}.plist"
        with plist_path.open("wb") as handle:
            plistlib.dump(
                {"Name": f"PadLink test profile {name}", "Entitlements": entitlements},
                handle,
            )
        profile_path = self.work / f"{name}.mobileprovision"
        subprocess.run(
            [
                "openssl",
                "cms",
                "-sign",
                "-binary",
                "-nodetach",
                "-in",
                str(plist_path),
                "-signer",
                str(self.profile_cert),
                "-inkey",
                str(self.profile_key),
                "-outform",
                "DER",
                "-out",
                str(profile_path),
            ],
            check=True,
            capture_output=True,
            text=True,
        )
        return profile_path

    def make_swift_fixture(self, name="SwiftFixture"):
        package = self.work / name
        (package / "Sources" / "PadLinkApp").mkdir(parents=True)
        (package / "Package.swift").write_text(
            "// swift-tools-version: 5.9\n"
            "import PackageDescription\n"
            "let package = Package(\n"
            "    name: \"PadLinkAppFixture\",\n"
            "    platforms: [.macOS(.v14)],\n"
            "    products: [.executable(name: \"PadLinkApp\", targets: [\"PadLinkApp\"])],\n"
            "    targets: [.executableTarget(name: \"PadLinkApp\", path: \"Sources/PadLinkApp\")]\n"
            ")\n"
        )
        (package / "Sources/PadLinkApp/main.swift").write_text('print("PadLinkApp SwiftPM fixture")\n')
        return package

    def test_bundle_layout_info_plist_and_run(self):
        self.build_bundle()
        app = self.output
        required = [
            app / "Contents/Info.plist",
            app / APP_REL,
            app / SHARE_REL,
            app / DYLIB_REL,
            app / "Contents/Resources/licenses/libusb/COPYING",
            app / "Contents/Resources/licenses/libusb/AUTHORS",
            app / "Contents/Resources/licenses/libusb/NOTICE",
        ]
        for path in required:
            self.assertTrue(path.is_file(), msg=f"missing bundle file: {path}")
        for executable in (app / APP_REL, app / SHARE_REL, app / DYLIB_REL):
            mode = executable.stat().st_mode
            self.assertTrue(mode & stat.S_IXUSR, msg=f"not executable: {executable}")

        lint = subprocess.run(["plutil", "-lint", str(app / "Contents/Info.plist")], capture_output=True, text=True)
        self.assertEqual(lint.returncode, 0, msg=lint.stderr)

        with (app / "Contents/Info.plist").open("rb") as handle:
            plist = plistlib.load(handle)
        self.assertEqual(plist["CFBundleIdentifier"], "com.padlink.macos")
        self.assertEqual(plist["CFBundleExecutable"], "PadLinkApp")
        self.assertEqual(plist["CFBundlePackageType"], "APPL")
        self.assertEqual(plist["CFBundleName"], "PadLink")
        self.assertEqual(plist["CFBundleShortVersionString"], "0.2.0")
        self.assertEqual(plist["CFBundleVersion"], "2")
        self.assertTrue(plist["NSHighResolutionCapable"])
        minimum = tuple(int(part) for part in plist["LSMinimumSystemVersion"].split("."))
        self.assertGreaterEqual(minimum, (26, 0))
        for binary in (app / APP_REL, app / SHARE_REL, app / DYLIB_REL):
            self.assertLessEqual(otool_minos(binary), minimum, msg=f"{binary} needs a newer minimum than Info.plist")

        direct = subprocess.run([str(app / SHARE_REL), "list"], capture_output=True, text=True)
        self.assertEqual(direct.returncode, 0, msg=direct.stderr)
        self.assertTrue(direct.stdout.strip())

        # Move the bundle away from the build tree: @executable_path relocation
        # must still resolve libusb inside the copied bundle.
        moved = self.work / "elsewhere" / "PadLink.app"
        moved.parent.mkdir()
        shutil.copytree(app, moved, symlinks=True)
        relocated = subprocess.run([str(moved / SHARE_REL), "list"], capture_output=True, text=True)
        self.assertEqual(relocated.returncode, 0, msg=relocated.stderr)

    def test_libusb_is_hermetic_and_license_is_bundled(self):
        self.build_bundle()
        app = self.output
        share = app / SHARE_REL
        dylib = app / DYLIB_REL
        app_binary = app / APP_REL

        share_deps = otool_l_dependencies(share)
        self.assertIn(NEW_DEP, share_deps)
        self.assertEqual(otool_d_id(dylib), [NEW_DEP])

        allowed = ("/usr/lib/", "/System/Library/", NEW_DEP)
        for binary in (app_binary, share, dylib):
            text = run_otool(["-L"], binary) + run_otool(["-D"], binary)
            self.assertNotIn("/opt/homebrew", text, msg=f"Homebrew path remains in {binary}")
            self.assertNotIn("/usr/local", text, msg=f"local absolute path remains in {binary}")
            for dep in otool_l_dependencies(binary):
                self.assertTrue(
                    dep.startswith(allowed),
                    msg=f"unexpected dependency in {binary}: {dep}",
                )

        # Prove the running binary loads libusb from inside the bundle.
        env = dict(os.environ, DYLD_PRINT_LIBRARIES="1")
        runtime = subprocess.run([str(share), "list"], capture_output=True, text=True, env=env)
        self.assertEqual(runtime.returncode, 0, msg=runtime.stderr)
        loaded = runtime.stdout + runtime.stderr
        self.assertIn(str(app / DYLIB_REL), loaded)

        copying = (app / "Contents/Resources/licenses/libusb/COPYING").read_text()
        self.assertIn("GNU LESSER GENERAL PUBLIC LICENSE", copying)
        self.assertIn("Version 2.1", copying)
        authors = (app / "Contents/Resources/licenses/libusb/AUTHORS").read_text()
        self.assertIn("Johannes Erdfelt", authors)
        notice = (app / "Contents/Resources/licenses/libusb/NOTICE").read_text()
        self.assertIn("libusb", notice)
        self.assertIn("LGPL", notice)
        self.assertIn("https://github.com/libusb/libusb", notice)
        self.assertIn(NEW_DEP, notice)

    def test_adhoc_signature_covers_bundle_and_nested_code(self):
        self.build_bundle()
        app = self.output
        for target in (app / DYLIB_REL, app / SHARE_REL, app / APP_REL, app):
            verify = subprocess.run(
                ["codesign", "--verify", "--strict", "--verbose=2", str(target)],
                capture_output=True,
                text=True,
            )
            self.assertEqual(verify.returncode, 0, msg=f"{target}: {verify.stderr}")

        bundle_info = subprocess.run(
            ["codesign", "-dv", "--verbose=4", str(app)], capture_output=True, text=True
        )
        self.assertEqual(bundle_info.returncode, 0, msg=bundle_info.stderr)
        self.assertIn("Signature=adhoc", bundle_info.stderr)
        self.assertIn("Identifier=com.padlink.macos", bundle_info.stderr)
        share_info = subprocess.run(
            ["codesign", "-dv", "--verbose=4", str(app / SHARE_REL)], capture_output=True, text=True
        )
        self.assertEqual(share_info.returncode, 0, msg=share_info.stderr)
        self.assertIn("Signature=adhoc", share_info.stderr)

    def test_unsigned_mode_leaves_bundle_unsigned_for_inspection(self):
        self.build_bundle(extra_args=["--no-sign"])
        app = self.output
        self.assertTrue((app / SHARE_REL).is_file())
        self.assertTrue((app / APP_REL).is_file())
        self.assertTrue((app / DYLIB_REL).is_file())
        self.assertFalse((app / "Contents/_CodeSignature").exists())
        for target in (app, app / SHARE_REL, app / APP_REL, app / DYLIB_REL):
            verify = subprocess.run(
                ["codesign", "--verify", "--strict", str(target)], capture_output=True, text=True
            )
            self.assertNotEqual(verify.returncode, 0, msg=f"{target} unexpectedly verified as signed")
        # On Apple Silicon macOS kills unsigned Mach-O binaries at exec (observed
        # returncode -9), so --no-sign is for inspection only; the ad-hoc path is
        # the runnable local bundle.

    def test_swiftpm_app_source_build_leaves_source_untouched(self):
        package = self.make_swift_fixture()
        before = sorted(str(path.relative_to(package)) for path in package.rglob("*"))

        result = subprocess.run(
            [
                "bash",
                str(BUILD_SH),
                "--app-source",
                str(package),
                "--output",
                str(self.output),
            ],
            capture_output=True,
            text=True,
        )
        self.assertEqual(
            result.returncode,
            0,
            msg=f"build.sh failed\nstdout:\n{result.stdout}\nstderr:\n{result.stderr}",
        )
        after = sorted(str(path.relative_to(package)) for path in package.rglob("*"))
        self.assertEqual(before, after, msg="SwiftPM build wrote into the app source package")
        self.assertTrue((self.output / APP_REL).is_file())
        self.assertTrue((self.output / SHARE_REL).is_file())
        run = subprocess.run([str(self.output / SHARE_REL), "list"], capture_output=True, text=True)
        self.assertEqual(run.returncode, 0, msg=run.stderr)

    def test_accessory_entitlements_file_matches_release_contract(self):
        with ENTITLEMENTS.open("rb") as handle:
            entitlements = plistlib.load(handle)
        self.assertEqual(
            entitlements,
            {
                "com.apple.developer.accessory-access.usb": True,
                "com.apple.security.app-sandbox": True,
                "com.apple.security.device.usb": True,
                "com.apple.security.network.server": True,
                "com.apple.security.temporary-exception.iokit-user-client-class": [
                    "AppleUSBHostFrameworkInterfaceClient"
                ],
            },
        )
        self.assertNotIn("com.apple.security.get-task-allow", entitlements)
        self.assertNotIn("com.apple.developer.usb.host-controller-interface", entitlements)

    def test_accessory_unsigned_bundle_layout_has_no_share_or_libusb(self):
        self.build_accessory(["--no-sign"])
        app = self.output
        self.assertTrue((app / "Contents/Info.plist").is_file())
        self.assertTrue((app / APP_REL).is_file())
        self.assertTrue((app / APP_REL).stat().st_mode & stat.S_IXUSR)
        resources = app / "Contents/Resources"
        self.assertTrue((resources / "SteamController.png").is_file())
        self.assertIn("Valve Corporation", (resources / "SteamController-LICENSE.txt").read_text())
        for absent in (
            app / SHARE_REL,
            app / DYLIB_REL,
            app / "Contents/Frameworks",
            app / "Contents/Resources/licenses/libusb",
            app / "Contents/embedded.provisionprofile",
            app / "Contents/_CodeSignature",
        ):
            self.assertFalse(absent.exists(), msg=f"unexpected accessory bundle entry: {absent}")

        lint = subprocess.run(["plutil", "-lint", str(app / "Contents/Info.plist")], capture_output=True, text=True)
        self.assertEqual(lint.returncode, 0, msg=lint.stderr)
        with (app / "Contents/Info.plist").open("rb") as handle:
            plist = plistlib.load(handle)
        self.assertEqual(plist["CFBundleIdentifier"], "com.padlink.macos")
        self.assertEqual(plist["CFBundleExecutable"], "PadLinkApp")
        self.assertEqual(plist["CFBundlePackageType"], "APPL")
        self.assertEqual(plist["LSMinimumSystemVersion"], "27.0")
        self.assertLessEqual(otool_minos(app / APP_REL), (27, 0))

        deps = otool_l_dependencies(app / APP_REL)
        self.assertTrue(deps, msg="fixture PadLinkApp has no dependencies?")
        for dep in deps:
            self.assertTrue(
                dep.startswith(("/usr/lib/", "/System/Library/")),
                msg=f"unexpected non-system dependency in accessory app: {dep}",
            )
        otool_text = run_otool(["-L"], app / APP_REL)
        self.assertNotIn("libusb", otool_text.lower())
        self.assertNotIn("/opt/homebrew", otool_text)
        self.assertNotIn("/usr/local", otool_text)

        for target in (app, app / APP_REL):
            verify = subprocess.run(
                ["codesign", "--verify", "--strict", str(target)], capture_output=True, text=True
            )
            self.assertNotEqual(verify.returncode, 0, msg=f"{target} unexpectedly verified as signed")

    def test_accessory_embeds_validated_profile_and_bundle_id_override(self):
        bundle_id = "com.padlink.macos.development-test"
        profile = self.make_profile("valid-override", app_id=f"TESTTEAM123.{bundle_id}")
        self.build_accessory(
            ["--no-sign", "--profile", str(profile), "--bundle-id", bundle_id]
        )
        app = self.output
        embedded = app / "Contents/embedded.provisionprofile"
        self.assertTrue(embedded.is_file())
        with (app / "Contents/Info.plist").open("rb") as handle:
            plist = plistlib.load(handle)
        self.assertEqual(plist["CFBundleIdentifier"], bundle_id)
        # --bundle-id only changes the staged Info.plist, not the template.
        with INFO_PLIST.open("rb") as handle:
            template = plistlib.load(handle)
        self.assertEqual(template["CFBundleIdentifier"], "com.padlink.macos")

        decoded = self.work / "embedded-decoded.plist"
        decode = subprocess.run(
            ["security", "cms", "-D", "-i", str(embedded), "-o", str(decoded)],
            capture_output=True,
            text=True,
        )
        self.assertEqual(decode.returncode, 0, msg=decode.stderr)
        with decoded.open("rb") as handle:
            embedded_profile = plistlib.load(handle)
        self.assertTrue(embedded_profile["Entitlements"]["com.apple.developer.accessory-access.usb"])
        self.assertEqual(
            embedded_profile["Entitlements"]["com.apple.application-identifier"],
            f"TESTTEAM123.{bundle_id}",
        )

    def test_accessory_profile_validation_rejects_mismatches(self):
        valid = self.make_profile("valid-default")
        self.build_accessory(["--no-sign", "--profile", str(valid)])
        self.assertTrue((self.output / "Contents/embedded.provisionprofile").is_file())
        shutil.rmtree(self.output)

        cases = [
            (
                "missing-entitlement",
                self.make_profile("no-accessory", grants_accessory=False),
                [],
                "does not grant com.apple.developer.accessory-access.usb",
            ),
            (
                "missing-app-id",
                self.make_profile("no-app-id", app_id=None),
                [],
                "has no com.apple.application-identifier",
            ),
            (
                "wrong-bundle",
                self.make_profile("wrong-bundle", app_id="TESTTEAM123.com.padlink.other"),
                [],
                "does not match staged bundle id 'com.padlink.macos'",
            ),
            (
                "overridden-bundle-mismatch",
                valid,
                ["--bundle-id", "com.padlink.other"],
                "does not match staged bundle id 'com.padlink.other'",
            ),
            (
                "missing-file",
                self.work / "does-not-exist.mobileprovision",
                [],
                "provisioning profile not found",
            ),
        ]
        for name, profile, extra_args, expected in cases:
            with self.subTest(case=name):
                self.assert_accessory_fails(
                    ["--no-sign", "--profile", str(profile), *extra_args], expected
                )

        plain = self.work / "not-cms.mobileprovision"
        plain.write_text('<?xml version="1.0"?><plist version="1.0"><dict/></plist>')
        with self.subTest(case="not-cms"):
            self.assert_accessory_fails(
                ["--no-sign", "--profile", str(plain)],
                "not a readable CMS provisioning profile",
            )

    def test_accessory_requires_identity_and_profile_or_no_sign(self):
        valid = self.make_profile("valid-signing-inputs")
        self.assert_accessory_fails(
            [], "accessory mode requires --identity and --profile"
        )
        self.assert_accessory_fails(
            ["--identity", "Apple Development: Test"],
            "accessory mode requires --identity and --profile",
        )
        self.assert_accessory_fails(
            ["--profile", str(valid)],
            "accessory mode requires --identity and --profile",
        )
        self.assert_accessory_fails(
            [
                "--ad-hoc",
                "--identity",
                "Apple Development: Test",
                "--profile",
                str(valid),
            ],
            "--ad-hoc is refused in accessory mode",
        )
        self.assert_accessory_fails(
            ["--identity", "-", "--profile", str(valid)],
            "--identity - is ad-hoc signing and is refused",
        )
        self.assert_accessory_fails(
            ["--no-sign", "--identity", "Apple Development: Test"],
            "--no-sign cannot be combined with --identity",
        )
        self.assert_accessory_fails(
            ["--no-sign", "--entitlements", str(self.work / "missing.entitlements")],
            "entitlements file not found",
        )
        self.assert_accessory_fails(
            ["--no-sign", "--share-binary", "/does-not-matter"],
            "accessory mode packages only PadLinkApp",
        )
        self.assert_accessory_fails(
            ["--no-sign", "--libusb-dylib", "/does-not-matter"],
            "accessory mode packages only PadLinkApp",
        )
        self.assert_accessory_fails(
            ["--no-sign", "--timestamp", "bogus"],
            "--timestamp must be auto, secure or none",
        )
        self.assert_accessory_fails(
            ["--no-sign", "--bundle-id", ""], "--bundle-id cannot be empty"
        )

    def test_accessory_swiftpm_app_source_build_packages_only_app(self):
        package = self.make_swift_fixture("AccessorySwiftFixture")
        before = sorted(str(path.relative_to(package)) for path in package.rglob("*"))
        self.build_accessory(
            ["--no-sign", "--app-source", str(package)], include_app_binary=False
        )
        after = sorted(str(path.relative_to(package)) for path in package.rglob("*"))
        self.assertEqual(before, after, msg="SwiftPM build wrote into the app source package")
        app = self.output
        self.assertTrue((app / APP_REL).is_file())
        self.assertTrue((app / "Contents/Info.plist").is_file())
        self.assertFalse((app / SHARE_REL).exists())
        self.assertFalse((app / "Contents/Frameworks").exists())
        self.assertFalse((app / "Contents/Resources/licenses/libusb").exists())

    def test_accessory_missing_inputs_fail_without_creating_output(self):
        self.assert_accessory_fails(
            ["--no-sign", "--app-binary", str(self.work / "missing")],
            "app binary not found",
            include_app_binary=False,
        )
        self.assert_accessory_fails(
            ["--no-sign", "--app-source", str(self.work / "no-package")],
            "SwiftPM package not found",
            include_app_binary=False,
        )

    def test_default_mode_rejects_accessory_only_options(self):
        result = subprocess.run(
            [
                "bash",
                str(BUILD_SH),
                "--bundle-id",
                "com.padlink.other",
                "--output",
                str(self.output),
            ],
            capture_output=True,
            text=True,
        )
        self.assertNotEqual(result.returncode, 0)
        self.assertIn("require --accessory", result.stderr)
        self.assertFalse(self.output.exists())

    def test_missing_inputs_fail_without_creating_output(self):
        missing_app = subprocess.run(
            [
                "bash",
                str(BUILD_SH),
                "--app-binary",
                str(self.work / "does-not-exist"),
                "--output",
                str(self.output),
            ],
            capture_output=True,
            text=True,
        )
        self.assertNotEqual(missing_app.returncode, 0)
        self.assertFalse(self.output.exists())

        missing_source = subprocess.run(
            [
                "bash",
                str(BUILD_SH),
                "--app-source",
                str(self.work / "no-package"),
                "--output",
                str(self.output),
            ],
            capture_output=True,
            text=True,
        )
        self.assertNotEqual(missing_source.returncode, 0)
        self.assertFalse(self.output.exists())


if __name__ == "__main__":
    unittest.main(verbosity=2)
