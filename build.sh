#!/usr/bin/env bash
# Generates the single-file installer dist/repo-guard-setup.sh from template/. Re-run after editing template/.
set -euo pipefail
cd "$(dirname "$0")"
mkdir -p dist
out=dist/repo-guard-setup.sh
{
cat <<'HEAD'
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
HEAD
i=0
while IFS= read -r rel; do
  i=$((i+1)); d="RG_EOF_$i"
  mode=644; case "$rel" in scripts/*.sh|.githooks/*) mode=755;; esac
  grep -q "^$d\$" "template/$rel" && { echo "delimiter clash in $rel" >&2; exit 1; }
  keep=""; case "$rel" in .github/dependabot.yml) keep=keep;; esac
  printf "put '%s' %s %s <<'%s'\n" "$rel" "$mode" "$keep" "$d"; cat "template/$rel"; printf '%s\n' "$d"
done < <(cd template && find . -type f ! -name .DS_Store | sed 's|^\./||' | sort)
cat <<'TAIL'
git -C "$T" config core.hooksPath .githooks
echo "✓ $new files installed (old ones removed first), $same kept. Git hooks enabled (core.hooksPath=.githooks)."
# Remove this installer from the project. The kit's own source repo (it has build.sh + template/) keeps it.
if [ "$KEEP" = 0 ] && ! { [ -f "$T/build.sh" ] && [ -d "$T/template" ]; }; then
  case "$SELF" in "$T"/*) rm -f "$SELF"; echo "🗑  removed installer $SELF";; esac
fi
echo "▶ Scanning…"
(cd "$T" && ./scripts/security/guard.sh) || echo "⚠ Guard found issues in this repo (see above). Nothing was deleted."
echo "Next: commit the new files; enable branch protection (see policies/branch-protection.md)."
TAIL
} > "$out"
chmod +x "$out"; bash -n "$out" && echo "built $out ($(wc -l < "$out") lines)"
