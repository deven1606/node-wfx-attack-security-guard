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
