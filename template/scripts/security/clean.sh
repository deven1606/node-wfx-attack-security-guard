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
