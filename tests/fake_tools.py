"""Stand-ins for the tools release.sh calls. Run as: fake_tools.py TOOL ARGS...

Each call is appended to $FAKE_STATE/calls.jsonl. $FAKE_FAIL is a comma-separated list of
failures to simulate. Nothing here signs, notarizes, or touches the network.
"""
import json
import os
import plistlib
import re
import shutil
import subprocess
import sys
from pathlib import Path

STATE = Path(os.environ["FAKE_STATE"])
ORIGIN = os.environ["FAKE_ORIGIN"]
FAIL = set(filter(None, os.environ.get("FAKE_FAIL", "").split(",")))
TEAM = "TEAM123456"
PBXPROJ = Path("App.xcodeproj/project.pbxproj")
PLIST = Path("App/Info.plist")


def after(args, flag):
    return args[args.index(flag) + 1]


def fail(message):
    print(message, file=sys.stderr)
    sys.exit(1)


def git(*args):
    return subprocess.run(["git", "-C", ORIGIN, *args], check=True, text=True, input="",
                          stdout=subprocess.PIPE).stdout.strip()


def pbx_get(key):
    return re.search(rf"{key} = ([^;]+);", PBXPROJ.read_text()).group(1)


def pbx_set(key, value):
    PBXPROJ.write_text(re.sub(rf"{key} = [^;]+;", f"{key} = {value};", PBXPROJ.read_text()))


def xcodebuild(args):
    if "-showBuildSettings" in args:
        team = "" if "team" in FAIL else TEAM
        print(f"    DEVELOPMENT_TEAM = {team}\n    MARKETING_VERSION = {pbx_get('MARKETING_VERSION')}")
    elif "-exportArchive" in args:
        app = Path(after(args, "-exportPath")) / "App.app" / "Contents"
        app.mkdir(parents=True)
        (app / "binary").write_text("app")
        if "export-late" in FAIL:  # fails after writing the app
            fail("error: export failed")
    elif "archive" in args:
        if "archive" in FAIL:
            fail("error: archive failed")
        Path(after(args, "-archivePath")).mkdir(parents=True)
        if "archive-late" in FAIL:  # fails after creating the archive
            fail("/tmp/App.swift:1:1: error: script phase failed")
    elif "test" in args and "tests" in FAIL:
        fail("** TEST FAILED **")


def agvtool(args):
    if args[0] == "next-version":
        pbx_set("CURRENT_PROJECT_VERSION", int(pbx_get("CURRENT_PROJECT_VERSION")) + 1)
    elif args[0] == "new-marketing-version":
        pbx_set("MARKETING_VERSION", args[1])
    elif args[0] == "what-version":
        print(pbx_get("CURRENT_PROJECT_VERSION"))


def xcrun(args):
    if args[0] == "agvtool":
        agvtool(args[1:])
    elif args[:2] == ["notarytool", "history"] and "profile" in FAIL:
        fail("no such profile")
    elif args[:2] == ["notarytool", "submit"]:
        if "notarize" in FAIL:
            fail("status: Invalid")
        if "main-moves" in FAIL and args[2].endswith(".dmg"):
            land_other_commit()


def xcodegen(args):
    """Copy the versions from project.yml into the generated files, as XcodeGen does."""
    text = Path("project.yml").read_text()

    def value(key):
        return re.search(rf'{key}: "([^"]*)"', text).group(1)

    pbx_set("MARKETING_VERSION", value("MARKETING_VERSION"))
    pbx_set("CURRENT_PROJECT_VERSION", value("CFBundleVersion"))
    if "stale-plist" not in FAIL:
        plist = plistlib.loads(PLIST.read_bytes())
        plist["CFBundleShortVersionString"] = value("CFBundleShortVersionString")
        plist["CFBundleVersion"] = value("CFBundleVersion")
        PLIST.write_bytes(plistlib.dumps(plist))


def security(args):
    if args[0] == "find-generic-password":
        saved = os.environ.get("FAKE_KEYCHAIN")
        if saved is None or after(args, "-s") != "osxr-minisign":
            print("security: The specified item could not be found in the keychain.",
                  file=sys.stderr)
            sys.exit(44)
        print(saved)
    elif "certificate" not in FAIL:
        print(f'  1) {"A" * 40} "Developer ID Application: Example ({TEAM})"')


def codesign(args):
    if "-dv" in args:
        flags = "0x0(none)" if "runtime" in FAIL else "0x10000(runtime)"
        who = "Apple Development" if "authority" in FAIL else "Developer ID Application"
        print(f"flags={flags}\nAuthority={who}: Example ({TEAM})", file=sys.stderr)


def hdiutil(args):
    if args[0] == "create":
        Path(args[-1]).write_text("staging")
    elif args[0] == "attach":
        Path(after(args, "-mountpoint")).mkdir(parents=True)
    elif args[0] == "detach":
        shutil.rmtree(args[1])
    elif args[0] == "convert":
        shutil.copy(args[1], after(args, "-o"))


def osascript(args):
    if "-e" in args:  # the minisign password dialog
        if "password-cancel" in FAIL:
            sys.exit(1)
        print("secret")
    else:
        sys.stdin.read()


def curl(args):
    if "key-url" in FAIL:
        fail("curl: (22) The requested URL returned error: 404")
    Path(after(args, "-o")).write_text("other key" if "other-key" in FAIL else "public key")


def minisign(args):
    if "-Vm" in args:
        if Path(after(args, "-p")).read_text() != "public key":
            fail("Signature key id does not match the public key")
        return
    if sys.stdin.read().strip() != "secret" or "password" in FAIL:
        fail("Wrong password for that key")
    if "signature" not in FAIL:  # the key's type decides the extension
        extension = os.environ.get("FAKE_SIGNATURE", "minisig2")
        Path(f"{after(args, '-Sm')}.{extension}").write_text("signature")


def ditto(args):
    Path(args[-1]).write_text("zip")


def uname(args):
    print("Darwin")


def sed(args):
    """GNU sed takes no argument after -i; the script is written for the BSD one."""
    if args[:2] == ["-i", ""]:
        args = ["-i", *args[2:]]
    sys.exit(subprocess.run([os.environ["REAL_SED"], *args]).returncode)


def plistbuddy(args):
    command, path = args[1], Path(args[2])
    plist = plistlib.loads(path.read_bytes())
    verb, key, *value = command.split(" ")
    key = key.lstrip(":")
    if verb == "Print":
        print(plist[key])
    else:
        plist[key] = value[0]
        path.write_bytes(plistlib.dumps(plist))


def commit_to_main(tree, *parents):
    """Commit in the origin itself, which skips its hooks just as GitHub's merge would."""
    commit = git("-c", "user.name=GitHub", "-c", "user.email=github@example.invalid",
                 "commit-tree", tree, *(a for p in parents for a in ("-p", p)), "-m", "On GitHub")
    git("update-ref", "refs/heads/main", commit)
    return commit


def land_other_commit():
    """Someone else's change, adding one file to main."""
    blob = git("hash-object", "-w", "--stdin")
    entries = git("ls-tree", "main") + f"\n100644 blob {blob}\tother.txt\n"
    tree = subprocess.run(["git", "-C", ORIGIN, "mktree"], input=entries, check=True, text=True,
                          stdout=subprocess.PIPE).stdout.strip()
    commit_to_main(tree, git("rev-parse", "main"))


def merge_pull_request(pr, squash=False):
    if "main-moves-before-merge" in FAIL:
        land_other_commit()
    main, head = git("rev-parse", "main"), git("rev-parse", pr["head"])
    tree = git("merge-tree", "--write-tree", main, head)
    pr["merge_commit"] = commit_to_main(tree, main, *([] if squash else [head]))
    pr["state"] = "MERGED"
    if "main-moves-after-merge" in FAIL:
        land_other_commit()


def gh(args):
    path = STATE / "pr.json"
    pr = json.loads(path.read_text()) if path.exists() else None
    if args[:2] == ["pr", "create"]:
        pr = {"head": after(args, "--head"), "state": "OPEN", "views": 0}
        print("https://github.com/example/app/pull/1")
    elif args[:2] == ["pr", "merge"]:
        if "review" in FAIL:
            if "--auto" not in args:
                fail("a review is required")
        elif "no-merge-commits" in FAIL and "--merge" in args:
            fail("merge commits are not allowed")
        else:
            merge_pull_request(pr, squash="--squash" in args)
            if "--delete-branch" in args:  # as gh does, locally too
                subprocess.run(["git", "switch", "-q", "main"], check=True)
                subprocess.run(["git", "branch", "-q", "-D", pr["head"]], check=True)
                git("branch", "-q", "-D", pr["head"])
    elif args[:2] == ["pr", "view"] and "mergeCommit" in args:
        print(pr["merge_commit"])
    elif args[:2] == ["pr", "view"]:
        pr["views"] += 1
        if "pr-closed" in FAIL:
            pr["state"] = "CLOSED"
        elif "reviewed-later" in FAIL and pr["views"] == 3:
            merge_pull_request(pr)
        print(pr["state"])
    elif args[:2] == ["release", "create"] and "publish" in FAIL:
        fail("HTTP 500")
    if pr:
        path.write_text(json.dumps(pr))


def quiet(args):
    pass


TOOLS = {f.__name__: f for f in (xcodebuild, xcrun, xcodegen, security, codesign, hdiutil,
                                 osascript, curl, minisign, ditto, uname, gh)}
TOOLS.update(spctl=quiet, sleep=quiet)
LINUX_TOOLS = {"sed": sed, "plistbuddy": plistbuddy}

if __name__ == "__main__":
    tool, arguments = sys.argv[1], sys.argv[2:]
    with open(STATE / "calls.jsonl", "a") as log:
        log.write(json.dumps([tool, *arguments]) + "\n")
    {**TOOLS, **LINUX_TOOLS}[tool](arguments)
