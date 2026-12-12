#!/usr/bin/env bash
# repo-guard-setup.sh — one-file installer/updater. Run inside (or point at) any git repo:
#   ./repo-guard-setup.sh                      # install/update in current repo
#   ./repo-guard-setup.sh /path/to/repo
#   ./repo-guard-setup.sh --keep               # do not delete this script afterwards
# A copy of this script placed inside the target repo deletes itself once installed.
# Safe to re-run: old kit files are removed first, then reinstalled fresh.
set -euo pipefail
SELF="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd -P)/$(basename "${BASH_SOURCE[0]}")"
T=""; KEEP=0
while [ $# -gt 0 ]; do case "$1" in -h|--help) sed -n '2,8p' "$0"; exit 0;; --keep) KEEP=1; shift;; *) T="$1"; shift;; esac; done
T="${T:-$PWD}"
git -C "$T" rev-parse --show-toplevel >/dev/null 2>&1 || { echo "✗ $T is not a git repo"; exit 1; }
T="$(git -C "$T" rev-parse --show-toplevel)"
new=0; same=0
put() {  # put <relpath> <mode>; content on stdin
  local rel="$1" mode="$2" keep="${3:-}" tmp; tmp="$(mktemp)"; cat > "$tmp"
  if [ -n "$keep" ] && [ -e "$T/$rel" ]; then same=$((same+1)); rm -f "$tmp"; return; fi  # user-owned: never overwrite
  mkdir -p "$T/$(dirname "$rel")"
  rm -f "$T/$rel"; new=$((new+1)); echo "  + $rel"
  mv "$tmp" "$T/$rel"; chmod "$mode" "$T/$rel"
}
echo "▶ repo-guard → $T"
# Clean reinstall: remove previously installed kit files first.
for dir in scripts/security .githooks semgrep-rules gitleaks; do
  [ -d "$T/$dir" ] && { rm -rf "$T/$dir"; echo "  - removed old $dir/"; }
done
put '.githooks/post-commit' 755  <<'RG_EOF_1'
#!/usr/bin/env bash
# AFTER every commit — including one made with `git commit --no-verify`, which skips pre-commit.
# Git has no hook that runs BEFORE a commit exists that --no-verify doesn't also skip, so a bad
# commit can never be refused outright — that is true of every hook framework, not just this one.
# Instead: the moment it lands, this immediately UNDOES it (git reset --soft), so it never sticks.
# Nothing is lost — your changes stay staged exactly as they were, ready to fix and re-commit.
# Opt out (warn only, old behavior): GUARD_AUTOUNDO=0
root="$(git rev-parse --show-toplevel)"
cd "$root"
if ! ./scripts/security/guard.sh; then
  sha="$(git log -1 --format=%h)"
  echo "" >&2
  echo "🚨 Commit $sha failed repo-guard (likely made with --no-verify, which skips pre-commit)." >&2
  if [ "${GUARD_AUTOUNDO:-1}" = "0" ]; then
    echo "   GUARD_AUTOUNDO=0 — not undoing automatically. Do NOT push this commit until fixed." >&2
  elif git rev-parse --verify -q HEAD~1 >/dev/null 2>&1; then
    git reset --soft HEAD~1
    echo "   ↩ Commit undone automatically (git reset --soft HEAD~1). Nothing is lost — your" >&2
    echo "     changes are staged exactly as they were. Fix the files above, then re-commit." >&2
  else
    echo "   This is the repo's first commit, so it can't be auto-undone (no parent to reset to)." >&2
    echo "   Fix the files above, then: git commit --amend" >&2
  fi
fi
exit 0
RG_EOF_1
put '.githooks/post-merge' 755  <<'RG_EOF_2'
#!/usr/bin/env bash
# AFTER a merge/pull (incl. fast-forward): strip suspicious files that landed, then verify.
root="$(git rev-parse --show-toplevel)"
"$root/scripts/security/purge.sh" --merged
if ! "$root/scripts/security/guard.sh"; then
  echo "🚨 Merged code still fails repo-guard. Do NOT run npm install/dev/build. Undo: git reset --hard ORIG_HEAD" >&2
  exit 1
fi
RG_EOF_2
put '.githooks/pre-commit' 755  <<'RG_EOF_3'
#!/usr/bin/env bash
exec "$(git rev-parse --show-toplevel)/scripts/security/guard.sh"
RG_EOF_3
put '.githooks/pre-merge-commit' 755  <<'RG_EOF_4'
#!/usr/bin/env bash
# BEFORE the merge commit is created: strip suspicious files the merge brought in, then verify.
root="$(git rev-parse --show-toplevel)"
"$root/scripts/security/purge.sh" --index
exec "$root/scripts/security/guard.sh"
RG_EOF_4
put '.githooks/pre-push' 755  <<'RG_EOF_5'
#!/usr/bin/env bash
exec "$(git rev-parse --show-toplevel)/scripts/security/validate.sh"
RG_EOF_5
put '.github/dependabot.yml' 644 keep <<'RG_EOF_6'
version: 2
updates:
  - package-ecosystem: npm
    directory: /
    schedule: { interval: weekly }
  - package-ecosystem: github-actions
    directory: /
    schedule: { interval: weekly }
RG_EOF_6
put '.github/workflows/validate.yml' 644  <<'RG_EOF_7'
name: Validate
on:
  pull_request:          # BEFORE merge: PR into ANY branch must pass
  merge_group:           # BEFORE merge: final check in the merge queue
  push:                  # AFTER merge/push: re-verify on EVERY branch (no branch filter)
permissions:
  contents: read
jobs:
  guard:
    runs-on: ubuntu-latest
    steps:
      - uses: actions/checkout@v4
      - run: ./scripts/security/guard.sh
  scan:
    needs: guard
    runs-on: ubuntu-latest
    steps:
      - uses: actions/checkout@v4
        with:
          fetch-depth: 0
      - name: Secret scan (full history)
        run: >-
          docker run --rm -v "$PWD:/repo" ghcr.io/gitleaks/gitleaks:v8.30.1
          git /repo --config /repo/gitleaks/.gitleaks.toml --redact --no-banner
      - name: Static analysis
        run: |
          pipx run semgrep==1.187.0 scan --config semgrep-rules --metrics=off --error \
            --exclude semgrep-rules --exclude gitleaks --exclude node-wfx-attack-security-guard .
  validate:
    needs: guard
    runs-on: ubuntu-latest
    steps:
      - uses: actions/checkout@v4
      - uses: actions/setup-node@v4
        with:
          node-version: 22
      - run: ./scripts/security/validate.sh
  post-merge-alert:
    # Only after a push/merge on any branch: if anything failed, open an issue so it is not missed.
    if: ${{ failure() && github.event_name == 'push' }}
    needs: [guard, scan, validate]
    runs-on: ubuntu-latest
    permissions:
      issues: write
    steps:
      - env:
          GH_TOKEN: ${{ github.token }}
        run: |
          gh issue create --repo "${{ github.repository }}" \
            --title "Post-merge validation failed on ${GITHUB_REF_NAME} (${GITHUB_SHA::7})" \
            --body "Validation failed after merge. Run: ${{ github.server_url }}/${{ github.repository }}/actions/runs/${{ github.run_id }}"
RG_EOF_7
put 'gitleaks/.gitleaks.toml' 644  <<'RG_EOF_8'
# Gitleaks config: extend, don't replace, the built-in rule set.
# Run with: gitleaks detect --source . --config gitleaks/.gitleaks.toml
#
# KNOWN GAP (do not rely on this file alone): gitleaks scans committed file content and commit
# history. It does NOT scan `.git/config` — so a token embedded in a remote URL
# (`https://<token>@github.com/...`) is invisible to it. That exact issue was found in this
# incident by plain `git remote -v`, not by any scanner. Check remotes separately:
#   git remote -v | grep -E '://[^@/]+@'
[extend]
useDefault = true

# Credential embedded in a URL (https://user:token@host), e.g. in a script, doc or env file.
[[rules]]
id = "credential-in-url"
description = "Password or token embedded in a URL"
regex = '''(?i)\b(?:https?|git|postgres(?:ql)?|mysql|redis|mongodb(?:\+srv)?|smtps?)://[^\s/:@'"<>$]*:([^\s/@'"<>${}]{8,})@'''
secretGroup = 1

# To allowlist a confirmed-safe match later (gitleaks rejects an empty allowlist), uncomment and
# fill in at least one of commits/paths/regexes/stopwords — never add a real credential here:
# [[allowlists]]
# description = "Known-safe matches"
# regexes = ["example-placeholder-pattern-not-a-real-secret"]
RG_EOF_8
put 'policies/branch-protection.md' 644  <<'RG_EOF_9'
# Branch Protection Standard

Applies to `main`, `staging`, and any `production` branch. Set under GitHub → repo Settings →
Branches → add a rule (pattern `*` covers all branches at once if you want one rule for everything).

## Required settings
- [ ] **Require a pull request before merging** — no direct pushes to the protected branch.
- [ ] **Require approvals** — at least 1 independent approval (not the PR author).
- [ ] **Dismiss stale approvals when new commits are pushed.**
- [ ] **Require status checks to pass**: `guard`, `validate` (this kit's CI jobs — see
  `.github/workflows/validate.yml`). Add `gitleaks`/`semgrep` as separate jobs if you split them out.
- [ ] **Require conversation resolution before merging.**
- [ ] **Block force pushes.**
- [ ] **Disable branch deletion.**
- [ ] **Restrict who can bypass these rules** — ideally no one, including admins, for a repo that's
  had an incident.

## GitHub Free: what's actually available (don't assume otherwise)
- Branch protection rules and required status checks: **available on Free**, for public and private
  repos.
- Required reviews, dismiss-stale-reviews, conversation resolution: **available on Free.**
- Code owners (`CODEOWNERS`) + "require review from Code Owners": **available on Free.**
- CodeQL code scanning on the GitHub Security tab: free for **public** repos; on a **private** repo
  this needs GitHub Advanced Security (a paid add-on), so don't expect the Security tab to show
  findings on a private repo without it. This kit works around that by making Gitleaks/Semgrep/guard
  findings simply **fail the CI job** (a red ✗ on the check, blocking merge via required status
  checks) instead of relying on Security-tab integration.
- Organization-wide rulesets (one policy applied across many repos at once) are a **paid**
  GitHub Enterprise feature; on Free, branch protection is configured per repository.

## Protect the protection
- Add `.github/`, `scripts/`, `.githooks/`, and `package.json` to `CODEOWNERS` if you use one, so
  changes to the security tooling itself need review, not just application code.
- A compromise that can edit `.github/workflows/*.yml` or disable branch protection defeats
  everything else here — treat changes to those paths as at least as sensitive as production code.

## What this does not cover
Branch protection stops a *merge*; it doesn't stop a `--no-verify` commit from existing locally, or
a push to an *unprotected* branch. See `incident-response.md` for what local hooks can and can't do
about `--no-verify` specifically.
RG_EOF_9
put 'policies/credential-policy.md' 644  <<'RG_EOF_10'
# Credential Policy

## Rules
1. **No credentials in source code or committed `.env` files.** Use GitHub Actions Secrets /
   environment variables, not hardcoded values.
2. **No tokens in git remote URLs.** `https://<token>@github.com/...` puts the token in plaintext in
   `.git/config` on every clone — not scanned by Gitleaks or most tools (they scan commit content,
   not git config). Check with: `git remote -v | grep -E '://[^@/]+@'`. Use a credential helper
   (`git config credential.helper`) or an SSH key instead.
3. **No production secrets in frontend environment variables** (anything prefixed `NEXT_PUBLIC_`,
   `VITE_`, `REACT_APP_`, etc. ships to the browser — treat it as public).
4. **Prefer OIDC over long-lived cloud keys** where the provider supports it (AWS, GCP) — short-lived,
   scoped-per-job credentials that can't leak from a secrets store because there's nothing to steal.
5. **Rotate immediately, don't just remove, when a credential is found exposed** — in code, in a git
   remote URL, in CI logs, or anywhere else. Removing the value from the file doesn't revoke it; the
   old value is still valid (and often still in git history) until rotated at the provider.
6. **Never print a secret's value**, even partially/"redacted", in a report, log, or commit message —
   confirm it exists and where, not what it is.

## Detection in this kit
- `scripts/security/guard.sh` checks git remote URLs for embedded credentials (not covered by Gitleaks).
- Gitleaks (`gitleaks/.gitleaks.toml`, wired into `scripts/security/validate.sh`) scans file content across
  full commit history for common secret patterns — tokens, keys, private keys, etc.
- Neither tool is a substitute for the other; both run because they cover different things.

## If something is exposed
1. Rotate/revoke it at the source (GitHub → Settings → Developer settings → Tokens; AWS IAM console;
   the relevant provider's dashboard) — this always comes first, before cleanup.
2. Remove it from the current file/config.
3. Only rewrite git history (`git filter-repo`) if it needs to come out of old commits too — this is
   destructive to shared history, so confirm with whoever else has the repo cloned first, and expect
   to force-push + have everyone re-clone.
4. Check CI logs, build artifacts, and any place the value could have been echoed or cached.
RG_EOF_10
put 'policies/incident-response.md' 644  <<'RG_EOF_11'
# Incident Response Plan

Based on a real incident in this repo: an obfuscated JavaScript payload (javascript-obfuscator
output — hex-string array, self-defending push/shift rotation, XOR/TextDecoder-based decode,
`(global, require)` IIFE patching the module system) was repeatedly committed under extensionless
filenames (`init`, then renamed `test`) and wired to run automatically via `node init && ` prefixed
onto `package.json`'s `dev`/`build`/`start` scripts. A GitHub personal access token was also found
embedded in plaintext in the git remote URL.

## If repo-guard (or anything else) flags a suspicious file

1. **Do not run `npm install`, `npm run dev/build/start`, or anything else that executes repo code**
   until triaged. The whole point of this payload shape is to run the instant a normal dev command
   is typed.
2. **Read the file as data, never execute it.** `cat`/an editor/`Read` tool is fine; `node file`,
   `bash file`, `source file` are not.
3. **Preserve evidence before removing anything**: `scripts/security/clean.sh` (no `--yes`) lists findings
   without touching them; `scripts/security/clean.sh --yes` or the merge hooks quarantine a copy to
   `.git/guard-quarantine/<time>/` before deleting — never hand-delete without a copy first.
4. **Determine scope**: check `git log --oneline --all -- <path>` for every commit that touched the
   file, and `git log -1 --format='%an <%ae> %ad' <commit>` for who/when. A file that keeps coming
   back after removal usually means it's still referenced somewhere (an npm script, another hook,
   an editor auto-save/extension) — find and remove that reference too, not just the file.
5. **Check whether it already ran**: if any install/build/dev command executed while the payload was
   present, treat the local machine and any secrets/tokens available to that shell session as
   potentially exposed. Rotate them (see credential-policy.md) rather than assuming it's fine.
6. **Rewriting history** (`git filter-repo` or similar) removes the content from local history, but
   anything already pushed may still be reachable on the remote via old commit SHAs, forks, or PRs.
   A `git push --force-with-lease` after rewriting does not guarantee removal — ask GitHub support to
   purge truly sensitive history, and have every collaborator re-clone rather than pull.
7. **Credentials in a git remote URL** (`https://<token>@github.com/...`) are not caught by Gitleaks
   or most scanners (they scan file/commit content, not `.git/config`). Check with:
   `git remote -v | grep -E '://[^@/]+@'` — and if found, revoke the token and switch to a
   credential helper or SSH key rather than just editing the URL (editing it doesn't revoke it).

## What to do once contained
- Confirm `core.hooksPath` is `.githooks` and all 5 hook files exist and are executable
  (`scripts/security/guard.sh` checks this itself and will say so if not).
- Add branch protection requiring the `guard`/`validate` CI checks (see branch-protection.md) so
  the same thing can't land again even if local hooks are bypassed with `--no-verify`.
- Document what happened and how it was found — this file exists because that documentation is
  what turns a one-off cleanup into a repeatable response.

## Limits, stated plainly
This plan covers a single local repo investigated by hand. It does not cover server-side compromise
(a production EC2/PM2/Nginx host actually running compromised code) — that needs a separate,
infrastructure-specific response (rebuild from a known-clean image, rotate all credentials the host
had access to, don't assume individual file cleanup is sufficient once a server has actually run
untrusted code).
RG_EOF_11
put 'scripts/security/clean.sh' 755  <<'RG_EOF_12'
#!/usr/bin/env bash
# Manually scan the WHOLE working tree and remove any file repo-guard flags — content and file
# together. Every removed file is quarantined first (never truly lost): saved, non-executable, to
# .git/guard-quarantine/<time>/<path>.txt
#
# Usage:
#   scripts/security/clean.sh          # DRY RUN — lists what would be removed, removes nothing
#   scripts/security/clean.sh --yes    # actually removes the listed files (tracked ones are staged for commit)
#
# Scope: this only removes FILES the content-scanning rules in guard.sh/purge.sh flag (obfuscated
# code, hidden whitespace-padded payloads, the known obfuscator-payload shape, eval/child_process
# in config files, unexpected extensionless root files). It does NOT edit file contents — e.g. a
# `node init && ` prefix inside package.json is a guard.sh finding but not a file to remove; fix
# that by hand. Run scripts/security/guard.sh afterward to confirm nothing else is outstanding.
set -uo pipefail
root="$(git rev-parse --show-toplevel 2>/dev/null)" || { echo "✗ not inside a git repo" >&2; exit 1; }
cd "$root"
yes=0
case "${1:-}" in --yes|-y) yes=1 ;; "") ;; *) echo "usage: scripts/security/clean.sh [--yes]" >&2; exit 2 ;; esac

if [ "$yes" -eq 1 ]; then
  "$root/scripts/security/purge.sh" --all --yes
else
  "$root/scripts/security/purge.sh" --all
  echo "" >&2
  echo "(dry run — re-run as: scripts/security/clean.sh --yes)" >&2
fi
RG_EOF_12
put 'scripts/security/guard.sh' 755  <<'RG_EOF_13'
#!/usr/bin/env bash
# repo-guard: blocks hidden/obfuscated code and risky npm hooks. No dependencies.
# Usage: scripts/security/guard.sh   (exit 1 on any finding)
set -uo pipefail
cd "$(git rev-parse --show-toplevel 2>/dev/null || dirname "$0"/../..)"
ROOT="$PWD"

bad=0
flag() { echo "✗ $1" >&2; bad=1; }

# -1. Credentials embedded in a git remote URL (https://<token>@host/...). This is invisible to
# gitleaks and most scanners — they scan commit content, not .git/config — so it needs its own
# check. Never print the credential itself, even redacted-looking: only the remote name and host.
while IFS= read -r remote; do
  [ -n "$remote" ] || continue
  url="$(git remote get-url "$remote" 2>/dev/null)" || continue
  if printf '%s' "$url" | grep -qE '://[^@/[:space:]]+@'; then
    host="$(printf '%s' "$url" | sed -E 's#^[a-z]+://[^@/]+@##; s#/.*##')"
    flag "git remote '$remote' has a credential embedded in its URL (host: $host) — move it to a credential helper or SSH key, then: git remote set-url $remote <url-without-credential>"
  fi
done < <(git remote 2>/dev/null)

# 0. Hook wiring sanity. A renamed/deleted .githooks folder (or a hook file losing +x) makes
# EVERY other check in this file silently stop running on commit/push — git finds nothing at
# core.hooksPath and just does nothing, with no error. Catch that here instead.
REQUIRED_HOOKS="pre-commit pre-push pre-merge-commit post-merge post-commit"
if [ -d .githooks ]; then
  for h in $REQUIRED_HOOKS; do
    if [ ! -e ".githooks/$h" ]; then
      flag "$ROOT/.githooks/$h is missing — repo-guard's git hooks are broken (renamed or deleted?)"
    elif [ ! -x ".githooks/$h" ]; then
      flag "$ROOT/.githooks/$h exists but isn't executable — run: chmod +x .githooks/$h"
    fi
  done
else
  flag "$ROOT/.githooks not found in this repo — none of repo-guard's git hooks can run"
fi
# core.hooksPath is per-clone local config, not part of the repo, so this only makes sense
# outside CI (GitHub Actions always sets GITHUB_ACTIONS=true and never has it set anyway).
if [ -z "${GITHUB_ACTIONS:-}" ]; then
  hp="$(git config core.hooksPath 2>/dev/null || true)"
  [ "$hp" = ".githooks" ] || flag "git config core.hooksPath is '${hp:-<unset>}', not '.githooks' — local git hooks will NOT run until you fix it: git config core.hooksPath .githooks"
fi

# Files to scan: tracked + untracked (not ignored), text-ish only, no lockfiles/vendored.
# semgrep-rules/ and gitleaks/ are repo-guard's own detection-rule files — they intentionally
# CONTAIN the attack's pattern text (as regexes/docs), which otherwise self-trips check 3b below.
files() {
  git ls-files -co --exclude-standard 2>/dev/null \
  | grep -vE '(^|/)(node_modules|\.next|dist|build|public|vendor)/|package-lock\.json$|yarn\.lock$|pnpm-lock\.yaml$|\.(png|jpe?g|gif|svg|ico|woff2?|ttf|pdf|map|min\.js)$|^(node-wfx-attack-security-guard/)?(template/)?(semgrep-rules|gitleaks)/' \
  | while read -r f; do [ -f "$f" ] && echo "$f"; done
}

while read -r f; do
  # 2. Whitespace padding used to push code off-screen: padding right after a statement, or padding followed by
  #    200+ chars. Plain line length is not checked, and aligned comment tables are not flagged.
  grep -qE '([;{})][[:space:]]{40,}[^[:space:]/*]|[[:space:]]{40,}[^[:space:]].{200})' "$f" && flag "$ROOT/$f: 40+ whitespace chars followed by code (hidden-code trick)"
  # 3. Dangerous calls inside config/tooling files.
  case "$f" in
    *.config.*|*/.eslintrc*|*/.babelrc*|*.mjs|*.cjs)
      grep -nE 'child_process|eval[[:space:]]*\(|new[[:space:]]+Function|https?://[^"'"'"' ]*[?&]|\.exec(Sync)?\(|spawn(Sync)?\(' "$f" >/dev/null \
        && flag "$ROOT/$f: config file uses eval/child_process/exec/network" ;;
  esac
  # 3b. javascript-obfuscator-style decoder payload, in ANY file (not just config files).
  # Fingerprint is the *shape* of known malicious samples, not instance-specific identifier names
  # (those are randomized per build): a big hex-string array reached through the obfuscator's
  # self-defending ['push']('shift') array-rotation loop, decoded with a Uint8Array/XOR/TextDecoder
  # pipeline, and then written onto global/globalThis (or module) via a computed property name.
  hits=0
  grep -qE "\['push'\]\([A-Za-z_$][A-Za-z0-9_$]*\['shift'\]\(\)\)" "$f" && hits=$((hits+1))
  grep -qE 'new TextDecoder\(\)' "$f" && hits=$((hits+1))
  grep -qE 'new Uint8Array\(' "$f" && hits=$((hits+1))
  grep -qE "[.a-zA-Z'\"]match['\"]?\]?\(/\.\{1,2\}/g\)" "$f" && hits=$((hits+1))
  grep -qE '\(global,\s*(require|module|exports)' "$f" && hits=$((hits+1))
  grep -qE 'typeof module' "$f" && hits=$((hits+1))
  [ "$hits" -ge 3 ] && flag "$ROOT/$f: matches known obfuscator-payload shape (hex-array decoder + XOR/TextDecoder + global-patching IIFE) — $hits/6 markers"
done < <(files)

# 4. Unknown extensionless/executable-looking files in repo root.
ALLOW='LICENSE|LICENCE|README|Makefile|Dockerfile|Procfile|NOTICE|AUTHORS|CHANGELOG|Gemfile|Rakefile|Justfile'
for f in $(git ls-files -co --exclude-standard | grep -v / ); do
  [ -f "$f" ] || continue
  case "$f" in *.*|.*) continue;; esac
  echo "$f" | grep -qE "^($ALLOW)$" || flag "$ROOT/$f: unexpected extensionless file in repo root"
done

# 5. package.json checks.
if [ -f package.json ]; then
  grep -nE '"(preinstall|install|postinstall|prepare|prepublish)"[[:space:]]*:' package.json >/dev/null \
    && flag "$ROOT/package.json: install lifecycle script present"
  grep -nE '"(dev|build|start|test|lint)"[[:space:]]*:[^,]*node[[:space:]]+[^-"[:space:]][^"]*&&' package.json >/dev/null \
    && flag "$ROOT/package.json: dev/build/start/test/lint runs an extra 'node <file> &&' step first"
  grep -nE '"[^"]+"[[:space:]]*:[[:space:]]*"(git\+|git://|github:|https?://)' package.json >/dev/null \
    && flag "$ROOT/package.json: dependency installed from git/URL instead of the registry"
  grep -nE 'curl|wget|base64|\| *(sh|bash)' package.json >/dev/null \
    && flag "$ROOT/package.json: scripts use curl/wget/base64/pipe-to-shell"
fi

# 6. CI/hook files must not download-and-run.
for f in $(git ls-files -co --exclude-standard .github .githooks 2>/dev/null); do
  [ -f "$f" ] || continue
  grep -nE 'curl[^|]*\|[[:space:]]*(sh|bash)|wget[^|]*\|[[:space:]]*(sh|bash)|base64[[:space:]]+(-d|--decode)' "$f" >/dev/null \
    && flag "$ROOT/$f: downloads and executes remote code"
done

# 7. Traces of this malware family: propagation scripts, and .gitignore entries added to hide them.
for f in $(git ls-files -co 2>/dev/null | grep -E '(^|/)(config|temp_auto_push)\.bat$'); do
  flag "$ROOT/$f: known malware propagation script"
done
[ -f .gitignore ] && tr -d '\r' < .gitignore | grep -qxE '(config|temp_auto_push)\.bat' \
  && flag "$ROOT/.gitignore: hides config.bat / temp_auto_push.bat (this infects the machine that committed it)"

# 8. Environment files must never be committed or staged (.env.example is the only exception).
for f in $(git ls-files 2>/dev/null | grep -E '(^|/)\.env(\.[^/]+)?$' | grep -vE '\.(example|sample|template)$'); do
  flag "$ROOT/$f: env file is tracked by git — run: git rm --cached $f (then rotate its secrets)"
done

# 9. Files that look like fonts/images but contain code, and editor tasks that run on folder open.
for f in $(git ls-files -co --exclude-standard 2>/dev/null | grep -iE '\.(woff2?|ttf|otf|eot|png|jpe?g|ico)$'); do
  [ -f "$f" ] || continue
  grep -aqE 'createRequire|child_process|_0x[0-9a-f]{4,}|global\[.{1,12}\][[:space:]]*=' "$f" \
    && flag "$ROOT/$f: binary-named file contains JavaScript"
done
[ -f .vscode/tasks.json ] && grep -qE '"runOn"[[:space:]]*:[[:space:]]*"folderOpen"' .vscode/tasks.json \
  && flag "$ROOT/.vscode/tasks.json: task runs automatically when the folder is opened"

if [ "$bad" -ne 0 ]; then
  echo "" >&2; echo "repo-guard FAILED. Review the files above; do not run install/build until resolved." >&2
  # Offer to remove the suspicious FILE(s) right here — but only when a human is actually at the
  # keyboard to answer (never in CI, never when stdin/tty isn't available), and only once (a
  # declined or failed retry still exits 1 below, same as always). Not every finding above is a
  # removable file (e.g. a credential in the git remote URL, or a package.json script) — only
  # scripts/security/clean.sh's checks are; if removal doesn't clear everything, the re-scan says so
  # honestly instead of claiming success. Opt out: GUARD_ASK_REMOVE=0.
  if [ "${GUARD_ASK_REMOVE:-1}" != "0" ] && [ -z "${CI:-}" ] && [ -z "${GITHUB_ACTIONS:-}" ] && [ -r /dev/tty ]; then
    printf "Remove the suspicious file(s) now (each is quarantined to .git/guard-quarantine/<time>/ first — never deleted outright)? [y/N] " >&2
    read -r reply </dev/tty || reply=""
    case "$reply" in
      y|Y|yes|YES)
        "$ROOT/scripts/security/clean.sh" --yes
        echo "" >&2; echo "Re-scanning…" >&2
        exec "$0"
        ;;
    esac
  fi
  exit 1
fi
echo "✓ repo-guard: clean"
RG_EOF_13
put 'scripts/security/purge.sh' 755  <<'RG_EOF_14'
#!/usr/bin/env bash
# repo-guard purge: removes suspicious files. Every removed file is first copied (non-executable)
# to .git/guard-quarantine/<timestamp>/ so nothing is lost.
# Modes:  --index   (pre-merge-commit: files staged by the merge; deletion is staged for a follow-up commit)
#         --merged  (post-merge: files changed between ORIG_HEAD and HEAD; deletion is left staged)
#         --all     (manual, via scripts/security/clean.sh: the WHOLE working tree, tracked + untracked)
# --all is a DRY RUN by default (lists only) — pass --yes to actually remove. --index/--merged
# always remove (that's the point of running automatically from a hook).
# Disable auto modes with GUARD_PURGE=0.
set -uo pipefail
mode="${1:---merged}"
[ "$mode" != "--all" ] && [ "${GUARD_PURGE:-1}" = "0" ] && exit 0
cd "$(git rev-parse --show-toplevel)"
ROOT="$PWD"
ALLOW='LICENSE|LICENCE|README|Makefile|Dockerfile|Procfile|NOTICE|AUTHORS|CHANGELOG|Gemfile|Rakefile|Justfile'
# Never purge the guard's own files or lockfiles/binaries/vendored dirs.
SKIP='(^|/)(node_modules|\.next|dist|build|public|vendor)/|^scripts/security/(guard|purge|validate|clean)\.sh$|^\.githooks/|^(node-wfx-attack-security-guard/)?(template/)?(semgrep-rules|gitleaks)/|package-lock\.json$|yarn\.lock$|pnpm-lock\.yaml$|\.(png|jpe?g|gif|svg|ico|woff2?|ttf|pdf|map|min\.js)$'

yes=0
case "$mode" in
  --index)  list=$(git diff --cached --name-only --diff-filter=AM HEAD) ;;
  --merged) git rev-parse -q --verify ORIG_HEAD >/dev/null || exit 0
            list=$(git diff --name-only --diff-filter=AM ORIG_HEAD HEAD) ;;
  --all)    [ "${2:-}" = "--yes" ] && yes=1
            list=$(git ls-files -co --exclude-standard) ;;
  *) echo "usage: purge.sh --index|--merged|--all [--yes]" >&2; exit 2 ;;
esac

reason() {  # prints a reason if file $1 is suspicious
  local f="$1"
  case "$f" in */*) ;; *.*|.*) ;; *) echo "$f" | grep -qE "^($ALLOW)$" || { echo "unknown extensionless root file"; return; } ;; esac
  grep -qE '([;{})][[:space:]]{40,}[^[:space:]/*]|[[:space:]]{40,}[^[:space:]].{200})' "$f" && { echo "whitespace-padded hidden code"; return; }
  case "$f" in *.config.*|*.mjs|*.cjs|.eslintrc*|.babelrc*)
    grep -qE 'child_process|eval[[:space:]]*\(|new[[:space:]]+Function|\.exec(Sync)?\(|spawn(Sync)?\(' "$f" \
      && { echo "config file uses eval/child_process/exec"; return; } ;; esac
  # Known obfuscator-payload shape: hex-array decoder + self-defend rotation + XOR/TextDecoder + global write.
  local hits=0
  grep -qE "\['push'\]\([A-Za-z_$][A-Za-z0-9_$]*\['shift'\]\(\)\)" "$f" && hits=$((hits+1))
  grep -qE 'new TextDecoder\(\)' "$f" && hits=$((hits+1))
  grep -qE 'new Uint8Array\(' "$f" && hits=$((hits+1))
  grep -qE "[.a-zA-Z'\"]match['\"]?\]?\(/\.\{1,2\}/g\)" "$f" && hits=$((hits+1))
  grep -qE '\(global,\s*(require|module|exports)' "$f" && hits=$((hits+1))
  grep -qE 'typeof module' "$f" && hits=$((hits+1))
  [ "$hits" -ge 3 ] && { echo "matches known obfuscator-payload shape ($hits/6 markers)"; return; }
}

q="$(git rev-parse --absolute-git-dir)/guard-quarantine/$(date +%Y%m%d-%H%M%S)"
removed=0; found=0
while IFS= read -r f; do
  [ -n "$f" ] && [ -f "$f" ] || continue
  echo "$f" | grep -qE "$SKIP" && continue
  r=$(reason "$f"); [ -n "$r" ] || continue
  found=$((found+1))
  if [ "$mode" = "--all" ] && [ "$yes" -ne 1 ]; then
    echo "would remove: $ROOT/$f — $r" >&2
    continue
  fi
  mkdir -p "$q/$(dirname "$f")" && cp "$f" "$q/$f.txt" && chmod 444 "$q/$f.txt"
  if git ls-files --error-unmatch -- "$f" >/dev/null 2>&1; then
    git rm -qf -- "$f"
  else
    rm -f -- "$f"
  fi
  echo "🗑  removed $ROOT/$f — $r (copy: $q/$f.txt)" >&2
  removed=$((removed+1))
done <<< "$list"

if [ "$mode" = "--all" ] && [ "$yes" -ne 1 ]; then
  [ "$found" -gt 0 ] && echo "" >&2 && echo "$found suspicious file(s) found (dry run — nothing removed). Re-run with --yes to remove them." >&2
  exit 0
fi
if [ "$removed" -gt 0 ]; then
  echo "repo-guard purge: removed $removed suspicious file(s)$( [ "$mode" != "--all" ] && echo " brought in by the merge" )." >&2
  [ "$mode" = "--merged" ] && echo "   Deletions are staged — review, then 'git commit'." >&2
fi
exit 0
RG_EOF_14
put 'scripts/security/validate.sh' 755  <<'RG_EOF_15'
#!/usr/bin/env bash
# Full validation (push / PR / merge). Always runs guard first, before any npm code executes.
set -euo pipefail
cd "$(dirname "$0")/../.."
./scripts/security/guard.sh

# A human at a real local terminal may choose to push past a gitleaks/semgrep finding after
# reading it (e.g. a confirmed-safe dev-only value not yet allowlisted). CI/PR runs (no controlling
# terminal, or $CI set) always get the hard block below — there's nobody there to answer a prompt,
# and that's the check that must never be bypassable.
# Note: can't test stdin/stdout with `-t` here — git's pre-push hook pipes ref-update data on
# stdin, so stdin is never a TTY even when run from a normal interactive `git push`. Test
# /dev/tty directly instead, which reflects whether a real terminal is attached at all.
confirm_override() {
  if [ -z "${CI:-}" ] && { : </dev/tty; } 2>/dev/null; then
    read -r -p "  Push anyway despite the finding above? [y/N] " reply </dev/tty || reply="n"
    case "$reply" in
      y|Y|yes|YES) echo "  ⚠ Overridden by $(git config user.name 2>/dev/null || echo "unknown") — pushing anyway."; return 0 ;;
      *) return 1 ;;
    esac
  fi
  return 1
}

# Gitleaks: full commit-history secret scan. Open-source, free. Soft-skips if not installed on
# this machine (repo-guard doesn't require it, but uses it whenever present) — install with:
# brew install gitleaks (macOS) or see https://github.com/gitleaks/gitleaks#installing
if command -v gitleaks >/dev/null 2>&1; then
  cfg=(); [ -f gitleaks/.gitleaks.toml ] && cfg=(--config gitleaks/.gitleaks.toml)
  gitleaks detect --source . --no-banner --verbose "${cfg[@]}" || {
    echo "✗ gitleaks found a secret in history — see the file/line above.";
    confirm_override || { echo "Do not push until resolved."; exit 1; }
  }
else
  echo "⚠ gitleaks not installed — skipping secret-history scan (brew install gitleaks)"
fi

# Semgrep: custom obfuscation/malicious-pattern rules (local, offline, no registry login needed).
# Soft-skips if not installed. install: brew install semgrep
if command -v semgrep >/dev/null 2>&1 && [ -d semgrep-rules ]; then
  # Exclude the rule files themselves — their own descriptive text contains the pattern examples
  # they detect, which otherwise self-trips the generic-language rules.
  semgrep --config semgrep-rules --metrics=off --error --exclude semgrep-rules --exclude gitleaks --exclude node-wfx-attack-security-guard . || {
    echo "✗ semgrep found a high-risk pattern — see the file/line above.";
    confirm_override || { echo "Do not push until resolved."; exit 1; }
  }
elif ! command -v semgrep >/dev/null 2>&1; then
  echo "⚠ semgrep not installed — skipping static analysis (brew install semgrep)"
fi

if [ -f package.json ]; then
  if [ -f package-lock.json ]; then npm ci --ignore-scripts --no-audit --no-fund   # never fall back: a failing ci means the lockfile is wrong
  else npm install --ignore-scripts --no-audit --no-fund; fi
  npm audit --audit-level=high || echo "⚠ npm audit reported issues (not blocking)"
  npx --no-install tsc --noEmit 2>/dev/null || { [ -f tsconfig.json ] && { echo "✗ type check failed"; exit 1; } || true; }
  npm run --if-present lint
  npm run --if-present test
  npm run --if-present build
fi
echo "✓ validate: all checks passed"
RG_EOF_15
put 'semgrep-rules/malicious-patterns.yml' 644  <<'RG_EOF_16'
# General-purpose dangerous-construct rules (AST-aware, JS/TS), complementing obfuscation-detection.yml.
# These catch legitimate-looking but risky code that an obfuscation-shape check wouldn't — and are not
# specific to this incident's payload.
rules:
  - id: js-eval-use
    languages: [js, ts]
    severity: ERROR
    message: "eval() executes a string as code — a common vector for hiding/loading payloads. Avoid it."
    pattern: eval(...)

  - id: js-function-constructor
    languages: [js, ts]
    severity: ERROR
    message: "new Function(...) builds code from a string at runtime — functionally equivalent to eval()."
    pattern-either:
      - pattern: new Function(...)
      - pattern: Function(...)

  - id: js-child-process-dynamic-exec
    languages: [js, ts]
    severity: ERROR
    message: >-
      child_process exec()/execSync() with a non-literal command string risks running an
      attacker- or environment-controlled shell command. Verify $CMD cannot be influenced by
      untrusted input, or switch to execFile()/execFileSync() with an argument array.
    patterns:
      - pattern-either:
          - pattern: $CP.exec($CMD, ...)
          - pattern: $CP.execSync($CMD, ...)
      - metavariable-pattern:
          metavariable: $CMD
          patterns:
            - pattern-not: "\"...\""
            - pattern-not: "'...'"
            - pattern-not: "`...`"
      # $CP must plausibly be a child_process handle, not any other object with an .exec() method —
      # RegExp.prototype.exec($STR) is the common false positive this excludes (re.exec(x), /.../.exec(x)).
      - metavariable-regex:
          metavariable: $CP
          regex: (?i)^(child_process|childProcess|cp|proc|process_utils|processUtils)$

  - id: js-remote-code-download-and-run
    languages: [generic]
    severity: ERROR
    message: >-
      Downloads a remote URL and pipes it straight into a shell interpreter — runs whatever that
      URL returns at the time of execution, with no review possible. Never do this in a script,
      hook, or workflow that runs automatically.
    patterns:
      - pattern-regex: '(curl|wget)[^\n|]*\|\s*(sh|bash|zsh)\b'
    # Markdown is prose, not an executable script/hook/workflow — exclude it so docs that *describe*
    # this pattern (incident write-ups, this rule's own description, audit reports) don't self-trip.
    paths:
      exclude:
        - "*.md"
RG_EOF_16
put 'semgrep-rules/obfuscation-detection.yml' 644  <<'RG_EOF_17'
# Semgrep rules targeting the SHAPE of the obfuscated payload found in this incident (javascript-
# obfuscator-style output), not instance-specific identifier names (those are randomized per build).
# `languages: [generic]` makes these apply to ANY file regardless of extension — the actual
# malicious sample in this incident had no extension at all, so JS/TS-only rules never saw it.
# Same signatures as scripts/security/guard.sh's check 3b / scripts/security/purge.sh's reason(), as a second,
# independent detection path using an industry-standard scanner instead of only bash+grep.
rules:
  - id: obfuscator-selfdefend-push-shift-loop
    languages: [generic]
    severity: WARNING
    message: >-
      Array rotation via X['push'](Y['shift']()) is the "self-defending" loop javascript-obfuscator
      inserts around its string table. Legitimate code essentially never writes this. Review the
      full file.
    patterns:
      - pattern-regex: \['push'\]\([A-Za-z_$][A-Za-z0-9_$]*\['shift'\]\(\)\)

  - id: obfuscator-whitespace-hidden-code
    languages: [generic]
    severity: ERROR
    message: >-
      40+ consecutive whitespace characters immediately followed by code is the "push it off-screen"
      trick used to hide a payload below an editor's visible width. Review this file in full, not
      just what's visible.
    patterns:
      - pattern-regex: '([;{})][ \t]{40,}[^ \t\r\n/*]|[ \t]{40,}\S.{200})'

  - id: obfuscator-global-patching-iife
    languages: [generic]
    severity: ERROR
    message: >-
      An IIFE invoked directly as (global, require) / (global, module, exports) hands obfuscated code
      the real global object and module system from inside what looks like ordinary minified JS —
      seen in malicious payloads that patch `global`/`module` at load time. Treat as high-risk.
    patterns:
      - pattern-regex: \(global,\s*(require|module|exports)
    # Markdown is prose, not executable code — exclude it so docs that *describe* this incident's
    # payload shape (e.g. policies/incident-response.md) don't self-trip on the literal snippet.
    paths:
      exclude:
        - "*.md"

  - id: obfuscator-textdecoder-decode-pattern
    languages: [generic]
    severity: WARNING
    message: >-
      new TextDecoder() combined with a byte array is a common way to decode a hidden, hex/XOR-
      encoded payload at runtime. Not malicious by itself — check what it decodes and runs.
    patterns:
      - pattern-regex: new TextDecoder\(\)
RG_EOF_17
git -C "$T" config core.hooksPath .githooks
echo "✓ $new files installed (old ones removed first), $same kept. Git hooks enabled (core.hooksPath=.githooks)."
# Remove this installer from the project. The kit's own source repo (it has build.sh + template/) keeps it.
if [ "$KEEP" = 0 ] && ! { [ -f "$T/build.sh" ] && [ -d "$T/template" ]; }; then
  case "$SELF" in "$T"/*) rm -f "$SELF"; echo "🗑  removed installer $SELF";; esac
fi
echo "▶ Scanning…"
(cd "$T" && ./scripts/security/guard.sh) || echo "⚠ Guard found issues in this repo (see above). Nothing was deleted."
echo "Next: commit the new files; enable branch protection (see policies/branch-protection.md)."
