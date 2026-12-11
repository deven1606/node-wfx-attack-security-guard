# Incident Response Plan

Based on a real incident in this repo: an obfuscated JavaScript payload (javascript-obfuscator
output — hex-string array, self-defending push/shift rotation, XOR/TextDecoder-based decode,
`(global, require)` IIFE patching the module system) was repeatedly committed under extensionless
filenames (`init`, then renamed `test`) and wired to run automatically via `node init && ` prefixed
onto `package.json`'s `dev`/`build`/`start` scripts. A GitHub personal access token was also found
embedded in plaintext in the git remote URL.

## If repo-guard (or anything else) flags a suspicious file

1. **Do not run `npm install`, `npm run dev/build/start`, or anything else that executes repo code**
   until triaged. The whole point of this payload shape is to run the instant a normal dev command
   is typed.
2. **Read the file as data, never execute it.** `cat`/an editor/`Read` tool is fine; `node file`,
   `bash file`, `source file` are not.
3. **Preserve evidence before removing anything**: `scripts/security/clean.sh` (no `--yes`) lists findings
   without touching them; `scripts/security/clean.sh --yes` or the merge hooks quarantine a copy to
   `.git/guard-quarantine/<time>/` before deleting — never hand-delete without a copy first.
4. **Determine scope**: check `git log --oneline --all -- <path>` for every commit that touched the
   file, and `git log -1 --format='%an <%ae> %ad' <commit>` for who/when. A file that keeps coming
   back after removal usually means it's still referenced somewhere (an npm script, another hook,
   an editor auto-save/extension) — find and remove that reference too, not just the file.
5. **Check whether it already ran**: if any install/build/dev command executed while the payload was
   present, treat the local machine and any secrets/tokens available to that shell session as
   potentially exposed. Rotate them (see credential-policy.md) rather than assuming it's fine.
6. **Rewriting history** (`git filter-repo` or similar) removes the content from local history, but
   anything already pushed may still be reachable on the remote via old commit SHAs, forks, or PRs.
   A `git push --force-with-lease` after rewriting does not guarantee removal — ask GitHub support to
   purge truly sensitive history, and have every collaborator re-clone rather than pull.
7. **Credentials in a git remote URL** (`https://<token>@github.com/...`) are not caught by Gitleaks
   or most scanners (they scan file/commit content, not `.git/config`). Check with:
   `git remote -v | grep -E '://[^@/]+@'` — and if found, revoke the token and switch to a
   credential helper or SSH key rather than just editing the URL (editing it doesn't revoke it).

## What to do once contained
- Confirm `core.hooksPath` is `.githooks` and all 5 hook files exist and are executable
  (`scripts/security/guard.sh` checks this itself and will say so if not).
- Add branch protection requiring the `guard`/`validate` CI checks (see branch-protection.md) so
  the same thing can't land again even if local hooks are bypassed with `--no-verify`.
- Document what happened and how it was found — this file exists because that documentation is
  what turns a one-off cleanup into a repeatable response.

## Limits, stated plainly
This plan covers a single local repo investigated by hand. It does not cover server-side compromise
(a production EC2/PM2/Nginx host actually running compromised code) — that needs a separate,
infrastructure-specific response (rebuild from a known-clean image, rotate all credentials the host
had access to, don't assume individual file cleanup is sufficient once a server has actually run
untrusted code).
