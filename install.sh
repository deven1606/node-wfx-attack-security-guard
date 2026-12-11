#!/usr/bin/env bash
# repo-guard installer. Copy this whole folder into a project, then run:
#     ./repo-guard/install.sh [--target /path/to/project] [--remove-folder]
# It distributes the kit into the project (scripts/, .githooks/, .github/), enables the git hooks,
# and scans. Re-running UPDATES an existing install (changed files get a .bak; dependabot.yml is
# create-only so your edits are never overwritten). Nothing is ever deleted from your project
# except, with --remove-folder, this repo-guard folder itself.
set -euo pipefail
HERE="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
SRC="$HERE/template"
T=""; RM=0
while [ $# -gt 0 ]; do case "$1" in
  --target) T="${2:?}"; shift 2;;
  --remove-folder) RM=1; shift;;
  -h|--help) sed -n '2,7p' "$0"; exit 0;;
  *) echo "unknown option: $1" >&2; exit 2;; esac; done
[ -d "$SRC" ] || { echo "✗ template/ not found next to install.sh"; exit 1; }
# Default target: the project that contains this folder.
T="${T:-$(git -C "$HERE/.." rev-parse --show-toplevel 2>/dev/null || true)}"
[ -n "$T" ] && git -C "$T" rev-parse --show-toplevel >/dev/null 2>&1 || { echo "✗ not inside a git repo (use --target)"; exit 1; }
T="$(git -C "$T" rev-parse --show-toplevel)"
[ "$T" = "$HERE" ] && { echo "✗ target is the repo-guard folder itself; copy it into a project first"; exit 1; }

new=0; upd=0; same=0
while IFS= read -r rel; do
  s="$SRC/$rel"; d="$T/$rel"; mkdir -p "$(dirname "$d")"
  if [ ! -e "$d" ]; then new=$((new+1)); echo "  + $rel"
  elif cmp -s "$s" "$d"; then same=$((same+1)); continue
  else case "$rel" in .github/dependabot.yml) same=$((same+1)); continue;; esac
       upd=$((upd+1)); cp "$d" "$d.bak"; echo "  ~ $rel (previous saved as $rel.bak)"; fi
  cp "$s" "$d"
  case "$rel" in scripts/*.sh|.githooks/*) chmod 755 "$d";; esac
done < <(cd "$SRC" && find . -type f ! -name .DS_Store | sed 's|^\./||' | sort)

git -C "$T" config core.hooksPath .githooks
echo "✓ $T: $new new, $upd updated, $same unchanged. Git hooks enabled."
echo "▶ Scanning…"
(cd "$T" && ./scripts/security/guard.sh) || echo "⚠ Guard found issues in this project (see above). Nothing was deleted."
if [ "$RM" = 1 ]; then rm -rf "$HERE" && echo "🗑  removed $HERE"; fi
echo "Next: commit the new files; enable branch protection (see repo-guard/README.md)."
