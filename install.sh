#!/usr/bin/env bash
# repo-guard installer. Copy this whole folder into a project, then run:
#     ./node-wfx-attack-security-guard/install.sh [--target /path/to/project] [--keep-folder] [--replace-hooks]
# It distributes the kit into the project (scripts/, .githooks/, .github/), enables the git hooks,
# and scans. Re-running updates the kit files; any file it replaces is first copied to
# .git/guard-backup/<time>/, and your other files are left alone (dependabot.yml is create-only).
# After a successful install this folder removes itself from the project (--keep-folder to keep it).
# A copy that lives outside the target project is never removed.
set -euo pipefail
HERE="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd -P)"
SRC="$HERE/template"
T=""; KEEP=0; FORCE=0
while [ $# -gt 0 ]; do case "$1" in
  --target) T="${2:?}"; shift 2;;
  --keep-folder) KEEP=1; shift;;
  --replace-hooks) FORCE=1; shift;;
  --remove-folder) shift;;  # now the default; still accepted
  -h|--help) sed -n '2,7p' "$0"; exit 0;;
  *) echo "unknown option: $1" >&2; exit 2;; esac; done
[ -d "$SRC" ] || { echo "✗ template/ not found next to install.sh"; exit 1; }
# Default target: the project that contains this folder.
T="${T:-$(git -C "$HERE/.." rev-parse --show-toplevel 2>/dev/null || true)}"
[ -n "$T" ] && git -C "$T" rev-parse --show-toplevel >/dev/null 2>&1 || { echo "✗ not inside a git repo (use --target)"; exit 1; }
T="$(git -C "$T" rev-parse --show-toplevel)"
[ "$T" = "$HERE" ] && { echo "✗ target is the repo-guard folder itself; copy it into a project first"; exit 1; }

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

new=0
while IFS= read -r rel; do
  s="$SRC/$rel"; d="$T/$rel"
  case "$rel" in .github/dependabot.yml) [ -e "$d" ] && continue;; esac
  if [ -f "$d" ] && ! cmp -s "$s" "$d"; then save "$rel"; fi
  rm -f "${d:?}"
  mkdir -p "$(dirname "$d")"; cp "$s" "$d"; new=$((new+1)); echo "  + $rel"
  case "$rel" in scripts/*.sh|.githooks/*) chmod 755 "$d";; esac
done < <(cd "$SRC" && find . -type f ! -name .DS_Store | sed 's|^\./||' | sort)

git -C "$T" config core.hooksPath .githooks

# Ensure shell scripts keep LF line endings in the target repo. Without this, Windows git
# (core.autocrlf=true) converts \n→\r\n on checkout, breaking the #!/usr/bin/env bash shebang.
ga="$T/.gitattributes"
_added=0
for pat in '.githooks/* text eol=lf' 'scripts/security/*.sh text eol=lf'; do
  grep -qxF "$pat" "$ga" 2>/dev/null || { printf '%s\n' "$pat" >> "$ga"; _added=$((_added+1)); }
done
[ "$_added" -gt 0 ] && echo "  → .gitattributes: added eol=lf for hook/script files (Windows safety)" || true

# Stage hook/script files as executable in git's index. On Windows (core.fileMode=false),
# chmod doesn't update the index, so other devs who clone on Windows would get non-executable
# hooks. --add --chmod=+x fixes the mode in the index without changing anything else.
for _f in .githooks/post-commit .githooks/post-merge .githooks/pre-commit \
           .githooks/pre-merge-commit .githooks/pre-push \
           scripts/security/clean.sh scripts/security/guard.sh scripts/security/purge.sh \
           scripts/security/rewrite-history.sh scripts/security/validate.sh; do
  [ -f "$T/$_f" ] && git -C "$T" update-index --add --chmod=+x -- "$_f" 2>/dev/null || true
done

echo "✓ $T: $new files installed. Git hooks enabled."
if [ "$KEEP" = 0 ]; then
  case "$HERE" in "$T"/*)
    cd "$T"
    rm -rf "${HERE:?}" 2>/dev/null || {
      # Windows: file locks (e.g. VS Code git extension on .git/index) can prevent deletion.
      # Try PowerShell as fallback, then give up gracefully.
      powershell.exe -NoProfile -Command "Remove-Item -Recurse -Force '${HERE}'" 2>/dev/null || true
    }
    [ -d "${HERE:?}" ] || echo "🗑  removed installer folder $HERE"
    ;; esac
fi
echo "▶ Scanning…"
(cd "$T" && ./scripts/security/guard.sh) || echo "⚠ Guard found issues in this project (see above). Nothing was deleted."
echo "Next: commit the new files; enable branch protection (see policies/branch-protection.md)."
