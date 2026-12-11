# Credential Policy

## Rules
1. **No credentials in source code or committed `.env` files.** Use GitHub Actions Secrets /
   environment variables, not hardcoded values.
2. **No tokens in git remote URLs.** `https://<token>@github.com/...` puts the token in plaintext in
   `.git/config` on every clone — not scanned by Gitleaks or most tools (they scan commit content,
   not git config). Check with: `git remote -v | grep -E '://[^@/]+@'`. Use a credential helper
   (`git config credential.helper`) or an SSH key instead.
3. **No production secrets in frontend environment variables** (anything prefixed `NEXT_PUBLIC_`,
   `VITE_`, `REACT_APP_`, etc. ships to the browser — treat it as public).
4. **Prefer OIDC over long-lived cloud keys** where the provider supports it (AWS, GCP) — short-lived,
   scoped-per-job credentials that can't leak from a secrets store because there's nothing to steal.
5. **Rotate immediately, don't just remove, when a credential is found exposed** — in code, in a git
   remote URL, in CI logs, or anywhere else. Removing the value from the file doesn't revoke it; the
   old value is still valid (and often still in git history) until rotated at the provider.
6. **Never print a secret's value**, even partially/"redacted", in a report, log, or commit message —
   confirm it exists and where, not what it is.

## Detection in this kit
- `scripts/security/guard.sh` checks git remote URLs for embedded credentials (not covered by Gitleaks).
- Gitleaks (`gitleaks/.gitleaks.toml`, wired into `scripts/security/validate.sh`) scans file content across
  full commit history for common secret patterns — tokens, keys, private keys, etc.
- Neither tool is a substitute for the other; both run because they cover different things.

## If something is exposed
1. Rotate/revoke it at the source (GitHub → Settings → Developer settings → Tokens; AWS IAM console;
   the relevant provider's dashboard) — this always comes first, before cleanup.
2. Remove it from the current file/config.
3. Only rewrite git history (`git filter-repo`) if it needs to come out of old commits too — this is
   destructive to shared history, so confirm with whoever else has the repo cloned first, and expect
   to force-push + have everyone re-clone.
4. Check CI logs, build artifacts, and any place the value could have been echoed or cached.
