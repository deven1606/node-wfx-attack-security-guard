#!/usr/bin/env bash
# repo-guard installer. Copy this whole folder into a project, then run:
#     ./node-wfx-attack-security-guard/install.sh [--target /path/to/project] [--keep-folder]
# It distributes the kit into the project (scripts/, .githooks/, .github/), enables the git hooks,
# and scans. Re-running does a CLEAN reinstall: old kit files are removed first, then fresh ones copied
# (dependabot.yml is create-only so your edits are never overwritten). After a successful install this folder removes
# itself from the project (--keep-folder to keep it). Nothing else is deleted. A copy that lives
# outside the target project is never removed.
set -euo pipefail
HERE="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd -P)"
SRC="$HERE/template"
T=""; KEEP=0
while [ $# -gt 0 ]; do case "$1" in
  --target) T="${2:?}"; shift 2;;
  --keep-folder) KEEP=1; shift;;
  --remove-folder) shift;;  # now the default; still accepted
  -h|--help) sed -n '2,8p' "$0"; exit 0;;
  *) echo "unknown option: $1" >&2; exit 2;; esac; done
[ -d "$SRC" ] || { echo "✗ template/ not found next to install.sh"; exit 1; }
# Default target: the project that contains this folder.
T="${T:-$(git -C "$HERE/.." rev-parse --show-toplevel 2>/dev/null || true)}"
[ -n "$T" ] && git -C "$T" rev-parse --show-toplevel >/dev/null 2>&1 || { echo "✗ not inside a git repo (use --target)"; exit 1; }
T="$(git -C "$T" rev-parse --show-toplevel)"
[ "$T" = "$HERE" ] && { echo "✗ target is the repo-guard folder itself; copy it into a project first"; exit 1; }

# Clean reinstall: remove the previously installed kit files first (kit-only dirs wholesale, plus every
# other template file except the user-owned dependabot.yml), then copy fresh.
for dir in scripts/security .githooks semgrep-rules gitleaks; do
  [ -d "$T/$dir" ] && { rm -rf "$T/$dir"; echo "  - removed old $dir/"; }
done
new=0
while IFS= read -r rel; do
  s="$SRC/$rel"; d="$T/$rel"
  case "$rel" in .github/dependabot.yml) [ -e "$d" ] && continue;; esac
  rm -f "$d"
  mkdir -p "$(dirname "$d")"; cp "$s" "$d"; new=$((new+1)); echo "  + $rel"
  case "$rel" in scripts/*.sh|.githooks/*) chmod 755 "$d";; esac
done < <(cd "$SRC" && find . -type f ! -name .DS_Store | sed 's|^\./||' | sort)

git -C "$T" config core.hooksPath .githooks
echo "✓ $T: $new files installed (old ones removed first). Git hooks enabled."
if [ "$KEEP" = 0 ]; then
  case "$HERE" in "$T"/*) cd "$T"; rm -rf "$HERE"; echo "🗑  removed installer folder $HERE";; esac
fi
echo "▶ Scanning…"
(cd "$T" && ./scripts/security/guard.sh) || echo "⚠ Guard found issues in this project (see above). Nothing was deleted."
echo "Next: commit the new files; enable branch protection (see policies/branch-protection.md)."
