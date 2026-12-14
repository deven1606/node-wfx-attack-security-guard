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
echo "✓ $new files installed, $same kept. Git hooks enabled (core.hooksPath=.githooks)."
# Remove this installer from the project. The kit's own source repo (it has build.sh + template/) keeps it.
if [ "$KEEP" = 0 ] && ! { [ -f "$T/build.sh" ] && [ -d "$T/template" ]; }; then
  case "$SELF" in "$T"/*) rm -f "${SELF:?}"; echo "🗑  removed installer $SELF";; esac
fi
echo "▶ Scanning…"
(cd "$T" && ./scripts/security/guard.sh) || echo "⚠ Guard found issues in this repo (see above). Nothing was deleted."
echo "Next: commit the new files; enable branch protection (see policies/branch-protection.md)."
TAIL
} > "$out"
chmod +x "$out"; bash -n "$out" && echo "built $out ($(wc -l < "$out") lines)"
