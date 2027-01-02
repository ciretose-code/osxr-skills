"""Tests for toolkit/release.sh, run from the outside.

Each test runs the real script in a throwaway project, with a real git repository and a local
bare repository as its origin. fake_tools.py replaces everything that would build, sign,
notarize or publish, so no certificate, key or network access is needed.
"""
import hashlib
import json
import os
import plistlib
import shlex
import shutil
import subprocess
import sys
import tempfile
import unittest
from pathlib import Path

HERE = Path(__file__).resolve().parent
SCRIPT = HERE.parent / "toolkit" / "release.sh"
MAC = sys.platform == "darwin"

TOOLS = ["xcodebuild", "xcrun", "xcodegen", "security", "codesign", "hdiutil", "osascript",
         "curl", "minisign", "ditto", "uname", "gh", "spctl", "sleep"]

PROJECT_YML = """\
settings:
  MARKETING_VERSION: "1.0"
info:
  CFBundleShortVersionString: "1.0"
  CFBundleVersion: "5"
extension:
  CFBundleShortVersionString: "$(MARKETING_VERSION)"
"""

PROTECT_MAIN = """\
#!/bin/sh
while read -r old new ref; do
  if [ "$ref" = refs/heads/main ]; then
    echo "Changes must be made through a pull request" >&2
    exit 1
  fi
done
"""


class ReleaseTestCase(unittest.TestCase):
    config = {}

    def setUp(self):
        temp = tempfile.TemporaryDirectory()
        self.addCleanup(temp.cleanup)
        self.root = Path(temp.name).resolve()
        self.origin = self.root / "origin.git"
        self.project = self.root / "project"
        self.state = self.root / "state"
        self.bin = self.root / "bin"
        self.home = self.root / "home"
        for path in (self.state, self.bin, self.home / ".config/osxr"):
            path.mkdir(parents=True)
        (self.home / ".config/osxr/minisign.key").write_text("key")
        (self.home / "gitconfig").write_text(
            "[user]\n\tname = Test\n\temail = test@example.invalid\n[init]\n\tdefaultBranch = main\n")
        self.env = {
            "PATH": f"{self.bin}{os.pathsep}{os.environ['PATH']}",
            "HOME": str(self.home),
            "TMPDIR": str(self.root),
            "LC_ALL": "C",
            "GIT_CONFIG_GLOBAL": str(self.home / "gitconfig"),
            "GIT_CONFIG_NOSYSTEM": "1",
            "FAKE_STATE": str(self.state),
            "FAKE_ORIGIN": str(self.origin),
            "REAL_SED": shutil.which("sed"),
        }
        self.install_tools()
        self.install_script()
        self.create_project()

    def install_tools(self):
        for tool in TOOLS + ([] if MAC else ["sed", "plistbuddy"]):
            path = self.bin / tool
            path.write_text("#!/bin/sh\nexec {} {} {} \"$@\"\n".format(
                shlex.quote(sys.executable), shlex.quote(str(HERE / "fake_tools.py")), tool))
            path.chmod(0o755)
        for tool in TOOLS:  # a real one must never run
            self.assertEqual(shutil.which(tool, path=self.env["PATH"]), str(self.bin / tool))

    def install_script(self):
        """Copy the script, moving the two absolute paths a test can't use."""
        text = SCRIPT.read_text()
        replacements = {'MOUNT_DIR="/Volumes/': f'MOUNT_DIR="{self.root}/Volumes/'}
        if not MAC:
            replacements["/usr/libexec/PlistBuddy"] = str(self.bin / "plistbuddy")
        for old, new in replacements.items():
            self.assertIn(old, text)
            text = text.replace(old, new)
        self.script = self.root / "release.sh"
        self.script.write_text(text)

    def create_project(self):
        subprocess.run(["git", "init", "-q", "--bare", self.origin], env=self.env, check=True)
        subprocess.run(["git", "clone", "-q", self.origin, self.project], env=self.env, check=True,
                       stderr=subprocess.DEVNULL)
        (self.project / "App.xcodeproj").mkdir()
        (self.project / "App").mkdir()
        self.write("App.xcodeproj/project.pbxproj",
                   "MARKETING_VERSION = 1.0;\nCURRENT_PROJECT_VERSION = 5;\n")
        self.write("project.yml", PROJECT_YML)
        self.write(".gitignore", "build/\n")
        (self.project / "App/Info.plist").write_bytes(plistlib.dumps(
            {"CFBundleShortVersionString": "1.0", "CFBundleVersion": "5"}))
        self.settings = {
            "scheme": "App", "project": "App.xcodeproj", "appName": "My App",
            "versionSource": "xcodegen", "infoPlist": "App/Info.plist",
            "minisignPublicKeyURL": "https://example.com/keys/example.pub", **self.config,
        }
        self.write("osxr.json", json.dumps(self.settings))
        self.git("switch", "-q", "-C", "main")
        self.commit_and_push()

    # ── Helpers ──────────────────────────────────────────────────────────────

    def write(self, name, text):
        (self.project / name).write_text(text)

    def git(self, *args, cwd=None):
        return subprocess.run(["git", *args], cwd=cwd or self.project, env=self.env, check=True,
                              text=True, stdout=subprocess.PIPE).stdout.strip()

    def commit_and_push(self):
        self.git("add", "-A")
        self.git("commit", "-q", "-m", "Set up")
        self.git("push", "-q", "origin", "main")

    def configure(self, **settings):
        self.settings.update(settings)
        self.write("osxr.json", json.dumps({k: v for k, v in self.settings.items() if v is not None}))
        self.commit_and_push()

    def protect_main(self):
        hook = self.origin / "hooks/pre-receive"
        hook.parent.mkdir(exist_ok=True)
        hook.write_text(PROTECT_MAIN)
        hook.chmod(0o755)

    def release(self, *args, fail="", cwd=None, **env):
        self.before = self.origin_main()
        # /bin/bash on purpose: on a Mac that is bash 3.2, which is what users run.
        self.result = subprocess.run(
            ["/bin/bash", str(self.script), *args], cwd=cwd or self.project, text=True, timeout=120,
            env={**self.env, "FAKE_FAIL": fail, **env}, stdin=subprocess.DEVNULL,
            stdout=subprocess.PIPE, stderr=subprocess.STDOUT)
        self.output = self.result.stdout
        return self.result.returncode

    def calls(self, *prefix):
        path = self.state / "calls.jsonl"
        found = [json.loads(line) for line in path.read_text().splitlines()] if path.exists() else []
        return [call for call in found if call[:len(prefix)] == list(prefix)]

    def built(self):
        return [call for call in self.calls("xcodebuild") if "archive" in call]

    def origin_main(self):
        return self.git("rev-parse", "main", cwd=self.origin)

    def origin_file(self, name):
        return self.git("show", f"main:{name}", cwd=self.origin)

    def published(self):
        """The one GitHub release, as {flag: value} plus its files."""
        releases = self.calls("gh", "release", "create")
        self.assertEqual(len(releases), 1, self.output)
        args = releases[0][3:]
        flags = {f: args[args.index(f) + 1] for f in ("--title", "--target", "--notes")}
        return {"tag": args[0], "files": args[1:4], **flags}

    def assertSucceeded(self, code):
        self.assertEqual(code, 0, self.output)

    def assertStopped(self, code, message):
        self.assertNotEqual(code, 0, self.output)
        self.assertIn(message, self.output)

    def assertNothingPublished(self):
        self.assertEqual(self.calls("gh"), [])
        self.assertEqual(self.origin_main(), self.before)
        self.assertEqual(self.git("branch", "--format=%(refname:short)", cwd=self.origin), "main")

    def assertTreeUntouched(self):
        self.assertEqual(self.git("status", "--porcelain"), "")
        self.assertEqual(self.git("branch", "--show-current"), "main")
        self.assertEqual(self.git("rev-parse", "HEAD"), self.before)


class PreflightTests(ReleaseTestCase):
    """Every problem here should stop the run before anything is built."""

    def assertRefused(self, code, message):
        self.assertStopped(code, message)
        self.assertEqual(self.built(), [])
        self.assertNothingPublished()

    def test_help_works_without_a_config(self):
        self.assertSucceeded(self.release("--help", cwd=self.root))
        self.assertIn("Usage", self.output)

    def test_unknown_option(self):
        self.assertRefused(self.release("--aply"), "unknown option --aply")

    def test_missing_config(self):
        self.assertRefused(self.release(cwd=self.root), "no osxr.json found")

    def test_config_is_found_from_a_subfolder(self):
        self.assertSucceeded(self.release(cwd=self.project / "App"))

    def test_dirty_tree(self):
        self.write("notes.txt", "unfinished")
        self.assertRefused(self.release("--apply"), "working tree is dirty")
        self.assertTrue((self.project / "notes.txt").exists())

    def test_wrong_branch(self):
        self.git("switch", "-q", "-c", "feature")
        self.assertRefused(self.release("--apply"), "on branch feature, expected main")

    def test_unpushed_commit(self):
        self.git("commit", "-q", "--allow-empty", "-m", "Local only")
        self.assertRefused(self.release("--apply"), "differs from origin")

    def test_missing_minisign_key(self):
        (self.home / ".config/osxr/minisign.key").unlink()
        self.assertRefused(self.release("--apply"), "minisign secret key not found")

    def test_missing_certificate(self):
        self.assertRefused(self.release("--apply", fail="certificate"), "no 'Developer ID Application'")

    def test_missing_team(self):
        self.assertRefused(self.release("--apply", fail="team"), "DEVELOPMENT_TEAM is empty")

    def test_missing_notary_profile(self):
        self.assertRefused(self.release("--apply", fail="profile"), "no notary keychain profile")

    def test_dry_run_does_not_need_the_notary_profile(self):
        self.assertSucceeded(self.release(fail="profile"))

    def test_invalid_version_argument(self):
        for version in ("v1.2", "1.2/w x", "1.2 3"):
            with self.subTest(version):
                self.assertRefused(self.release(version, "--apply"), "invalid version")

    def test_build_number_is_never_evaluated(self):
        """Bash arithmetic would run the command in the subscript."""
        ran = self.root / "ran"
        build = f"PATH[$(touch {ran})]"
        self.write("project.yml", PROJECT_YML.replace('"5"', f'"{build}"'))
        (self.project / "App/Info.plist").write_bytes(plistlib.dumps(
            {"CFBundleShortVersionString": "1.0", "CFBundleVersion": build}))
        for source in ("xcodegen", "plist"):
            with self.subTest(source):
                self.configure(versionSource=source)
                self.assertRefused(self.release(), "CFBundleVersion must be a whole number")
                self.assertFalse(ran.exists())
                self.assertTreeUntouched()

    def test_public_key_url_must_be_https(self):
        self.configure(minisignPublicKeyURL="http://example.com/minisign.pub")
        self.assertRefused(self.release("--apply"), "must start with https://")

    def test_unreachable_public_key(self):
        self.assertRefused(self.release("--apply", fail="key-url"), "could not download the public key")

    def test_existing_tag(self):
        self.git("tag", "v1.0.6")
        self.assertRefused(self.release("--apply"), "tag v1.0.6 already exists")
        self.assertTreeUntouched()


class ConfigTests(ReleaseTestCase):
    def test_required_settings(self):
        for key in ("scheme", "project", "appName"):
            with self.subTest(key):
                value = self.settings[key]
                self.configure(**{key: None})
                self.assertStopped(self.release(), f"missing required key: {key}")
                self.configure(**{key: value})

    def test_invalid_values_stop_before_building(self):
        for key, value, message in (
            ("versionSource", "cocoapods", "unknown versionSource"),
            ("releaseTitleVersion", "build", "releaseTitleVersion must be version or tag"),
            ("dmgName", "My/App", "must not be empty or contain '/'"),
        ):
            with self.subTest(key):
                old = self.settings.get(key)
                self.configure(**{key: value})
                self.assertStopped(self.release("--apply"), message)
                self.assertEqual(self.built(), [])
                self.configure(**{key: old})

    def test_invalid_release_via_stops_before_building(self):
        self.configure(releaseVia="email")
        self.assertStopped(self.release("--apply"), "releaseVia must be")
        self.assertEqual(self.built(), [])

    def test_missing_public_key_url_stops_before_building(self):
        self.configure(minisignPublicKeyURL=None)
        self.assertStopped(self.release("--apply"), "missing minisignPublicKeyURL")
        self.assertEqual(self.built(), [])

    def test_dry_run_does_not_need_the_public_key_url(self):
        self.configure(minisignPublicKeyURL=None)
        self.assertSucceeded(self.release())

    def test_notary_profile(self):
        self.configure(notaryProfile="from-config")
        self.assertSucceeded(self.release("--apply"))
        self.assertIn("from-config", self.calls("xcrun", "notarytool", "submit")[0])

    def test_notary_profile_from_the_environment_wins(self):
        self.configure(notaryProfile="from-config")
        self.assertSucceeded(self.release("--apply", NOTARY_PROFILE="from-env"))
        self.assertIn("from-env", self.calls("xcrun", "notarytool", "submit")[0])

    def test_dmg_name(self):
        self.assertSucceeded(self.release())
        self.assertTrue((self.project / "build/My-App-1.0.dmg").exists())
        self.configure(dmgName="Custom")
        self.assertSucceeded(self.release())
        self.assertTrue((self.project / "build/Custom-1.0.dmg").exists())


class DryRunTests(ReleaseTestCase):
    def test_builds_a_dmg_and_nothing_else(self):
        for args in ((), ("--dry-run",), ("--apply", "--dry-run")):
            with self.subTest(args):
                self.assertSucceeded(self.release(*args))
                self.assertIn("Dry run complete", self.output)
                self.assertTrue((self.project / "build/My-App-1.0.dmg").exists())
                self.assertEqual(self.calls("xcrun", "notarytool"), [])
                self.assertEqual(self.calls("minisign"), [])
                self.assertNothingPublished()
                self.assertTreeUntouched()

    def test_runs_the_tests_only_when_asked(self):
        self.assertSucceeded(self.release())
        self.assertFalse([c for c in self.calls("xcodebuild") if c[-1] == "test"])
        self.configure(runTests=True)
        self.assertSucceeded(self.release())
        self.assertTrue([c for c in self.calls("xcodebuild") if c[-1] == "test"])


class FailureTests(ReleaseTestCase):
    """A failed run publishes nothing and puts the version bump back."""
    config = {"runTests": True}

    def assertFailsCleanly(self, fail, message):
        self.assertStopped(self.release("--apply", fail=fail), message)
        self.assertNothingPublished()
        self.assertTreeUntouched()

    def test_failing_tests(self):
        self.assertFailsCleanly("tests", "tests failed")
        self.assertEqual(self.built(), [])

    def test_failed_archive(self):
        self.assertFailsCleanly("archive", "xcodebuild failed")

    def test_archive_that_fails_after_writing_output(self):
        self.assertFailsCleanly("archive-late", "Full log: build/archive.log")
        self.assertIn("script phase failed", self.output)

    def test_export_that_fails_after_writing_the_app(self):
        self.assertFailsCleanly("export-late", "Full log: build/export.log")
        self.assertEqual(self.calls("codesign"), [])

    def test_published_key_does_not_match(self):
        self.assertFailsCleanly("other-key", "does not verify with the public key at")

    def test_missing_hardened_runtime(self):
        self.assertFailsCleanly("runtime", "hardened runtime is not enabled")
        self.assertEqual(self.calls("xcrun", "notarytool", "submit"), [])

    def test_wrong_signing_identity(self):
        self.assertFailsCleanly("authority", "not signed with Developer ID Application")
        self.assertEqual(self.calls("xcrun", "notarytool", "submit"), [])

    def test_rejected_notarization(self):
        self.assertFailsCleanly("notarize", "status: Invalid")

    def test_wrong_minisign_password(self):
        self.assertFailsCleanly("password", "minisign signing failed after 3 attempts")
        self.assertEqual(len(self.calls("minisign", "-Sm")), 3)

    def test_canceled_minisign_password(self):
        self.assertFailsCleanly("password-cancel", "password prompt cancelled")

    def test_missing_signature(self):
        self.assertFailsCleanly("signature", "minisign did not write a signature")

    def test_wrong_keychain_password_and_canceled_dialog(self):
        self.assertStopped(self.release("--apply", fail="password-cancel", FAKE_KEYCHAIN="old"),
                           "password prompt cancelled")
        self.assertEqual(len(self.calls("minisign", "-Sm")), 1)
        self.assertNothingPublished()
        self.assertTreeUntouched()

    def test_generated_plist_mismatch(self):
        self.assertFailsCleanly("stale-plist", "Info.plist says build 5, expected 6")


class KeychainPasswordTests(ReleaseTestCase):
    """The minisign password can come from the keychain instead of the dialog."""

    def dialogs(self):
        return self.calls("osascript", "-e")

    def test_saved_password_signs_without_a_dialog(self):
        self.assertSucceeded(self.release("--apply", FAKE_KEYCHAIN="secret"))
        self.assertEqual(self.dialogs(), [])
        self.assertEqual(len(self.calls("minisign", "-Sm")), 1)
        self.published()

    def test_no_saved_password_shows_the_dialog(self):
        self.assertSucceeded(self.release("--apply"))
        self.assertEqual(len(self.dialogs()), 1)
        self.assertNotIn("could not be found in the keychain", self.output)

    def test_wrong_saved_password_falls_back_to_the_dialog(self):
        self.assertSucceeded(self.release("--apply", FAKE_KEYCHAIN="old"))
        self.assertIn("password saved in the keychain did not work", self.output)
        self.assertEqual(len(self.dialogs()), 1)
        self.assertEqual(len(self.calls("minisign", "-Sm")), 2)

    def test_saved_password_is_never_shown_or_passed_as_an_argument(self):
        self.assertSucceeded(self.release("--apply", FAKE_KEYCHAIN="secret"))
        self.assertEqual(self.dialogs(), [])
        self.assertNotIn("secret", self.output)
        self.assertFalse([c for c in self.calls() if "secret" in c])

    def test_dry_run_does_not_read_the_keychain(self):
        self.assertSucceeded(self.release(FAKE_KEYCHAIN="secret"))
        self.assertEqual(self.calls("security", "find-generic-password"), [])


class VersionTests(ReleaseTestCase):
    def assertLanded(self, version, build, *files):
        """The release commit changed exactly these files, and they hold the new version."""
        changed = self.git("diff", "--name-only", self.before, "main", cwd=self.origin).split()
        self.assertEqual(sorted(changed), sorted(files))
        self.assertEqual(self.published()["tag"], f"v{version}.{build}")
        self.assertEqual(self.git("status", "--porcelain"), "")

    def plist(self):
        return plistlib.loads(self.origin_file("App/Info.plist").encode())

    def test_xcodegen(self):
        self.assertSucceeded(self.release("--apply"))
        self.assertLanded("1.0", "6", "project.yml", "App.xcodeproj/project.pbxproj", "App/Info.plist")
        self.assertEqual(self.plist()["CFBundleVersion"], "6")

    def test_xcodegen_with_a_new_version(self):
        self.assertSucceeded(self.release("1.1", "--apply"))
        self.assertLanded("1.1", "6", "project.yml", "App.xcodeproj/project.pbxproj", "App/Info.plist")
        self.assertEqual(self.plist()["CFBundleShortVersionString"], "1.1")
        yml = self.origin_file("project.yml")
        self.assertIn('MARKETING_VERSION: "1.1"', yml)
        self.assertIn('CFBundleShortVersionString: "$(MARKETING_VERSION)"', yml)

    def test_xcodegen_leaves_an_unlisted_plist_out_of_the_commit(self):
        self.configure(infoPlist=None)
        self.assertSucceeded(self.release("--apply"))
        self.assertLanded("1.0", "6", "project.yml", "App.xcodeproj/project.pbxproj")

    def test_plist(self):
        self.configure(versionSource="plist")
        self.assertSucceeded(self.release("1.1", "--apply"))
        self.assertLanded("1.1", "6", "App/Info.plist")
        self.assertEqual(self.plist(), {"CFBundleShortVersionString": "1.1", "CFBundleVersion": "6"})

    def test_agvtool(self):
        self.configure(versionSource="agvtool")
        self.assertSucceeded(self.release("1.1", "--apply"))
        self.assertLanded("1.1", "6", "App.xcodeproj/project.pbxproj")

    def test_dry_run_restores_every_version_source(self):
        for source in ("xcodegen", "plist", "agvtool"):
            with self.subTest(source):
                self.settings["versionSource"] = source
                self.write("osxr.json", json.dumps(self.settings))
                self.git("commit", "-q", "--allow-empty", "-am", source)
                self.git("push", "-q", "origin", "main")
                self.assertSucceeded(self.release("1.1"))
                self.assertIn("1.1 (build 6)", self.output)
                self.assertTreeUntouched()


class PublishTests(ReleaseTestCase):
    def assertReleased(self):
        """The release points at main, main holds the bump, and the project is back on main."""
        main = self.origin_main()
        self.assertNotEqual(main, self.before)
        self.assertEqual(self.published()["--target"], main)
        self.assertIn('CFBundleVersion: "6"', self.origin_file("project.yml"))
        self.assertEqual(self.git("rev-parse", "HEAD"), main)
        self.assertEqual(self.git("branch", "--format=%(refname:short)"), "main")
        self.assertEqual(self.git("status", "--porcelain"), "")

    def test_direct_push(self):
        self.assertSucceeded(self.release("--apply"))
        self.assertReleased()
        self.assertEqual(self.calls("gh", "pr"), [])

    def test_protected_branch_uses_a_pull_request(self):
        self.protect_main()
        self.assertSucceeded(self.release("--apply"))
        self.assertReleased()
        self.assertEqual(len(self.calls("gh", "pr", "create")), 1)

    def test_release_via_pr_skips_the_push(self):
        self.configure(releaseVia="pr")
        self.assertSucceeded(self.release("--apply"))
        self.assertReleased()
        self.assertEqual(len(self.calls("gh", "pr", "create")), 1)

    def test_release_via_push_stops_at_a_protected_branch(self):
        self.configure(releaseVia="push")
        self.protect_main()
        self.assertStopped(self.release("--apply"), "releaseVia=push")
        self.assertNothingPublished()

    def test_falls_back_to_squash(self):
        self.protect_main()
        self.assertSucceeded(self.release("--apply", fail="no-merge-commits"))
        self.assertReleased()
        self.assertIn("--squash", self.calls("gh", "pr", "merge")[-1])

    def test_waits_for_a_required_review(self):
        self.protect_main()
        self.assertSucceeded(self.release("--apply", fail="review,reviewed-later"))
        self.assertReleased()

    def test_main_moves_during_the_build(self):
        self.assertStopped(self.release("--apply", fail="main-moves"), "changed on origin during the build")
        self.assertEqual(self.calls("gh"), [])
        self.assertTreeUntouched()

    def assertTagMatchesTheBuild(self):
        target = self.published()["--target"]
        files = self.git("ls-tree", "-r", "--name-only", target, cwd=self.origin).split()
        self.assertNotIn("other.txt", files)
        self.assertIn('CFBundleVersion: "6"', self.git("show", f"{target}:project.yml", cwd=self.origin))
        self.git("merge-base", "--is-ancestor", target, "main", cwd=self.origin)

    def test_main_moves_before_the_merge(self):
        self.protect_main()
        self.assertSucceeded(self.release("--apply", fail="main-moves-before-merge"))
        self.assertTagMatchesTheBuild()

    def test_main_moves_after_the_merge(self):
        self.protect_main()
        self.assertSucceeded(self.release("--apply", fail="main-moves-after-merge"))
        self.assertTagMatchesTheBuild()

    def test_main_moves_before_a_squash_merge(self):
        self.protect_main()
        code = self.release("--apply", fail="no-merge-commits,main-moves-before-merge")
        self.assertStopped(code, "no commit there")
        self.assertEqual(self.calls("gh", "release"), [])

    def test_gives_up_waiting(self):
        self.protect_main()
        code = self.release("--apply", fail="review", OSXR_PR_WAIT_SECONDS="20")
        self.assertStopped(code, "timed out waiting")
        self.assertIn("gh release create v1.0.6", self.output)
        self.assertEqual(self.calls("gh", "release"), [])

    def test_closed_pull_request(self):
        self.protect_main()
        self.assertStopped(self.release("--apply", fail="review,pr-closed"), "closed without merging")
        self.assertEqual(self.calls("gh", "release"), [])

    def test_failed_publish_is_reported(self):
        self.assertStopped(self.release("--apply", fail="publish"), "HTTP 500")
        self.assertNotIn("✅", self.output)

    def test_files_and_notes(self):
        self.assertSucceeded(self.release("--apply"))
        release = self.published()
        self.assertEqual(release["files"], ["build/My-App-1.0.dmg", "build/SHA256SUMS",
                                            "build/SHA256SUMS.minisig2"])
        digest = hashlib.sha256((self.project / release["files"][0]).read_bytes()).hexdigest()
        self.assertEqual((self.project / "build/SHA256SUMS").read_text().split(),
                         [digest, "My-App-1.0.dmg"])
        self.assertIn(digest, release["--notes"])
        self.assertIn("https://example.com/keys/example.pub", release["--notes"])
        self.assertIn("-p example.pub", release["--notes"])
        self.assertIn("`SHA256SUMS.minisig2`", release["--notes"])
        self.assertIn("minisign 2", release["--notes"])

    def test_ed25519_key_still_works(self):
        (self.project / "build").mkdir()
        self.write("build/SHA256SUMS.minisig2", "left over from another key")
        self.assertSucceeded(self.release("--apply", FAKE_SIGNATURE="minisig"))
        release = self.published()
        self.assertEqual(release["files"][2], "build/SHA256SUMS.minisig")
        self.assertIn("`SHA256SUMS.minisig`", release["--notes"])
        self.assertNotIn("minisign 2", release["--notes"])

    def test_titles(self):
        for settings, title in (
            ({}, "My App 1.0"),
            ({"releaseTitle": "My//App"}, "My//App 1.0"),
            ({"releaseTitle": "My//App", "releaseTitleVersion": "tag"}, "My//App v1.0."),
        ):
            with self.subTest(title):
                if settings:
                    self.configure(**settings)
                self.assertSucceeded(self.release("--apply"))
                titles = [c[c.index("--title") + 1] for c in self.calls("gh", "release", "create")]
                self.assertTrue(titles[-1].startswith(title), titles)

    def test_notarizes_and_staples_the_app_before_the_dmg(self):
        self.assertSucceeded(self.release("--apply"))
        steps = [(c[0], c[1] if c[0] == "hdiutil" else c[2], Path(c[3]).suffix if c[0] == "xcrun" else "")
                 for c in self.calls()
                 if c[:3] in (["xcrun", "notarytool", "submit"], ["xcrun", "stapler", "staple"])
                 or c[:2] == ["hdiutil", "create"]]
        self.assertEqual(steps, [
            ("xcrun", "submit", ".zip"), ("xcrun", "staple", ".app"),
            ("hdiutil", "create", ""),
            ("xcrun", "submit", ".dmg"), ("xcrun", "staple", ".dmg"),
        ])


if __name__ == "__main__":
    unittest.main()
