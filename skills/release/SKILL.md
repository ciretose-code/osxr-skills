---
name: release
description: Use when shipping a Developer ID signed macOS app to GitHub — bumping version/build, archiving, notarizing, stapling, packaging a DMG, signing checksums with minisign, or creating a GitHub release.
---

# Releasing to GitHub (Developer ID)

## Overview

`$T/release.sh` is the whole pipeline. `$T` =
`<this skill's base directory>/../../toolkit`. Requires osxr:setup (`osxr.json`
+ `~/.config/osxr/` credentials). Flags: `$T/release.sh --help`.

## Workflow

1. **Confirm the project has `osxr.json`.** If missing, run osxr:setup first.
2. **Working tree:** on `releaseBranch` (from config, usually `main`), clean, and
   synced with `origin`. The script enforces this — fix before retrying.
3. **Dry run (default):**
   ```sh
   $T/release.sh
   # optional marketing version:
   $T/release.sh 1.2
   ```
   Builds archive → Developer ID export → signature checks → DMG. Skips
   notarize, GitHub publish, and push. Show the user the DMG path. The version
   bump is reverted automatically on exit, so the tree is clean for `--apply`.
4. **Screenshots?** If README or release notes need fresh shots, osxr:screenshots
   before `--apply` (optional).
5. **Apply — only on the user's explicit go-ahead in this conversation.**
   ```sh
   $T/release.sh --apply
   # or:
   $T/release.sh 1.2 --apply
   ```
   Notarizes + staples the app, builds and signs the DMG, notarizes + staples the DMG,
   minisign-signs `SHA256SUMS`, commits the version bump (direct push, or a PR it opens and merges when the
   branch is protected), creates the
   GitHub release with DMG + checksums.

## What the script does

| Step | Dry run | `--apply` |
|---|---|---|
| Preflight (cert, team, branch, tools, minisign key) | yes | yes (+ notary profile) |
| Bump build (`versionSource`) | yes | yes |
| Tests if `runTests: true` | yes | yes |
| Archive + Developer ID export | yes | yes |
| codesign / hardened runtime checks | yes | yes |
| Notarize + staple `.app` | no | yes |
| DMG (Applications alias + optional background) | yes | yes |
| Sign the DMG (same certificate as the app) | yes | yes |
| Notarize + staple DMG | no | yes |
| SHA256SUMS + minisign | no | yes |
| Commit bump on `release/<tag>`, land it (push, or PR + merge), `gh release create` at the landed commit | no | yes |

## Version sources (`osxr.json` → `versionSource`)

- **`agvtool`** — `agvtool next-version`; optional `agvtool new-marketing-version`
- **`plist`** — bumps `infoPlist` CFBundleVersion (+ short version if passed)
- **`xcodegen`** — edits `projectYml`, runs `xcodegen generate`

Tag format: `v{MARKETING_VERSION}.{BUILD}`.

## Protected release branch (`releaseVia`)

If `releaseBranch` only accepts pull requests (GitHub: "Changes must be made through a pull
request"), the script handles it after notarization, so nothing is wasted. The bump is
committed on `release/<tag>`; with `releaseVia: "auto"` (default) the script tries a direct
push, and on rejection pushes the branch, opens a PR, merges it (`--merge`, then `--squash`,
`--rebase`; auto-merge if checks are pending) and waits for it to land. If a review is required,
merge the PR on GitHub while the script waits (`OSXR_PR_WAIT_SECONDS`, default 1800). The
release is then created against the merge commit's full SHA.

The tag always points at the source that was built. If `releaseBranch` moves on origin during the
build, the script stops before committing anything. If something lands just before the PR merges,
it tags the bump commit itself, or stops if a squash or rebase merge didn't keep that commit.

- `"pr"` — always use a PR (skip the direct push attempt).
- `"push"` — direct push only; fail if the branch is protected.

## Env overrides

- `NOTARY_PROFILE` — keychain profile name
- `MINISIGN_SECRET_KEY` — default `~/.config/osxr/minisign.key` (or `osxr.json` → `minisignSecretKey`)
- `minisignPublicKeyURL` in `osxr.json` — required for `--apply` (your published `.pub`, over `https://`). The script downloads it and checks the new signature against it before publishing
- `OSXR_PASSWORD_PROMPT` — `gui` (default) uses the minisign key password saved in the keychain as `osxr-minisign` (osxr:setup step 4), or asks for it in a macOS dialog if there is none or it does not work, and pipes it to minisign, so it works without a terminal; `terminal` skips the keychain and lets minisign prompt on the tty
- `OSXR_CONFIG` — path to `osxr.json` if not walking up from cwd
- `OSXR_PR_WAIT_SECONDS` — how long to wait for the bump PR to merge (default 1800)

## Common mistakes

| Symptom | Fix |
|---|---|
| `no osxr.json found` | osxr:setup |
| `no Developer ID Application certificate` | osxr:setup step 2 |
| `DEVELOPMENT_TEAM is empty` | local xcconfig (osxr:setup step 4) |
| `no notary keychain profile` | osxr:setup step 3; only required for `--apply` |
| `push declined … must be made through a pull request` | Handled by `releaseVia: auto` (PR route). Older script versions failed here after notarizing; update the plugin |
| Timed out waiting for the bump PR | Merge it on GitHub, then create the release by hand with the command the script printed (DMG + checksums are in `build/`) |
| `xcodebuild failed` | Read the log it names: `build/archive.log` or `build/export.log` |
| `does not verify with the public key` | The published `.pub` doesn't match your secret key: publish the right one or fix `minisignPublicKeyURL` |
| `changed on origin during the build` | Pull, then run the release again |
| `no commit there matches the DMG` | The bump landed but nothing was published: run the release again |
| `tag already exists` | bump already shipped, or failed mid-flight — inspect `git tag` / `gh release list` |
| Version bump left in the tree | Not expected: the script reverts it on a dry run, a failed test or any exit before the bump is committed. If an old script version left one, `git checkout --` the changed files (and `xcodegen generate` for xcodegen projects) |

## After a successful `--apply`

Paste the release URL (`gh release view <tag> --web`) for the user. Do not
retag or re-run `--apply` for the same build without an explicit request.
