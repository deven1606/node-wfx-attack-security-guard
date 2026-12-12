# node-wfx-attack-security-guard

Protection kit for any Node/Next.js repo. **Copy this folder into a project and run one command:**

    cp -R /Users/rpadev/Official/node/node-wfx-attack-security-guard  /path/to/project/
    cd /path/to/project && ./node-wfx-attack-security-guard/install.sh

It distributes the files to where they are needed (`scripts/`, `.githooks/`, `.github/`), turns on the git hooks,
and scans. Once installed, the copied `node-wfx-attack-security-guard/` folder removes itself from the project (the installed files
do not need it); add `--keep-folder` to keep it. To update, copy the folder in and run it again.
`--target /path` installs into a different repo and leaves this folder where it is.

## What it does
- **guard.sh** (runs first, before any npm code): fails on obfuscated/minified code, whitespace-padded hidden code,
  eval/child_process in config files, unknown root files, npm install-lifecycle scripts, `node <file> &&` prefixes in
  npm scripts, git/URL dependencies, curl|sh patterns.
- **validate.sh**: guard → `npm ci --ignore-scripts` → audit → tsc → lint/test/build.
- **Git hooks** (`core.hooksPath .githooks`): pre-commit = guard, pre-push = validate,
  **pre-merge-commit** = guard before a local merge commit, **post-merge** = guard after a merge/pull (warns + tells you to `git reset --hard ORIG_HEAD`),
  **post-commit** = guard after every commit, including one made with `--no-verify`; on failure it
  auto-undoes the commit (`git reset --soft`, nothing lost — files stay staged) unless `GUARD_AUTOUNDO=0`.
  Note: git skips pre-merge-commit on fast-forward merges; post-merge still catches those.
- **GitHub Actions** `validate.yml`: **before merge** on every PR (into any branch) and merge queue; **after merge** on push to **any branch**,
  with an auto-opened issue if the post-merge run fails.
- **Dependabot** template.

## Auto-remove during merge
`scripts/security/purge.sh` runs from the pre-merge-commit hook (non-fast-forward merges) and the post-merge hook (all merges and
pulls, incl. fast-forward). It removes suspicious files the merge brought in and leaves the deletion **staged** — git has
already written the merge commit by the time hooks run, so run `git commit` to record the removal.
Each removed file is first saved, non-executable, in `.git/guard-quarantine/<time>/`. Only files the merge brought in are
touched. Disable: `GUARD_PURGE=0`. To block malicious files from ever landing, rely on the CI check + branch protection.

## Manual cleanup: `scripts/security/clean.sh`
Scans the **whole working tree** (not just a merge diff) and removes anything guard.sh/purge.sh's content rules flag —
content and file together, quarantined first the same way. **Dry run by default** — only lists findings:

    scripts/security/clean.sh            # lists what would be removed; removes nothing
    scripts/security/clean.sh --yes      # actually removes them (tracked files: staged for commit)

Scope: file-removal only. It does not edit file contents, so something like a `node init && ` prefix inside
`package.json` is a `guard.sh` finding but not a file to remove — fix that by hand, then `scripts/security/guard.sh` to confirm.

## `--no-verify` cannot be refused outright — but a bad commit no longer sticks
`git commit --no-verify` / `git push --no-verify` / `git merge --no-verify` are git's own, by-design bypass:
they skip pre-commit, commit-msg, pre-push and pre-merge-commit. **No hook can run *before* that commit exists
and still see it — the hook being skipped is the whole mechanism**, true of every hook framework, not just this.
`post-commit` is the exception: git has no bypass flag for it, so it always runs, and on failure it immediately
**undoes the commit** (`git reset --soft HEAD~1`) — nothing is lost, your changes stay staged exactly as they
were. So a commit that fails the security checks exists for a fraction of a second and then doesn't, instead of silently
being left in history. (`post-merge` still only warns, since a merge can carry several legitimate commits
alongside a bad file — that one needs a human to review before deciding, via `git reset --hard ORIG_HEAD`.)
This still cannot stop a *push* of a commit that's already standing (`pre-push` is skippable the same way), or
the first commit in an empty repo (no parent to reset to). The real, unconditional gate for those is GitHub's
own CI (`validate.yml`) plus a branch protection rule requiring the `guard`/`validate` checks — that runs on
GitHub's infrastructure, not yours, so no local flag touches it. Treat the git hooks as a fast local trip-wire,
and branch protection as the backstop that actually can't be bypassed.

## One-time GitHub settings (cannot be done by files; this is what makes it enforceable)
Settings → Branches → rule for `main` (or a pattern like `*` to cover all branches):
1. Require a pull request before merging.
2. Require status checks: `guard`, `validate`.
3. Block force pushes; don't allow bypassing.
Also: enable 2FA on every account with write access, and review new collaborators/tokens.

## Limits (be honest)
This is defence in depth, not a guarantee. Heuristics can miss clever payloads and can flag legit minified files
(tune with `GUARD_MAX_LINE`). It cannot tell you *how* a file got into a repo — if unknown files appear, check
your machine (editor extensions, other tools/scripts run in the folder) and rotate any secrets.

## One-file install / update (recommended)
    cd /Users/rpadev/Official/node/node-wfx-attack-security-guard && ./build.sh        # only after editing template/
    ./dist/repo-guard-setup.sh /path/to/any/repo
The generated `dist/repo-guard-setup.sh` embeds the whole kit — copy that single file anywhere. Running it again
**updates** an existing install (changed files get a `.bak`; `dependabot.yml` is create-only so your
edits are never overwritten). A copy of the file placed inside the target repo deletes itself after installing
(`--keep` to keep it). Optional shell alias: `alias node-wfx-attack-security-guard='/Users/rpadev/Official/node/node-wfx-attack-security-guard/dist/repo-guard-setup.sh'`.
Deliberately not `curl | sh`: the guard itself flags that pattern.
