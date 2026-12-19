#!/usr/bin/env bash
# repo-guard-setup.sh — one-file installer/updater. Run inside (or point at) any git repo:
#   ./repo-guard-setup.sh                      # install/update in current repo
#   ./repo-guard-setup.sh /path/to/repo
#   ./repo-guard-setup.sh --keep               # do not delete this script afterwards
#   ./repo-guard-setup.sh --replace-hooks      # install even if the repo already uses other hooks
# A copy of this script placed inside the target repo deletes itself once installed.
# Safe to re-run: replaced files are backed up to .git/guard-backup/, other files are left alone.
set -euo pipefail
SELF="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd -P)/$(basename "${BASH_SOURCE[0]}")"
T=""; KEEP=0; FORCE=0
while [ $# -gt 0 ]; do case "$1" in -h|--help) sed -n '2,9p' "$0"; exit 0;; --keep) KEEP=1; shift;; --replace-hooks) FORCE=1; shift;; *) T="$1"; shift;; esac; done
T="${T:-$PWD}"
git -C "$T" rev-parse --show-toplevel >/dev/null 2>&1 || { echo "✗ $T is not a git repo"; exit 1; }
T="$(git -C "$T" rev-parse --show-toplevel)"
new=0; same=0
put() {  # put <relpath> <mode>; content on stdin
  local rel="$1" mode="$2" keep="${3:-}" tmp; tmp="$(mktemp)"; cat > "$tmp"
  if [ -n "$keep" ] && [ -e "$T/$rel" ]; then same=$((same+1)); rm -f "${tmp:?}"; return; fi  # user-owned: never overwrite
  mkdir -p "$T/$(dirname "$rel")"
  if [ -f "$T/$rel" ] && ! cmp -s "$tmp" "$T/$rel"; then save "$rel"; fi
  rm -f "${T:?}/${rel:?}"; new=$((new+1)); echo "  + $rel"
  mv "$tmp" "$T/$rel"; chmod "$mode" "$T/$rel"
}
echo "▶ repo-guard → $T"
# Refuse to silently disable hooks the project already uses (Husky, .git/hooks, own .githooks).
if [ "$FORCE" = 0 ]; then
  why=""
  hp="$(git -C "$T" config core.hooksPath || true)"
  [ -n "$hp" ] && [ "$hp" != ".githooks" ] && why="core.hooksPath is '$hp'"
  gd="$(cd "$T" && cd "$(git rev-parse --git-common-dir)" && pwd)"
  if [ -z "$hp" ] && [ -n "$(find "$gd/hooks" -type f ! -name '*.sample' 2>/dev/null)" ]; then why="there are hooks in .git/hooks"; fi
  for h in pre-commit pre-push pre-merge-commit post-merge post-commit; do
    [ -f "$T/.githooks/$h" ] && ! grep -q 'scripts/security/' "$T/.githooks/$h" && why=".githooks/$h is your own hook"
  done
  if [ -n "$why" ]; then
    echo "✗ $why. Installing would stop your existing hooks from running; nothing was changed." >&2
    echo "  Re-run with --replace-hooks to install anyway, then move what you need into .githooks." >&2
    exit 1
  fi
fi
backup="$(git -C "$T" rev-parse --absolute-git-dir)/guard-backup/$(date +%Y%m%d-%H%M%S)-$$"
save() {  # save <relpath>: keep a copy of a file that is about to be replaced
  mkdir -p "$backup/$(dirname "$1")"; cp "$T/$1" "$backup/$1"; echo "  ~ backed up $1 to $backup"
}
put '.githooks/post-commit' 755  <<'RG_EOF_1'
#!/usr/bin/env bash
# AFTER every commit, including `git commit --no-verify`, which skips pre-commit.
# Checks only what this commit changed. If it fails, moves the branch back to where it was before
# the commit (also correct for --amend). Your changes stay staged.
# Opt out (warn only): GUARD_AUTOUNDO=0
root="$(git rev-parse --show-toplevel)"
cd "$root"
./scripts/security/guard.sh --commit && exit 0

sha="$(git log -1 --format=%h)"
gitdir="$(git rev-parse --git-dir)"
echo "" >&2
echo "🚨 Commit $sha failed repo-guard (likely made with --no-verify, which skips pre-commit)." >&2
if [ "${GUARD_AUTOUNDO:-1}" = "0" ] || [ -d "$gitdir/rebase-merge" ] || [ -d "$gitdir/rebase-apply" ] \
  || git rev-parse -q --verify HEAD^2 >/dev/null || ! git rev-parse -q --verify 'HEAD@{1}' >/dev/null; then
  echo "   Not undone automatically (merge, rebase, first commit or GUARD_AUTOUNDO=0)." >&2
  echo "   Do NOT push it until fixed." >&2
else
  git reset -q --soft 'HEAD@{1}'
  echo "   ↩ Commit undone. Your changes are still staged. Fix the files above, then commit again." >&2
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
# Check the working tree, then exactly what is staged (the two can differ).
guard="$(git rev-parse --show-toplevel)/scripts/security/guard.sh"
"$guard" || exit 1
exec "$guard" --staged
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
# First check every commit about to leave this machine (credentials, key files, bad code),
# then run the full validation. Git passes the refs being pushed on stdin.
# If a commit is flagged and a human is at the keyboard, ask y/N whether to remove the flagged
# files from the UNPUSHED commits (purge.sh --unpushed: backup ref + quarantine copy kept, pushed
# history untouched). The push is then stopped once so you can review and push again.
# Opt out of the question: GUARD_ASK_REMOVE=0.
root="$(git rev-parse --show-toplevel)"
failed="$(mktemp)"; trap 'rm -f "${failed:?}"' EXIT
remote_name="${1:-}"
while read -r local_ref local_sha remote_ref remote_sha; do
  case "$local_sha" in *[!0]*) ;; *) continue ;; esac   # deleting a branch
  if git cat-file -e "$remote_sha^{commit}" 2>/dev/null; then
    commits="$(git rev-list "$remote_sha..$local_sha")"
  else
    commits="$(git rev-list "$local_sha" --not --remotes)"
  fi
  for c in $commits; do
    if ! GUARD_ASK_REMOVE=0 "$root/scripts/security/guard.sh" --commit "$c"; then
      echo "✗ push blocked: fix commit $(git log -1 --format='%h %s' "$c")" >&2
      printf '%s %s %s\n' "$local_ref" "$remote_sha" "$remote_ref" >> "$failed"
      break
    fi
  done
done
if [ -s "$failed" ]; then
  if [ "${GUARD_ASK_REMOVE:-1}" != "0" ] && [ -z "${CI:-}" ] && { : </dev/tty; } 2>/dev/null; then
    printf "\nRemove the flagged files from the unpushed commit(s) above? Originals are kept in .git/guard-quarantine/ and the old branch tip in refs/guard-backup/. [y/N] " >&2
    read -r reply </dev/tty || reply=""
    case "$reply" in
      y|Y|yes|YES)
        ok=1
        while read -r ref rsha _; do
          ( unset $(git rev-parse --local-env-vars); "$root/scripts/security/purge.sh" --unpushed "$ref" "$rsha" ) || ok=0
        done < "$failed"
        if [ "$ok" = 1 ]; then
          echo "Cleaned. This push is stopped (it still points at the old commits); the cleaned commits have not been sent yet." >&2
          printf "Push the cleaned branch(es) now? (review first with 'git log --stat'; no force needed) [y/N] " >&2
          read -r reply2 </dev/tty || reply2=""
          case "$reply2" in
            y|Y|yes|YES)
              while read -r ref _ rref; do
                ( unset $(git rev-parse --local-env-vars); git push "$remote_name" "$ref:$rref" ) >&2 \
                  && echo "✓ pushed ${ref#refs/heads/}" >&2 || echo "✗ push failed; run 'git push' yourself" >&2
              done < "$failed" ;;
            *) echo "Not pushed. When ready: git push" >&2 ;;
          esac
        fi
        ;;
    esac
  fi
  exit 1
fi
# The pushed commits are clean, so also remove suspicious files from every OTHER local branch.
# Each branch gets one removal commit; its old tip is kept as refs/guard-backup/<branch>/<time> and
# the files are quarantined in .git/guard-quarantine/. Nothing is pushed or rewritten.
# Set GUARD_PURGE_BRANCHES=0 to turn this off.
if [ "${GUARD_PURGE_BRANCHES:-1}" != "0" ]; then
  ( unset $(git rev-parse --local-env-vars); "$root/scripts/security/clean.sh" --all-branches --yes ) >&2 || true
fi
exec "$root/scripts/security/validate.sh"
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
# (`https://<token>@github.com/...`) is invisible to it. Check remotes separately:
#   git remote -v | grep -E '://[^@/]+@'
[extend]
useDefault = true

# Credential embedded in a URL (https://user:token@host), e.g. in a script, doc or env file.
[[rules]]
id = "credential-in-url"
description = "Password or token embedded in a URL"
regex = '''(?i)\b(?:https?|git|postgres(?:ql)?|mysql|redis|mongodb(?:\+srv)?|smtps?)://[^\s/:@'"<>$]*:([^\s/@'"<>${}]{8,})@'''
secretGroup = 1

# In a .env file, an empty value (API_KEY=) makes the generic rule pick up the next line's variable
# name as the "secret". Ignore a match that is only a name followed by nothing.
[[allowlists]]
description = "Empty env value followed by the next variable name"
regexes = ['''^[A-Z][A-Z0-9_]*=(""|'')?$''']

# A line containing "guard:allow" (same marker guard.sh honours) is a confirmed-fake value.
[[allowlists]]
description = "Lines marked guard:allow"
regexTarget = "line"
regexes = ['''guard:allow''']

# Findings already in OLD commits cannot be annotated. validate.sh offers to record them in
# .gitleaksignore (fingerprints, picked up automatically by gitleaks, locally and in CI).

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

Written for this kind of attack: an obfuscated JavaScript payload (hex-string array, self-defending
push/shift rotation, XOR/TextDecoder decode, `(global, require)` IIFE patching the module system),
committed under an extensionless filename and run by a `node <file> && ` prefix on `package.json`
scripts.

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
#   scripts/security/clean.sh --all-branches [--pull] [--yes]
#       # --pull first fetches and fast-forwards every local branch to its remote (remote-only branches
#       # become local; diverged ones are skipped), so the cleanup covers what is on the remote too.
#       # same, for EVERY local branch (dry run unless --yes). Each other branch gets one new commit
#       # that deletes the flagged files; its old tip is kept as refs/guard-backup/<branch>/<time>
#       # and the files are quarantined. The branch you have checked out is skipped (run clean.sh
#       # there). No history is rewritten and nothing is pushed; push the branches yourself.
#
# Scope: this only removes FILES the content-scanning rules in guard.sh/purge.sh flag (obfuscated
# code, hidden whitespace-padded payloads, the known obfuscator-payload shape, eval/child_process
# in config files, unexpected extensionless root files). It does NOT edit file contents — e.g. a
# `node init && ` prefix inside package.json is a guard.sh finding but not a file to remove; fix
# that by hand. Run scripts/security/guard.sh afterward to confirm nothing else is outstanding.
set -uo pipefail
root="$(git rev-parse --show-toplevel 2>/dev/null)" || { echo "✗ not inside a git repo" >&2; exit 1; }
cd "$root"
yes=0; allb=0; pull=0
for a in "$@"; do case "$a" in --yes|-y) yes=1 ;; --all-branches) allb=1 ;; --pull) pull=1 ;; *) echo "usage: scripts/security/clean.sh [--all-branches [--pull]] [--yes]" >&2; exit 2 ;; esac; done

if [ "$allb" -eq 1 ]; then
  common="$(cd "$(git rev-parse --git-common-dir)" && pwd -P)"
  stamp="$(date +%Y%m%d-%H%M%S)"
    checked_out="$(git worktree list --porcelain | sed -n 's|^branch refs/heads/||p')"
  changed=0
  if [ "$pull" -eq 1 ]; then
    # Bring every remote branch into its local branch first (fast-forward only, never a merge or reset).
    git fetch --all --prune -q || echo "! fetch failed; continuing with what is already local" >&2
    cur="$(git symbolic-ref -q --short HEAD || true)"
    while read -r ref; do
      br="${ref#refs/remotes/*/}"; [ "$br" = "HEAD" ] && continue
      if ! git show-ref -q --verify "refs/heads/$br"; then
        git branch -q --track "$br" "$ref" && echo "+ $br: created from $ref" >&2; continue; fi
      if git merge-base --is-ancestor "refs/heads/$br" "$ref"; then
        [ "$(git rev-parse "refs/heads/$br")" = "$(git rev-parse "$ref")" ] && continue
        if [ "$br" = "$cur" ]; then git merge -q --ff-only "$ref" && echo "↓ $br: updated" >&2 || echo "! $br: could not fast-forward (local changes?)" >&2
        elif printf '%s\n' "$checked_out" | grep -qxF -- "$br"; then echo "! $br: checked out in another worktree, not updated" >&2
        else git update-ref "refs/heads/$br" "$ref" && echo "↓ $br: updated" >&2; fi
      elif ! git merge-base --is-ancestor "$ref" "refs/heads/$br"; then
        echo "! $br: local and remote have diverged, not updated (resolve by hand)" >&2
      fi
    done < <(git for-each-ref --format='%(refname)' refs/remotes)
  fi
  for br in $(git for-each-ref --format='%(refname:short)' refs/heads); do
    if printf '%s\n' "$checked_out" | grep -qxF -- "$br"; then
      echo "- $br: checked out here/in a worktree, skipped (run clean.sh inside it)" >&2; continue; fi
    export GUARD_QUARANTINE="$common/guard-quarantine/$stamp/$br"
    wt="$(mktemp -d)"
    git worktree add -q --detach "$wt" "refs/heads/$br" || { rm -rf "$wt"; continue; }
    out="$(cd "$wt" && "$root/scripts/security/purge.sh" --all $( [ "$yes" -eq 1 ] && echo --yes ) 2>&1)"
    if [ -n "$out" ]; then
      echo "== $br ==" >&2; printf '%s\n' "$out" >&2
      if [ "$yes" -eq 1 ] && ! git -C "$wt" diff --cached --quiet; then
        old="$(git rev-parse "refs/heads/$br")"
        git -C "$wt" -c user.name="repo-guard" -c user.email="repo-guard@localhost" \
          commit -q --no-verify -m "security: remove suspicious files (repo-guard)" \
          && git update-ref "refs/heads/$br" "$(git -C "$wt" rev-parse HEAD)" "$old" \
          && git update-ref "refs/guard-backup/$br/$stamp" "$old" \
          && { echo "   committed on $br; previous tip kept as refs/guard-backup/$br/$stamp" >&2; changed=$((changed+1)); }
      fi
    fi
    git worktree remove --force "$wt"
  done
  [ "$yes" -eq 1 ] || echo "(dry run — re-run with --all-branches --yes)" >&2
  [ "$yes" -eq 1 ] && echo "Done: $changed branch(es) updated. Restore one with: git branch -f <branch> refs/guard-backup/<branch>/$stamp. Push the branches yourself." >&2
  exit 0
fi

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
# Usage: scripts/security/guard.sh            scan the working tree (exit 1 on any finding)
#        scripts/security/guard.sh --staged   scan what is staged, as it will be committed
#        scripts/security/guard.sh --commit [rev]   scan the files changed by a commit (default HEAD)
# --staged and --commit also refuse credentials and key/backup files. A line containing
# "guard:allow" is exempt, for confirmed fake values.
set -uo pipefail
SELF="$(cd "$(dirname "$0")" && pwd -P)/$(basename "$0")"
cd "$(git rev-parse --show-toplevel 2>/dev/null || echo "$(dirname "$0")/../..")"
ROOT="${GUARD_SHOW_ROOT:-$PWD}"   # path shown in messages

# The files on disk can differ from what is staged or committed, so --staged/--commit copy that
# exact content into a throwaway repo and run the content checks on it.
case "${1:-}" in
  --staged|--commit)
    snap="$(mktemp -d)" || exit 1
    trap 'rm -rf "${snap:?}"' EXIT
    at="${2:-HEAD}"
    if [ "$1" = "--staged" ]; then
      rev=""; list() { git diff --cached --name-only -z --diff-filter=ACMRT; }
    elif git rev-parse -q --verify "$at^1" >/dev/null; then
      rev="$at"; list() { git diff --name-only -z --diff-filter=ACMRT "$at^1" "$at"; }
    else
      rev="$at"; list() { git diff-tree --root -r --no-commit-id --name-only -z "$at"; }
    fi
    while IFS= read -r -d '' f; do
      mkdir -p "$snap/$(dirname "$f")"
      git show "$rev:$f" > "$snap/$f" 2>/dev/null || rm -f "$snap/$f"   # submodules (gitlinks) have no content: leave no empty placeholder file to be flagged
    done < <(list)
    (
      unset $(git rev-parse --local-env-vars)   # hooks export GIT_DIR/GIT_INDEX_FILE
      cd "$snap" && git init -q && git add -A -f . \
        && GUARD_CONTENT_ONLY=1 GUARD_ASK_REMOVE=0 GUARD_SHOW_ROOT="$ROOT" "$SELF"
    )
    exit $?
    ;;
esac

bad=0
flag() { echo "✗ $1" >&2; bad=1; }

if [ -z "${GUARD_CONTENT_ONLY:-}" ]; then   # repo/clone settings, not file content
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
    elif [ ! -x ".githooks/$h" ] && ! git ls-files -s ".githooks/$h" 2>/dev/null | grep -qE '^100755'; then
      flag "$ROOT/.githooks/$h exists but isn't executable — run: git update-index --chmod=+x .githooks/$h"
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

# 3c. Build output, public/ and *.min.js are skipped above because minified code trips the other
# checks. Still catch the obfuscator payload there: require its rotation loop plus two more markers.
while IFS= read -r f; do
  [ -f "$f" ] || continue
  grep -qE "\['push'\]\([A-Za-z_$][A-Za-z0-9_$]*\['shift'\]\(\)\)" "$f" || continue
  hits=1
  grep -qE 'new TextDecoder\(\)' "$f" && hits=$((hits+1))
  grep -qE 'new Uint8Array\(' "$f" && hits=$((hits+1))
  grep -qE '\(global,\s*(require|module|exports)' "$f" && hits=$((hits+1))
  grep -qE 'typeof module' "$f" && hits=$((hits+1))
  [ "$hits" -ge 3 ] && flag "$ROOT/$f: matches known obfuscator-payload shape"
done < <(git ls-files -co --exclude-standard 2>/dev/null \
  | grep -E '(^|/)(dist|build|public|vendor)/|\.min\.js$' | grep -vE '(^|/)(node_modules|\.next)/|^(node-wfx-attack-security-guard/)?dist/repo-guard-setup\.sh$')

# 4. Unknown extensionless/executable-looking files in repo root.
ALLOW='LICENSE|LICENCE|README|Makefile|Dockerfile|Procfile|NOTICE|AUTHORS|CHANGELOG|Gemfile|Rakefile|Justfile'
while IFS= read -r f; do
  [ -f "$f" ] || continue
  case "$f" in *.*|.*) continue;; esac
  echo "$f" | grep -qE "^($ALLOW)$" || flag "$ROOT/$f: unexpected extensionless file in repo root"
done < <(git ls-files -co --exclude-standard | grep -v /)

# 5. package.json checks, including the ones in sub-folders (monorepos).
while IFS= read -r p; do
  [ -f "$p" ] || continue
  grep -nE '"(preinstall|install|postinstall|prepare|prepublish)"[[:space:]]*:' "$p" >/dev/null \
    && flag "$ROOT/$p: install lifecycle script present"
  grep -nE '"(dev|build|start|test|lint)"[[:space:]]*:[[:space:]]*"([^"]*[^A-Za-z0-9_."-])?(node|sh|bash)[[:space:]]+[^-"[:space:]][^";&|]*(&&|;)' "$p" >/dev/null \
    && flag "$ROOT/$p: dev/build/start/test/lint runs an extra 'node <file>' step first"
  grep -nE '"(dev|build|start|test|lint)"[[:space:]]*:[[:space:]]*"[^"]*node[[:space:]][^"]*(-r|--require|--import)[[:space:]=]+\.' "$p" >/dev/null \
    && flag "$ROOT/$p: dev/build/start/test/lint preloads a local file into node"
  grep -nE '"[^"]+"[[:space:]]*:[[:space:]]*"(git\+|git://|github:|https?://)' "$p" \
    | grep -vE '"(homepage|url|web|repository|bugs|funding)"[[:space:]]*:' >/dev/null \
    && flag "$ROOT/$p: dependency installed from git/URL instead of the registry"
  grep -nE '"[^"]+"[[:space:]]*:[[:space:]]*"[^"]*((curl|wget|base64)[[:space:]]|\|[[:space:]]*(sh|bash)([^A-Za-z]|"))' "$p" >/dev/null \
    && flag "$ROOT/$p: scripts use curl/wget/base64/pipe-to-shell"
done < <(git ls-files -co --exclude-standard 2>/dev/null | grep -E '(^|/)package\.json$' | grep -vE '(^|/)(node_modules|\.next)/')

# 6. CI/hook files must not download-and-run.
while IFS= read -r f; do
  [ -f "$f" ] || continue
  grep -nE 'curl[^|]*\|[[:space:]]*(sh|bash)|wget[^|]*\|[[:space:]]*(sh|bash)|base64[[:space:]]+(-d|--decode)' "$f" >/dev/null \
    && flag "$ROOT/$f: downloads and executes remote code"
done < <(git ls-files -co --exclude-standard .github .githooks 2>/dev/null)

# 7. Traces of this malware family: propagation scripts, and .gitignore entries added to hide them.
while IFS= read -r f; do
  flag "$ROOT/$f: known malware propagation script"
done < <(git ls-files -co 2>/dev/null | grep -E '(^|/)(config|temp_auto_push)\.bat$')
[ -f .gitignore ] && tr -d '\r' < .gitignore | grep -qxE '(config|temp_auto_push)\.bat' \
  && flag "$ROOT/.gitignore: hides config.bat / temp_auto_push.bat (this infects the machine that committed it)"

# 8. Environment files must never be committed or staged (.env.example is the only exception).
while IFS= read -r f; do
  flag "$ROOT/$f: env file is tracked by git — run: git rm --cached $f (then rotate its secrets)"
done < <(git ls-files 2>/dev/null | grep -E '(^|/)\.env(\.[^/]+)?$' | grep -vE '\.(example|sample|template)$')

# 9. Files that look like fonts/images but contain code, and editor tasks that run on folder open.
while IFS= read -r f; do
  [ -f "$f" ] || continue
  grep -aqE 'createRequire|child_process|_0x[0-9a-f]{4,}|global\[.{1,12}\][[:space:]]*=' "$f" \
    && flag "$ROOT/$f: binary-named file contains JavaScript"
done < <(git ls-files -co --exclude-standard 2>/dev/null | grep -iE '\.(woff2?|ttf|otf|eot|png|jpe?g|ico)$')
[ -f .vscode/tasks.json ] && grep -qE '"runOn"[[:space:]]*:[[:space:]]*"folderOpen"' .vscode/tasks.json \
  && flag "$ROOT/.vscode/tasks.json: task runs automatically when the folder is opened"

# 10. Credentials, and files that usually hold them, in what is being committed or pushed. Only the
# changed files are checked, so an old value elsewhere does not block every commit. Values are never
# printed. Pattern matching catches common shapes only; gitleaks is the fuller scan.
if [ -n "${GUARD_CONTENT_ONLY:-}" ]; then
  name='(SECRET|PASSWORD|PASSWD|API_?KEY|TOKEN|PRIVATE_KEY|ACCESS_KEY|ENCRYPTION_KEY)[A-Z0-9_]*'
  secrets="AKIA[0-9A-Z]{16}"
  secrets="$secrets|-----BEGIN [A-Z ]*PRIVATE KEY-----"
  secrets="$secrets|gh[pousr]_[A-Za-z0-9]{36}|github_pat_[A-Za-z0-9_]{50,}|xox[baprs]-[A-Za-z0-9-]{20,}|AIza[0-9A-Za-z_-]{35}"
  secrets="$secrets|(^|[^A-Za-z0-9_-])sk-[A-Za-z0-9_-]{15,}"
  secrets="$secrets|$name[\"']?[[:space:]]*[:=][[:space:]]*[\"'][^\"' \$<{]{16,}[\"']"
  secrets="$secrets|^(export )?[A-Z0-9_]*$name=[A-Za-z0-9+/_=-]{32,}[[:space:]]*$"
  secrets="$secrets|(postgres(ql)?|mysql|mongodb(\+srv)?|redis|amqp|https?)://[^/:@[:space:]\"'<>$]+:[^/@[:space:]\"'<>$\{]{8,}@"
  while IFS= read -r f; do
    [ -f "$f" ] || continue
    case "$f" in
      *.pem|*.key|*.p12|*.pfx|*.bak|*.backup|*.dump|id_rsa|*/id_rsa|id_ed25519|*/id_ed25519)
        flag "$ROOT/$f: key or backup file — do not commit it (git rm --cached \"$f\")" ;;
    esac
    for n in $(grep -nIE -e "$secrets" "$f" | grep -v 'guard:allow' | cut -d: -f1); do
      flag "$ROOT/$f:$n: looks like a credential"
    done
  done < <(git ls-files | grep -vE '(^|/)node_modules/|package-lock\.json$|yarn\.lock$|pnpm-lock\.yaml$|^(semgrep-rules|gitleaks)/')
fi

if [ "$bad" -ne 0 ]; then
  echo "" >&2; echo "repo-guard FAILED. Review the files above; do not run install/build until resolved." >&2
  # Offer removal only when a human is at the keyboard and there is something clean.sh can actually
  # remove. Many findings (.env, package.json, git remote) have to be fixed by hand. The files are
  # named before asking, because removal covers the whole tree. Opt out: GUARD_ASK_REMOVE=0.
  if [ "${GUARD_ASK_REMOVE:-1}" != "0" ] && [ -z "${CI:-}" ] && [ -z "${GITHUB_ACTIONS:-}" ] && { : </dev/tty; } 2>/dev/null; then
    removable="$("$ROOT/scripts/security/purge.sh" --all 2>&1 | grep -E '^(would (remove|fix): |    )')"
    if [ -n "$removable" ]; then
      printf '%s\n' "$removable" >&2
      printf "Remove/fix the file(s) listed above? A copy of each original is kept in .git/guard-quarantine/. [y/N] " >&2
      read -r reply </dev/tty || reply=""
      case "$reply" in
        y|Y|yes|YES)
          "$ROOT/scripts/security/clean.sh" --yes
          echo "" >&2; echo "Re-scanning…" >&2
          GUARD_ASK_REMOVE=0 exec "$SELF"   # ask once only
          ;;
      esac
    else
      echo "Fix the findings above by hand; nothing can be removed or repaired automatically." >&2
    fi
  fi
  exit 1
fi
echo "✓ repo-guard: clean"
RG_EOF_13
put 'scripts/security/purge.sh' 755  <<'RG_EOF_14'
#!/usr/bin/env bash
# repo-guard purge: removes suspicious files. Every removed file is first copied (non-executable)
# to .git/guard-quarantine/<timestamp>/ so nothing is lost.
# Modes:  --index   (pre-merge-commit: files staged by the merge)
#         --merged  (post-merge: files changed between ORIG_HEAD and HEAD)
#         --all     (manual, via scripts/security/clean.sh: the WHOLE working tree, tracked + untracked)
#         --unpushed <branch-ref> [<remote-sha>]  (pre-push, after a y/N prompt: rewrite ONLY the commits
#                   that are not on the remote yet, so the flagged files are gone from them. The old tip is
#                   kept as refs/guard-backup/<branch>/<time>. Pushed history is never touched.)
#         --dir     (internal: used inside the rewrite above, works on the plain directory it runs in)
# Every mode only LISTS by default. A heuristic can flag legitimate code, so removal is opt-in:
#   --all --yes     remove (manual)
#   GUARD_PURGE=1   let the merge hooks remove and stage the deletion
#   GUARD_PURGE=0   silence the merge hooks
set -uo pipefail
mode="${1:---merged}"
[ "$mode" != "--all" ] && [ "${GUARD_PURGE:-}" = "0" ] && exit 0
if [ "$mode" = "--unpushed" ]; then
  ref="${2:-}"; base="${3:-}"
  cd "$(git rev-parse --show-toplevel)" || exit 1
  case "$ref" in refs/heads/*) ;; *) echo "✗ only branches can be cleaned (got '${ref:-none}')" >&2; exit 1 ;; esac
  if [ -n "$(git status --porcelain --untracked-files=no)" ] || [ -e "$(git rev-parse --git-dir)/MERGE_HEAD" ]; then
    echo "✗ uncommitted changes (or an unfinished merge) in the way; nothing was changed:" >&2
    git status --short --untracked-files=no | head -15 >&2
    echo "  Fix: git stash   (or commit them), then push again; afterwards: git stash pop" >&2; exit 1; fi
  if git cat-file -e "$base^{commit}" 2>/dev/null && [ -n "${base//0/}" ]; then range=("$ref" "^$base"); else range=("$ref" --not --remotes); fi
  [ -n "$(git rev-list "${range[@]}" | head -1)" ] || { echo "✗ no unpushed commits on $ref" >&2; exit 1; }
  stamp="$(date +%Y%m%d-%H%M%S)"; br="${ref#refs/heads/}"
  common="$(cd "$(git rev-parse --git-common-dir)" && pwd -P)"
  filter="$(mktemp)"; selfcopy="$(mktemp)"; trap 'rm -f "${filter:?}" "${selfcopy:?}"' EXIT
  cp "$0" "$selfcopy"; chmod +x "$selfcopy"   # the filter must not be replaceable by an old commit's copy
  printf '#!/usr/bin/env bash\nGUARD_QUARANTINE=%q exec %q --dir >/dev/null 2>&1\n' "$common/guard-quarantine/$stamp/$br" "$selfcopy" > "$filter"
  chmod +x "$filter"
  old="$(git rev-parse "$ref")"
  git update-ref "refs/guard-backup/$br/$stamp" "$old"
  ( unset $(git rev-parse --local-env-vars)
    FILTER_BRANCH_SQUELCH_WARNING=1 git filter-branch -f --prune-empty --tree-filter "$filter" -- "${range[@]}" >&2 ) \
    || { echo "✗ rewrite failed; restore with: git branch -f $br refs/guard-backup/$br/$stamp" >&2; exit 1; }
  git for-each-ref --format='%(refname)' refs/original | while read -r r; do git update-ref -d "$r"; done
  echo "✓ $br: unpushed commits rewritten without the flagged files. Previous tip: refs/guard-backup/$br/$stamp; removed files saved in $common/guard-quarantine/$stamp/$br/" >&2
  exit 0
fi
[ "$mode" = "--dir" ] || cd "$(git rev-parse --show-toplevel)"
ROOT="$PWD"
ALLOW='LICENSE|LICENCE|README|Makefile|Dockerfile|Procfile|NOTICE|AUTHORS|CHANGELOG|Gemfile|Rakefile|Justfile'
# Never purge the guard's own files or lockfiles/binaries/vendored dirs.
SKIP='(^|/)(node_modules|\.next|dist|build|public|vendor)/|^scripts/security/(guard|purge|validate|clean|rewrite-history)\.sh$|^\.githooks/|^(node-wfx-attack-security-guard/)?(template/)?(semgrep-rules|gitleaks)/|package-lock\.json$|yarn\.lock$|pnpm-lock\.yaml$|\.(png|jpe?g|gif|svg|ico|woff2?|ttf|pdf|map|min\.js)$'

yes=0
[ "$mode" != "--all" ] && [ "${GUARD_PURGE:-}" = "1" ] && yes=1
case "$mode" in
  --index)  list=$(git diff --cached --name-only --diff-filter=AM HEAD) ;;
  --merged) git rev-parse -q --verify ORIG_HEAD >/dev/null || exit 0
            list=$(git diff --name-only --diff-filter=AM ORIG_HEAD HEAD) ;;
  --all)    [ "${2:-}" = "--yes" ] && yes=1
            list=$(git ls-files -co --exclude-standard) ;;
  --dir)    yes=1
            # Speed: this runs once per rewritten commit, so first narrow the tree down with ONE recursive grep
            # (any file that can possibly trip reason()), plus root files and the two files that get repaired.
            list=$( { grep -rIlE --exclude-dir=node_modules --exclude-dir=.git -e '[[:space:]]{40,}[^[:space:]]' \
                        -e "'push'|TextDecoder|Uint8Array|typeof module|\(global,|child_process|eval[[:space:]]*\(|new[[:space:]]+Function|exec(Sync)?\(|spawn(Sync)?\(" . 2>/dev/null
                      find . -maxdepth 1 -type f
                      find . \( -name node_modules -o -name .git \) -prune -o -type f \( -name package.json -o -name .gitignore \) -print
                    } | sed 's|^\./||' | sort -u) ;;
  *) echo "usage: purge.sh --index|--merged|--all [--yes]|--unpushed <ref> [<remote-sha>]" >&2; exit 2 ;;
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

tracked() { [ "$mode" != "--dir" ] && git ls-files --error-unmatch -- "$1" >/dev/null 2>&1; }
if [ "$mode" = "--dir" ]; then q="${GUARD_QUARANTINE:?}"; else
q="${GUARD_QUARANTINE:-$(git rev-parse --git-common-dir | xargs -I{} sh -c 'cd "{}" && pwd -P')/guard-quarantine/$(date +%Y%m%d-%H%M%S)}"; fi
removed=0; found=0
while IFS= read -r f; do
  [ -n "$f" ] && [ -f "$f" ] || continue
  echo "$f" | grep -qE "$SKIP" && continue
  r=$(reason "$f"); [ -n "$r" ] || continue
  found=$((found+1))
  if [ "$yes" -ne 1 ]; then
    echo "would remove: $ROOT/$f — $r" >&2
    continue
  fi
  mkdir -p "$q/$(dirname "$f")" && cp -f "$f" "$q/$f.txt" && chmod 444 "$q/$f.txt"
  if tracked "$f"; then
    git rm -qf -- "$f"
  else
    rm -f -- "${f:?}"
  fi
  echo "🗑  removed $ROOT/$f — $r (copy: $q/$f.txt)" >&2
  removed=$((removed+1))
done <<< "$list"

# --all also repairs the two things that are not whole files: an extra `node <file> &&` step in
# package.json scripts, and .gitignore lines that hide config.bat / temp_auto_push.bat.
fixed=0
if [ "$mode" = "--all" ] || [ "$mode" = "--dir" ]; then
  while IFS= read -r f; do
    [ -f "$f" ] || continue
    case "$f" in */package.json|package.json) kind=pkg ;; .gitignore|*/.gitignore) kind=ign ;; *) continue ;; esac
    echo "$f" | grep -qE '(^|/)(node_modules|dist|build|vendor)/' && continue
    # .gitignore: only touch it when a bad entry is really there (grep -v would also add a final newline).
    [ "$kind" = ign ] && ! grep -qE '^(config|temp_auto_push)\.bat[[:cntrl:]]?$' "$f" && continue
    tmp="$(mktemp)"
    if [ "$kind" = pkg ]; then
      sed -E 's/("(dev|build|start|test|lint)"[[:space:]]*:[[:space:]]*")(node|sh|bash)[[:space:]]+[^-"[:space:]][^";&|]*(&&|;)[[:space:]]*/\1/g' "$f" > "$tmp"
    else
      grep -vE '^(config|temp_auto_push)\.bat[[:cntrl:]]?$' "$f" > "$tmp" || true
    fi
    if cmp -s "$f" "$tmp"; then rm -f "$tmp"; continue; fi
    found=$((found+1))
    if [ "$yes" -ne 1 ]; then
      echo "would fix: $ROOT/$f — $( [ "$kind" = pkg ] && echo "remove the extra 'node <file> &&' step from scripts" || echo "remove config.bat/temp_auto_push.bat entries" )" >&2
      diff "$f" "$tmp" | grep -E '^[<>]' | sed 's/^/    /' >&2
      rm -f "$tmp"; continue
    fi
    mkdir -p "$q/$(dirname "$f")" && cp -f "$f" "$q/$f.txt" && chmod 444 "$q/$f.txt"
    cat "$tmp" > "$f"; rm -f "$tmp"
    tracked "$f" && git add -- "$f"
    echo "🔧 fixed $ROOT/$f (original: $q/$f.txt)" >&2
    fixed=$((fixed+1))
  done <<< "$list"
fi

if [ "$yes" -ne 1 ]; then
  if [ "$found" -gt 0 ]; then
    echo "" >&2
    echo "$found suspicious file(s) found. Nothing removed. Review them, then run: scripts/security/clean.sh --yes" >&2
  fi
  exit 0
fi
if [ "$removed" -gt 0 ] || [ "$fixed" -gt 0 ]; then
  echo "repo-guard purge: removed $removed suspicious file(s), fixed $fixed$( [ "$mode" != "--all" ] && echo " brought in by the merge" )." >&2
  [ "$mode" = "--merged" ] && echo "   Deletions are staged — review, then 'git commit'." >&2
fi
exit 0
RG_EOF_14
put 'scripts/security/rewrite-history.sh' 755  <<'RG_EOF_15'
#!/usr/bin/env bash
# repo-guard rewrite-history: erases the known attack traces from EVERY commit of every local branch
# and tag, not only from the latest one. Traces: config.bat / temp_auto_push.bat files, their
# .gitignore entries, and an extra `node <file> &&` step in package.json scripts.
#
# THIS REWRITES HISTORY: every commit after the first bad one gets a new hash.
#   scripts/security/rewrite-history.sh          DRY RUN: lists the branches that contain traces
#   scripts/security/rewrite-history.sh --yes    rewrite local branches and tags
# Safety: refuses on a dirty tree or unfinished merge; saves every old tip as
# refs/guard-history-backup/<ref> (undo: git branch -f <branch> refs/guard-history-backup/heads/<branch>).
# It never pushes. Afterwards you must force-push yourself (see the message it prints), and
# teammates must re-clone or reset. Remote-only branches: fetch and check them out first
# (scripts/security/clean.sh --all-branches --pull does this part). Works only on what is local.
set -uo pipefail
root="$(git rev-parse --show-toplevel 2>/dev/null)" || { echo "✗ not inside a git repo" >&2; exit 1; }
cd "$root"
yes=0
case "${1:-}" in --yes|-y) yes=1 ;; "") ;; *) echo "usage: scripts/security/rewrite-history.sh [--yes]" >&2; exit 2 ;; esac

BAT='(^|/)(config|temp_auto_push)\.bat$'
# One line per branch/tag that has traces in its history.
traces() {
  git for-each-ref --format='%(refname)' refs/heads refs/tags | while read -r ref; do
    n=0
    git log "$ref" --diff-filter=AM --name-only --format= 2>/dev/null | grep -qE "$BAT" && n=1
    [ -z "$(git log "$ref" -G'^(config|temp_auto_push)\.bat' --format=%h -1 -- .gitignore '*/.gitignore' 2>/dev/null)" ] || n=1
    [ -z "$(git log "$ref" -G'"(dev|build|start|test|lint)"[[:space:]]*:[[:space:]]*"(node|sh|bash)[[:space:]]+[^-"[:space:]][^";&|]*(&&|;)' --format=%h -1 -- package.json '*/package.json' 2>/dev/null)" ] || n=1
    [ "$n" = 1 ] && echo "$ref"
  done
}

hit="$(traces)"
if [ -z "$hit" ]; then echo "✓ no attack traces found in the history of any local branch or tag."; exit 0; fi
echo "History with attack traces:" >&2; printf '  %s\n' $hit >&2
if [ "$yes" -ne 1 ]; then
  echo "" >&2; echo "(dry run — this rewrites history. To proceed: scripts/security/rewrite-history.sh --yes)" >&2; exit 0
fi

if [ -n "$(git status --porcelain --untracked-files=no)" ] || [ -e "$(git rev-parse --git-dir)/MERGE_HEAD" ]; then
  echo "✗ commit/stash your changes and finish any merge first; nothing was changed." >&2; exit 1
fi

# The per-commit filter lives outside the repo: scripts in old commits must not be able to replace it.
filter="$(mktemp)"; trap 'rm -f "${filter:?}"' EXIT
cat > "$filter" <<'FILTER'
#!/usr/bin/env bash
find . \( -name node_modules -o -name .git \) -prune -o -type f \( -name config.bat -o -name temp_auto_push.bat \) -exec rm -f {} + 2>/dev/null
find . \( -name node_modules -o -name .git \) -prune -o -type f -name package.json -print | while IFS= read -r f; do
  sed -E 's/("(dev|build|start|test|lint)"[[:space:]]*:[[:space:]]*")(node|sh|bash)[[:space:]]+[^-"[:space:]][^";&|]*(&&|;)[[:space:]]*/\1/g' "$f" > "$f.rg.tmp" && cat "$f.rg.tmp" > "$f"; rm -f "$f.rg.tmp"
done
find . \( -name node_modules -o -name .git \) -prune -o -type f -name .gitignore -print | while IFS= read -r f; do
  grep -vE '^(config|temp_auto_push)\.bat[[:cntrl:]]?$' "$f" > "$f.rg.tmp"; cat "$f.rg.tmp" > "$f"; rm -f "$f.rg.tmp"
done
exit 0
FILTER
chmod +x "$filter"

stamp="$(date +%Y%m%d-%H%M%S)"
git for-each-ref --format='%(refname) %(objectname)' refs/heads refs/tags | while read -r ref sha; do
  git update-ref "refs/guard-history-backup/${ref#refs/}" "$sha"
done
echo "Old tips saved under refs/guard-history-backup/. Rewriting (this can take a while)…" >&2
FILTER_BRANCH_SQUELCH_WARNING=1 git filter-branch -f --tree-filter "$filter" -- --branches --tags >&2 || { echo "✗ rewrite failed; your old branches are untouched or recoverable from refs/guard-history-backup/." >&2; exit 1; }
git for-each-ref --format='%(refname)' refs/original | while read -r r; do git update-ref -d "$r"; done   # filter-branch's own copy; ours is kept

left="$(traces)"
if [ -n "$left" ]; then echo "! traces still present in:" >&2; printf '  %s\n' $left >&2; else echo "✓ rewritten: no traces left in any local branch or tag." >&2; fi
cat >&2 <<MSG

Nothing was pushed. To replace the remote (this REWRITES the remote's history for everyone):
    git push --force-with-lease origin --all
    git push --force-with-lease origin --tags
Then tell every collaborator to re-clone (or 'git fetch && git reset --hard origin/<branch>') and
NOT to merge or push their old branches back, which would bring the history back.
Old objects stay on this machine until you drop the backup and run:
    git for-each-ref --format='%(refname)' refs/guard-history-backup | xargs -n1 git update-ref -d
    git reflog expire --expire=now --all && git gc --prune=now
Also ask the host (GitHub) to purge cached views of the old commits, and rotate any secret that was exposed.
MSG
RG_EOF_15
put 'scripts/security/validate.sh' 755  <<'RG_EOF_16'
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
    # Dummy/test values: record their fingerprints in .gitleaksignore so this (and CI) passes next time.
    # Only offered at a real terminal. Real secrets must be rotated and removed instead, never ignored.
    if [ -z "${CI:-}" ] && { : </dev/tty; } 2>/dev/null; then
      read -r -p "  Are ALL findings above dummy/test values? Mark them safe in .gitleaksignore? [y/N] " reply </dev/tty || reply="n"
      case "$reply" in
        y|Y|yes|YES)
          rep="$(mktemp)"
          gitleaks detect --source . --no-banner --redact "${cfg[@]}" --report-format json --report-path "$rep" >/dev/null 2>&1 || true
          fps="$(grep -oE '"Fingerprint": *"[^"]+"' "$rep" | sed -E 's/.*: *"(.*)"/\1/' | sort -u)"; rm -f "$rep"
          if [ -n "$fps" ]; then
            touch .gitleaksignore
            printf '%s\n' "$fps" | while read -r fp; do grep -qxF -- "$fp" .gitleaksignore || echo "$fp" >> .gitleaksignore; done
            echo "  ✓ $(printf '%s\n' "$fps" | wc -l | tr -d ' ') finding(s) recorded in .gitleaksignore."
            # CI reads the COMMITTED file, so suggest committing it now. Only .gitleaksignore is committed
            # (nothing else that is staged). The push in progress cannot include the new commit, so it
            # still stops here; run git push again.
            read -r -p "  Commit .gitleaksignore now? [y/N] " reply </dev/tty || reply="n"
            case "$reply" in
              y|Y|yes|YES)
                if ( unset $(git rev-parse --local-env-vars); git add -- .gitleaksignore \
                     && git commit -q -m "chore: allow dummy gitleaks findings" -- .gitleaksignore ); then
                  echo "  ✓ committed. Now run: git push"
                else
                  echo "  ✗ commit failed; run by hand: git add .gitleaksignore && git commit -m 'chore: allow dummy gitleaks findings'"
                fi ;;
              *) echo "  Not committed. CI needs it committed:  git add .gitleaksignore && git commit -m 'chore: allow dummy gitleaks findings' && git push" ;;
            esac
            exit 1
          fi ;;
      esac
    fi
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
  # --ignore-scripts also skips Prisma's client generation, so do that one step explicitly.
  if [ -x node_modules/.bin/prisma ]; then
    while IFS= read -r schema; do
      npx --no-install prisma generate --schema "$schema"
    done < <(git ls-files -co --exclude-standard | grep -E '(^|/)schema\.prisma$')
  fi
  # Build before type check and tests: in workspaces, packages import each other's build output.
  npm run --if-present build
  npx --no-install tsc --noEmit 2>/dev/null || { [ -f tsconfig.json ] && { echo "✗ type check failed"; exit 1; } || true; }
  npm run --if-present lint
  npm run --if-present test
fi
echo "✓ validate: all checks passed"
RG_EOF_16
put 'semgrep-rules/malicious-patterns.yml' 644  <<'RG_EOF_17'
# General-purpose dangerous-construct rules (AST-aware, JS/TS), complementing obfuscation-detection.yml.
# These catch legitimate-looking but risky code that an obfuscation-shape check wouldn't — and are not
# specific to one payload.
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
RG_EOF_17
put 'semgrep-rules/obfuscation-detection.yml' 644  <<'RG_EOF_18'
# Semgrep rules targeting the SHAPE of the obfuscated payload used in supply-chain attacks (javascript-
# obfuscator-style output), not instance-specific identifier names (those are randomized per build).
# `languages: [generic]` makes these apply to ANY file regardless of extension — the such
# payloads can have no extension at all, so JS/TS-only rules never saw it.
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
    # Markdown is prose, not executable code — exclude it so docs that *describe* this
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
RG_EOF_18
git -C "$T" config core.hooksPath .githooks
echo "✓ $new files installed, $same kept. Git hooks enabled (core.hooksPath=.githooks)."
# Remove this installer from the project. The kit's own source repo (it has build.sh + template/) keeps it.
if [ "$KEEP" = 0 ] && ! { [ -f "$T/build.sh" ] && [ -d "$T/template" ]; }; then
  case "$SELF" in "$T"/*) rm -f "${SELF:?}"; echo "🗑  removed installer $SELF";; esac
fi
echo "▶ Scanning…"
(cd "$T" && ./scripts/security/guard.sh) || echo "⚠ Guard found issues in this repo (see above). Nothing was deleted."
echo "Next: commit the new files; enable branch protection (see policies/branch-protection.md)."
