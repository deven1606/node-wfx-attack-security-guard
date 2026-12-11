# Branch Protection Standard

Applies to `main`, `staging`, and any `production` branch. Set under GitHub → repo Settings →
Branches → add a rule (pattern `*` covers all branches at once if you want one rule for everything).

## Required settings
- [ ] **Require a pull request before merging** — no direct pushes to the protected branch.
- [ ] **Require approvals** — at least 1 independent approval (not the PR author).
- [ ] **Dismiss stale approvals when new commits are pushed.**
- [ ] **Require status checks to pass**: `guard`, `validate` (this kit's CI jobs — see
  `.github/workflows/validate.yml`). Add `gitleaks`/`semgrep` as separate jobs if you split them out.
- [ ] **Require conversation resolution before merging.**
- [ ] **Block force pushes.**
- [ ] **Disable branch deletion.**
- [ ] **Restrict who can bypass these rules** — ideally no one, including admins, for a repo that's
  had an incident.

## GitHub Free: what's actually available (don't assume otherwise)
- Branch protection rules and required status checks: **available on Free**, for public and private
  repos.
- Required reviews, dismiss-stale-reviews, conversation resolution: **available on Free.**
- Code owners (`CODEOWNERS`) + "require review from Code Owners": **available on Free.**
- CodeQL code scanning on the GitHub Security tab: free for **public** repos; on a **private** repo
  this needs GitHub Advanced Security (a paid add-on), so don't expect the Security tab to show
  findings on a private repo without it. This kit works around that by making Gitleaks/Semgrep/guard
  findings simply **fail the CI job** (a red ✗ on the check, blocking merge via required status
  checks) instead of relying on Security-tab integration.
- Organization-wide rulesets (one policy applied across many repos at once) are a **paid**
  GitHub Enterprise feature; on Free, branch protection is configured per repository.

## Protect the protection
- Add `.github/`, `scripts/`, `.githooks/`, and `package.json` to `CODEOWNERS` if you use one, so
  changes to the security tooling itself need review, not just application code.
- A compromise that can edit `.github/workflows/*.yml` or disable branch protection defeats
  everything else here — treat changes to those paths as at least as sensitive as production code.

## What this does not cover
Branch protection stops a *merge*; it doesn't stop a `--no-verify` commit from existing locally, or
a push to an *unprotected* branch. See `incident-response.md` for what local hooks can and can't do
about `--no-verify` specifically.
