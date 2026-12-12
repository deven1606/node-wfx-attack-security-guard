#!/usr/bin/env bash
# Full validation (push / PR / merge). Always runs guard first, before any npm code executes.
set -euo pipefail
cd "$(dirname "$0")/../.."
./scripts/security/guard.sh

# Gitleaks: full commit-history secret scan. Open-source, free. Soft-skips if not installed on
# this machine (repo-guard doesn't require it, but uses it whenever present) — install with:
# brew install gitleaks (macOS) or see https://github.com/gitleaks/gitleaks#installing
if command -v gitleaks >/dev/null 2>&1; then
  cfg=(); [ -f gitleaks/.gitleaks.toml ] && cfg=(--config gitleaks/.gitleaks.toml)
  gitleaks detect --source . --no-banner "${cfg[@]}" || { echo "✗ gitleaks found a secret in history — see above. Do not push until resolved."; exit 1; }
else
  echo "⚠ gitleaks not installed — skipping secret-history scan (brew install gitleaks)"
fi

# Semgrep: custom obfuscation/malicious-pattern rules (local, offline, no registry login needed).
# Soft-skips if not installed. install: brew install semgrep
if command -v semgrep >/dev/null 2>&1 && [ -d semgrep-rules ]; then
  # Exclude the rule files themselves — their own descriptive text contains the pattern examples
  # they detect, which otherwise self-trips the generic-language rules.
  semgrep --config semgrep-rules --metrics=off --error --exclude semgrep-rules --exclude gitleaks --exclude node-wfx-attack-security-guard . \
    || { echo "✗ semgrep found a high-risk pattern — see above. Do not push until resolved."; exit 1; }
elif ! command -v semgrep >/dev/null 2>&1; then
  echo "⚠ semgrep not installed — skipping static analysis (brew install semgrep)"
fi

if [ -f package.json ]; then
  if [ -f package-lock.json ]; then npm ci --ignore-scripts --no-audit --no-fund   # never fall back: a failing ci means the lockfile is wrong
  else npm install --ignore-scripts --no-audit --no-fund; fi
  npm audit --audit-level=high || echo "⚠ npm audit reported issues (not blocking)"
  npx --no-install tsc --noEmit 2>/dev/null || { [ -f tsconfig.json ] && { echo "✗ type check failed"; exit 1; } || true; }
  npm run --if-present lint
  npm run --if-present test
  npm run --if-present build
fi
echo "✓ validate: all checks passed"
