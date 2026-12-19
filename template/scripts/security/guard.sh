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
