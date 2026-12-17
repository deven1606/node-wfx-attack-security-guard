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
