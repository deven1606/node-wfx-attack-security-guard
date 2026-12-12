#!/usr/bin/env bash
# repo-guard: blocks hidden/obfuscated code and risky npm hooks. No dependencies.
# Usage: scripts/security/guard.sh   (exit 1 on any finding)
set -uo pipefail
cd "$(git rev-parse --show-toplevel 2>/dev/null || dirname "$0"/../..)"
ROOT="$PWD"

bad=0
flag() { echo "✗ $1" >&2; bad=1; }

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
    elif [ ! -x ".githooks/$h" ]; then
      flag "$ROOT/.githooks/$h exists but isn't executable — run: chmod +x .githooks/$h"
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

# 4. Unknown extensionless/executable-looking files in repo root.
ALLOW='LICENSE|LICENCE|README|Makefile|Dockerfile|Procfile|NOTICE|AUTHORS|CHANGELOG|Gemfile|Rakefile|Justfile'
for f in $(git ls-files -co --exclude-standard | grep -v / ); do
  [ -f "$f" ] || continue
  case "$f" in *.*|.*) continue;; esac
  echo "$f" | grep -qE "^($ALLOW)$" || flag "$ROOT/$f: unexpected extensionless file in repo root"
done

# 5. package.json checks.
if [ -f package.json ]; then
  grep -nE '"(preinstall|install|postinstall|prepare|prepublish)"[[:space:]]*:' package.json >/dev/null \
    && flag "$ROOT/package.json: install lifecycle script present"
  grep -nE '"(dev|build|start|test|lint)"[[:space:]]*:[^,]*node[[:space:]]+[^-"[:space:]][^"]*&&' package.json >/dev/null \
    && flag "$ROOT/package.json: dev/build/start/test/lint runs an extra 'node <file> &&' step first"
  grep -nE '"[^"]+"[[:space:]]*:[[:space:]]*"(git\+|git://|github:|https?://)' package.json >/dev/null \
    && flag "$ROOT/package.json: dependency installed from git/URL instead of the registry"
  grep -nE 'curl|wget|base64|\| *(sh|bash)' package.json >/dev/null \
    && flag "$ROOT/package.json: scripts use curl/wget/base64/pipe-to-shell"
fi

# 6. CI/hook files must not download-and-run.
for f in $(git ls-files -co --exclude-standard .github .githooks 2>/dev/null); do
  [ -f "$f" ] || continue
  grep -nE 'curl[^|]*\|[[:space:]]*(sh|bash)|wget[^|]*\|[[:space:]]*(sh|bash)|base64[[:space:]]+(-d|--decode)' "$f" >/dev/null \
    && flag "$ROOT/$f: downloads and executes remote code"
done

# 7. Traces of this malware family: propagation scripts, and .gitignore entries added to hide them.
for f in $(git ls-files -co 2>/dev/null | grep -E '(^|/)(config|temp_auto_push)\.bat$'); do
  flag "$ROOT/$f: known malware propagation script"
done
[ -f .gitignore ] && tr -d '\r' < .gitignore | grep -qxE '(config|temp_auto_push)\.bat' \
  && flag "$ROOT/.gitignore: hides config.bat / temp_auto_push.bat (this infects the machine that committed it)"

# 8. Environment files must never be committed or staged (.env.example is the only exception).
for f in $(git ls-files 2>/dev/null | grep -E '(^|/)\.env(\.[^/]+)?$' | grep -vE '\.(example|sample|template)$'); do
  flag "$ROOT/$f: env file is tracked by git — run: git rm --cached $f (then rotate its secrets)"
done

# 9. Files that look like fonts/images but contain code, and editor tasks that run on folder open.
for f in $(git ls-files -co --exclude-standard 2>/dev/null | grep -iE '\.(woff2?|ttf|otf|eot|png|jpe?g|ico)$'); do
  [ -f "$f" ] || continue
  grep -aqE 'createRequire|child_process|_0x[0-9a-f]{4,}|global\[.{1,12}\][[:space:]]*=' "$f" \
    && flag "$ROOT/$f: binary-named file contains JavaScript"
done
[ -f .vscode/tasks.json ] && grep -qE '"runOn"[[:space:]]*:[[:space:]]*"folderOpen"' .vscode/tasks.json \
  && flag "$ROOT/.vscode/tasks.json: task runs automatically when the folder is opened"

if [ "$bad" -ne 0 ]; then
  echo "" >&2; echo "repo-guard FAILED. Review the files above; do not run install/build until resolved." >&2
  # Offer to remove the suspicious FILE(s) right here — but only when a human is actually at the
  # keyboard to answer (never in CI, never when stdin/tty isn't available), and only once (a
  # declined or failed retry still exits 1 below, same as always). Not every finding above is a
  # removable file (e.g. a credential in the git remote URL, or a package.json script) — only
  # scripts/security/clean.sh's checks are; if removal doesn't clear everything, the re-scan says so
  # honestly instead of claiming success. Opt out: GUARD_ASK_REMOVE=0.
  if [ "${GUARD_ASK_REMOVE:-1}" != "0" ] && [ -z "${CI:-}" ] && [ -z "${GITHUB_ACTIONS:-}" ] && [ -r /dev/tty ]; then
    printf "Remove the suspicious file(s) now (each is quarantined to .git/guard-quarantine/<time>/ first — never deleted outright)? [y/N] " >&2
    read -r reply </dev/tty || reply=""
    case "$reply" in
      y|Y|yes|YES)
        "$ROOT/scripts/security/clean.sh" --yes
        echo "" >&2; echo "Re-scanning…" >&2
        exec "$0"
        ;;
    esac
  fi
  exit 1
fi
echo "✓ repo-guard: clean"
