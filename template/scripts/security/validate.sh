#!/usr/bin/env bash
# Full validation (push / PR / merge). Always runs guard first, before any npm code executes.
set -euo pipefail
cd "$(dirname "$0")/../.."
./scripts/security/guard.sh

# A human at a real local terminal may choose to push past a gitleaks/semgrep finding after
# reading it (e.g. a confirmed-safe dev-only value not yet allowlisted). CI/PR runs (no controlling
# terminal, or $CI set) always get the hard block below — there's nobody there to answer a prompt,
# and that's the check that must never be bypassable.
# Note: can't test stdin/stdout with `-t` here — git's pre-push hook pipes ref-update data on
# stdin, so stdin is never a TTY even when run from a normal interactive `git push`. Test
# /dev/tty directly instead, which reflects whether a real terminal is attached at all.
confirm_override() {
  if [ -z "${CI:-}" ] && { : </dev/tty; } 2>/dev/null; then
    read -r -p "  Push anyway despite the finding above? [y/N] " reply </dev/tty || reply="n"
    case "$reply" in
      y|Y|yes|YES) echo "  ⚠ Overridden by $(git config user.name 2>/dev/null || echo "unknown") — pushing anyway."; return 0 ;;
      *) return 1 ;;
    esac
  fi
  return 1
}

# Gitleaks: full commit-history secret scan. Open-source, free. Soft-skips if not installed on
# this machine (repo-guard doesn't require it, but uses it whenever present) — install with:
# brew install gitleaks (macOS) or see https://github.com/gitleaks/gitleaks#installing
if command -v gitleaks >/dev/null 2>&1; then
  cfg=(); [ -f gitleaks/.gitleaks.toml ] && cfg=(--config gitleaks/.gitleaks.toml)
  gitleaks detect --source . --no-banner --verbose "${cfg[@]}" || {
    echo "✗ gitleaks found a secret in history — see the file/line above.";
    # Dummy/test values: record their fingerprints in .gitleaksignore so this (and CI) passes next time.
    # Only offered at a real terminal. Real secrets must be rotated and removed instead, never ignored.
    if [ -z "${CI:-}" ] && { : </dev/tty; } 2>/dev/null; then
      read -r -p "  Are ALL findings above dummy/test values? Mark them safe in .gitleaksignore? [y/N] " reply </dev/tty || reply="n"
      case "$reply" in
        y|Y|yes|YES)
          rep="$(mktemp)"
          gitleaks detect --source . --no-banner --redact "${cfg[@]}" --report-format json --report-path "$rep" >/dev/null 2>&1 || true
          fps="$(grep -oE '"Fingerprint": *"[^"]+"' "$rep" | sed -E 's/.*: *"(.*)"/\1/' | sort -u)"; rm -f "$rep"
          if [ -n "$fps" ]; then
            touch .gitleaksignore
            printf '%s\n' "$fps" | while read -r fp; do grep -qxF -- "$fp" .gitleaksignore || echo "$fp" >> .gitleaksignore; done
            echo "  ✓ $(printf '%s\n' "$fps" | wc -l | tr -d ' ') finding(s) recorded in .gitleaksignore."
            # CI reads the COMMITTED file, so suggest committing it now. Only .gitleaksignore is committed
            # (nothing else that is staged). The push in progress cannot include the new commit, so it
            # still stops here; run git push again.
            read -r -p "  Commit .gitleaksignore now? [y/N] " reply </dev/tty || reply="n"
            case "$reply" in
              y|Y|yes|YES)
                if ( unset $(git rev-parse --local-env-vars); git add -- .gitleaksignore \
                     && git commit -q -m "chore: allow dummy gitleaks findings" -- .gitleaksignore ); then
                  echo "  ✓ committed. Now run: git push"
                else
                  echo "  ✗ commit failed; run by hand: git add .gitleaksignore && git commit -m 'chore: allow dummy gitleaks findings'"
                fi ;;
              *) echo "  Not committed. CI needs it committed:  git add .gitleaksignore && git commit -m 'chore: allow dummy gitleaks findings' && git push" ;;
            esac
            exit 1
          fi ;;
      esac
    fi
    confirm_override || { echo "Do not push until resolved."; exit 1; }
  }
else
  echo "⚠ gitleaks not installed — skipping secret-history scan (brew install gitleaks)"
fi

# Semgrep: custom obfuscation/malicious-pattern rules (local, offline, no registry login needed).
# Soft-skips if not installed. install: brew install semgrep
if command -v semgrep >/dev/null 2>&1 && [ -d semgrep-rules ]; then
  # Exclude the rule files themselves — their own descriptive text contains the pattern examples
  # they detect, which otherwise self-trips the generic-language rules.
  semgrep --config semgrep-rules --metrics=off --error --exclude semgrep-rules --exclude gitleaks --exclude node-wfx-attack-security-guard . || {
    echo "✗ semgrep found a high-risk pattern — see the file/line above.";
    confirm_override || { echo "Do not push until resolved."; exit 1; }
  }
elif ! command -v semgrep >/dev/null 2>&1; then
  echo "⚠ semgrep not installed — skipping static analysis (brew install semgrep)"
fi

if [ -f package.json ]; then
  if [ -f package-lock.json ]; then npm ci --ignore-scripts --no-audit --no-fund   # never fall back: a failing ci means the lockfile is wrong
  else npm install --ignore-scripts --no-audit --no-fund; fi
  npm audit --audit-level=high || echo "⚠ npm audit reported issues (not blocking)"
  # --ignore-scripts also skips Prisma's client generation, so do that one step explicitly.
  if [ -x node_modules/.bin/prisma ]; then
    while IFS= read -r schema; do
      npx --no-install prisma generate --schema "$schema"
    done < <(git ls-files -co --exclude-standard | grep -E '(^|/)schema\.prisma$')
  fi
  # Build before type check and tests: in workspaces, packages import each other's build output.
  npm run --if-present build
  npx --no-install tsc --noEmit 2>/dev/null || { [ -f tsconfig.json ] && { echo "✗ type check failed"; exit 1; } || true; }
  npm run --if-present lint
  npm run --if-present test
fi
echo "✓ validate: all checks passed"
