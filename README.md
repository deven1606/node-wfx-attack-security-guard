# node-wfx-attack-security-guard

**Drop-in security guard for Node/Next.js repos:** blocks hidden or obfuscated code and risky npm hooks with git hooks and CI,
and cleans an already-infected repo (files, bad `package.json` steps, all branches, and git history).

## Contents
[Install](#install) · [Windows](#windows) · [What it catches](#what-it-catches) · [What it does](#what-it-does) ·
[Cleaning an infected repo](#cleaning-an-infected-repo) · [All commands](#all-commands) · [Limits](#limits)

## Install
Needs git and Node. Mac, Linux and Windows use the same command:

    git clone https://github.com/deven1606/node-wfx-attack-security-guard
    node node-wfx-attack-security-guard/install.js --target /path/to/your/project
    cd /path/to/your/project && git status    # review, then commit the new files

Mac/Linux alternative: `./node-wfx-attack-security-guard/install.sh --target /path/to/your/project`.
You can also copy the folder into the project and run `node node-wfx-attack-security-guard/install.js` from the project root.
Options: `--target <dir>` (default: current folder), `--replace-hooks`, `--keep-folder`.

**Before you run it:** the installer adds files under `scripts/security/`, `.githooks/`, `.github/`, `semgrep-rules/`,
`gitleaks/` and `policies/`, and sets `core.hooksPath` to `.githooks`. A file it has to replace is first copied to
`.git/guard-backup/<time>/`; your other files are left alone (`dependabot.yml` is create-only). If the project already
uses other git hooks (for example Husky), it stops without changing anything; `--replace-hooks` installs anyway and your
old hooks stop running. After a successful install the copied folder removes itself (`--keep-folder` keeps it). To update,
run it again.

### Windows
Install [Git for Windows](https://git-scm.com/download/win) (it provides bash), then run the same
`node node-wfx-attack-security-guard/install.js` in PowerShell or CMD. Do not double-click `install.sh`. For the one-file
installer: `& "C:\Program Files\Git\bin\bash.exe" repo-guard-setup.sh`. If a hook fails with "bad interpreter", line endings
were converted to CRLF: add `*.sh text eol=lf` and `.githooks/* text eol=lf` to the project's `.gitattributes`.
The Windows path has not been tested on a real Windows machine yet.

## What it catches
Here `guard.sh` runs on a sample project with a config file that loads `child_process`, a `postinstall` script
and a tracked `.env` file:

```text
$ scripts/security/guard.sh
✗ next.config.js: config file uses eval/child_process/exec/network
✗ package.json: install lifecycle script present
✗ .env: env file is tracked by git — run: git rm --cached .env (then rotate its secrets)

repo-guard FAILED. Review the files above; do not run install/build until resolved.
```

(Paths shortened; the real output shows full paths.) It also detects a known malware family: a `node init &&` (or similar)
step in front of `build`/`start`/`dev` scripts, and `config.bat` / `temp_auto_push.bat` hidden in `.gitignore`.

## What it does
- **guard.sh** (runs first, before any npm code): flags known obfuscator-payload shapes, whitespace-padded hidden code,
  eval/child_process in config files, unknown root files, committed `.env` files, npm install-lifecycle scripts,
  `node <file>` prefixes and preloads in npm scripts, git/URL dependencies, curl|sh patterns.
- **Credential check** on commit and push: common key, token and password shapes and key or backup files
  (`.pem`, `.key`, `.bak`, `.backup`, `.dump`, ...) in the changed files. Add `guard:allow` to a line with a confirmed
  fake value. It only knows common shapes, so install gitleaks for a fuller scan.
- **validate.sh**: guard → gitleaks and semgrep (if installed) → `npm ci --ignore-scripts` → audit → tsc → lint/test/build.
  At a local terminal you can choose to push past a gitleaks or semgrep finding; CI cannot.
- **Git hooks**: pre-commit checks the working tree and the staged content, pre-push checks each outgoing commit and then runs validate,
  pre-merge-commit and post-merge check merges and pulls, post-commit checks what was just committed.
- **GitHub Actions** `validate.yml`: runs on every pull request, merge queue and push, and opens an issue if a
  run after a push fails.
- **Dependabot** template.

### Merges and pushes
The merge hooks **list** suspicious files and do not delete them, because a heuristic can flag legitimate code.
To have them removed and the deletion staged, set `GUARD_PURGE=1`; `GUARD_PURGE=0` silences the list. A merge that fails
the guard before the merge commit is stopped.

**On push:** after the pushed commits pass the checks, `pre-push` also removes suspicious files from every other local branch
(one removal commit per branch; old tip kept as `refs/guard-backup/<branch>/<time>`, files quarantined in `.git/guard-quarantine/`).
It never pushes and never rewrites history. Turn it off with `GUARD_PURGE_BRANCHES=0`.

**When a push is blocked:** if a commit you are pushing is flagged, `pre-push` asks `[y/N]` whether to remove the flagged files from
your **unpushed** commits (`purge.sh --unpushed`). Yes rewrites only those commits (already-pushed history is untouched; old tip kept as
`refs/guard-backup/<branch>/<time>`, originals quarantined), then stops the push once, so run `git push` again. Needs a clean working
tree and a terminal. Skip the question with `GUARD_ASK_REMOVE=0`.

## Cleaning an infected repo
Do these in order. Every step has a dry run first, and nothing is ever pushed for you.

1. **Stop running project code.** Don't run `npm install`, `dev`, `build` or `start` until the scripts are fixed.
2. **Update the kit and scan:** `node node-wfx-attack-security-guard/install.js`.
3. **Current branch:** `scripts/security/clean.sh` (review the diff), then `scripts/security/clean.sh --yes`, then commit.
4. **All branches:** `scripts/security/clean.sh --all-branches --pull --yes` (pulls every remote branch first).
5. **History (optional):** `scripts/security/rewrite-history.sh --yes`, then force-push yourself (see below).
6. **Push:** `git push origin --all`, or the force-push in step 5.
7. **Your machine:** look for `config.bat` / `temp_auto_push.bat`, unknown startup items, new SSH keys or npm tokens. If the
   injected code ever ran, rotate npm, GitHub, cloud and `.env` secrets. The guard cannot tell you how the files arrived.

### `scripts/security/clean.sh`: remove and repair
    scripts/security/clean.sh          # dry run: lists what would be removed or fixed
    scripts/security/clean.sh --yes    # apply; originals are kept in .git/guard-quarantine/<time>/

It removes whole files that the rules flag, and repairs two things in place: an extra `node <file> &&` step at the start of a
`build`/`start`/`dev`/`test`/`lint` script in any `package.json`, and `config.bat` / `temp_auto_push.bat` lines in `.gitignore`.
The dry run prints each change as a diff; `--yes` applies it and stages tracked files. A legitimate `node scripts/x.js && tsc`
step would be stripped too, so read the dry run first. `guard.sh` offers this fix when it fails in a terminal. Other problems
inside `package.json` still need a manual fix.

### All branches
    scripts/security/clean.sh --all-branches                 # dry run on every local branch
    scripts/security/clean.sh --all-branches --yes           # one removal commit per branch
    scripts/security/clean.sh --all-branches --pull --yes    # first pull every remote branch, then clean

`--pull` fetches, creates local branches for remote-only ones, and fast-forwards each local branch to its remote (never a
merge or reset; a diverged branch is skipped with a warning). Each branch's old tip is kept as
`refs/guard-backup/<branch>/<time>` (undo: `git branch -f <branch> refs/guard-backup/<branch>/<time>`) and removed files are saved
to `.git/guard-quarantine/<time>/<branch>/`. The checked-out branch is skipped: run `clean.sh --yes` on it. Local branches only;
no history is rewritten. Then push with `git push origin --all` (a normal push is enough).

### Erase it from history: `scripts/security/rewrite-history.sh`
    scripts/security/rewrite-history.sh          # dry run: which local branches/tags have traces in their history
    scripts/security/rewrite-history.sh --yes    # rewrite every local branch and tag

`clean.sh` only fixes the latest commit of each branch; the bad lines stay in older commits. This rewrites every commit to drop
`config.bat` / `temp_auto_push.bat`, their `.gitignore` entries and the extra `node <file> &&` step. **It changes commit hashes**
and needs a force-push, so it never pushes: you run `git push --force-with-lease origin --all` (and `--tags`) yourself, and
everyone else must re-clone or `git reset --hard origin/<branch>` and must not push their old branches back. Old tips are saved in
`refs/guard-history-backup/` (undo: `git branch -f <branch> refs/guard-history-backup/heads/<branch>`). It refuses on a dirty tree
or unfinished merge, covers local refs only, and removes only these known traces. Old commits stay reachable on GitHub by hash
until support purges them.

## All commands
| Command | What it does |
|---|---|
| `node node-wfx-attack-security-guard/install.js` | install or update the kit (Mac, Linux, Windows) |
| `scripts/security/guard.sh` | scan the working tree (`--staged`, `--commit [rev]` for git content) |
| `scripts/security/validate.sh` | guard, gitleaks, semgrep, audit, tsc, lint, test, build |
| `scripts/security/clean.sh [--yes]` | remove/repair flagged files on the current branch |
| `scripts/security/clean.sh --all-branches [--pull] [--yes]` | same for every local branch |
| `scripts/security/rewrite-history.sh [--yes]` | erase known traces from all history (needs force-push) |

Environment switches: `GUARD_PURGE=1|0` (merge hooks delete or stay quiet), `GUARD_PURGE_BRANCHES=0` (no branch cleaning on push),
`GUARD_AUTOUNDO=0` (no auto-undo after `--no-verify`), `GUARD_ASK_REMOVE=0` (no prompt after a failed scan).

## About `--no-verify`
`git commit --no-verify` skips pre-commit, but not post-commit. post-commit checks the files in that commit and, if
they fail, moves the branch back to where it was before the commit. Your changes stay staged. It only warns for
merge commits, rebases, a repo's first commit, or with `GUARD_AUTOUNDO=0`.
Local hooks can still be bypassed (`--no-verify` on push, or changing `core.hooksPath`), so treat them as an early
warning. Enforcement comes from CI plus branch protection.

## One-time GitHub settings (cannot be done by files; this is what makes it enforceable)
Settings → Branches → rule for `main` (or a pattern like `*` to cover all branches):
1. Require a pull request before merging.
2. Require status checks: `guard`, `validate`.
3. Block force pushes; don't allow bypassing.
4. Add a `CODEOWNERS` file covering `.github/`, `scripts/`, `.githooks/`, `semgrep-rules/`, `gitleaks/` and
   `package.json`, and require code owner review. CI runs the scripts from the pull request itself, so without this a
   pull request can weaken its own check.
Also: enable 2FA on every account with write access, and review new collaborators/tokens.

## Limits
This is defence in depth, not a guarantee. It uses pattern matching, so it can miss payloads and can flag legitimate
files. In particular:
- `eval` and `child_process` in ordinary source files are left to semgrep.
- In `dist/`, `build/`, `public/`, `vendor/` and `*.min.js`, only the obfuscator-payload shape is checked.
- `node_modules/` is not scanned.
- It takes several seconds on a repo with about a thousand files.

It cannot tell you *how* a file got into a repo. If unknown files appear, check your machine and rotate any secrets.

## Development
    test/run.sh     # behaviour tests, each in a throwaway repo
    ./build.sh      # after editing template/

## One-file install / update
    cd node-wfx-attack-security-guard && ./build.sh        # only after editing template/
    ./dist/repo-guard-setup.sh /path/to/any/repo
The generated `dist/repo-guard-setup.sh` embeds the whole kit — copy that single file anywhere. Running it again
**updates** an existing install (replaced files are backed up to `.git/guard-backup/`; `dependabot.yml` is
create-only so your edits are never overwritten). A copy of the file placed inside the target repo deletes itself
after installing (`--keep` to keep it). Optional shell alias, run from the cloned folder:
`alias node-wfx-attack-security-guard="$PWD/dist/repo-guard-setup.sh"`.
Deliberately not `curl | sh`: the guard itself flags that pattern.
