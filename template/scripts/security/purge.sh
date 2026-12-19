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
