#!/usr/bin/env bash
# Behaviour tests. Each case runs in its own throwaway git repo.   Usage: test/run.sh
set -uo pipefail
KIT="$(cd "$(dirname "$0")/.." && pwd -P)"
TMP="$(mktemp -d)" || exit 1
trap 'rm -rf "${TMP:?}"' EXIT
export GUARD_ASK_REMOVE=0 GIT_CONFIG_GLOBAL=/dev/null GIT_CONFIG_NOSYSTEM=1
export GIT_AUTHOR_NAME=t GIT_AUTHOR_EMAIL=t@example.invalid GIT_COMMITTER_NAME=t GIT_COMMITTER_EMAIL=t@example.invalid
unset CI GITHUB_ACTIONS GUARD_PURGE GUARD_AUTOUNDO
BAD="const c = require('child_process')"
fails=0
check() { if [ "$2" = "$3" ]; then echo "ok   $1"; else echo "FAIL $1 (expected '$3', got '$2')"; fails=$((fails+1)); fi; }
repo() { d="$(mktemp -d "$TMP/r.XXXXXX")"; cd "$d" || exit 1; git init -q; git symbolic-ref HEAD refs/heads/main; }
app() {  # a committed project with the kit installed
  repo; echo '{"scripts":{"dev":"next dev"}}' > package.json; echo ok > app.js
  "$KIT/install.sh" --target "$d" >/dev/null 2>&1; git add -A; git commit -qm init >/dev/null 2>&1
}
guard() { scripts/security/guard.sh >/dev/null 2>&1 && echo pass || echo flagged; }
count() { git rev-list --count HEAD; }

app; check "clean install passes" "$(guard)" pass
check "first commit kept" "$(count)" 1

app; echo "$BAD" > a.config.js; git add -A; git commit --no-verify -qm bad >/dev/null 2>&1
check "--no-verify commit is undone" "$(count)" 1
check "undone changes stay staged" "$(git diff --cached --name-only)" a.config.js

app; echo "$BAD" > a.config.js; git add a.config.js; echo 'x = 1' > a.config.js
git commit -qm sneaky >/dev/null 2>&1
check "bad staged content is blocked" "$(count)" 1
git commit --no-verify -qm sneaky >/dev/null 2>&1
check "bad staged content is undone with --no-verify" "$(count)" 1

app; echo two >> app.js; git commit -qam two >/dev/null 2>&1; echo "$BAD" > junk.config.js
git commit --amend --no-verify -qm amended >/dev/null 2>&1
check "amend with unrelated bad file keeps the commit" "$(git log -1 --format=%s)" amended

app; echo two >> app.js; git commit -qam two >/dev/null 2>&1; echo "$BAD" > a.config.js; git add a.config.js
git commit --amend --no-verify -qm amended >/dev/null 2>&1
check "bad amend returns to the pre-amend commit" "$(git log -1 --format=%s)/$(count)" two/2

merge_config() {  # merge a branch carrying a flagged config file
  app; git checkout -qb f; echo "$BAD" > next.config.js; git add -A
  GUARD_AUTOUNDO=0 git commit --no-verify -qm feat >/dev/null 2>&1; git checkout -q main; git merge -q f >/dev/null 2>&1
}
merge_config; check "merge does not delete files by default" "$(ls next.config.js 2>/dev/null)" next.config.js
GUARD_PURGE=1; export GUARD_PURGE; merge_config; unset GUARD_PURGE
check "GUARD_PURGE=1 removes on merge" "$(ls next.config.js 2>/dev/null)" ""

for s in "node init && next dev" "node init; next dev" "node ./x.js && next dev" "node -r ./x next dev" "sh init && next dev"; do
  app; echo "{\"scripts\":{\"dev\":\"$s\"}}" > package.json; check "flags: $s" "$(guard)" flagged
done
for s in "next dev" "node server.js" "node -r dotenv/config server.js" "eslint . && git push"; do
  app; echo "{\"scripts\":{\"dev\":\"$s\"}}" > package.json; check "allows: $s" "$(guard)" pass
done
app; echo '{"repository":{"url":"git+https://example.invalid/x.git"},"homepage":"https://example.invalid"}' > package.json
check "allows repository and homepage URLs" "$(guard)" pass
app; mkdir sub; echo '{"scripts":{"postinstall":"x"}}' > sub/package.json; check "flags nested package.json" "$(guard)" flagged
app; echo "$BAD" > "a b.config.js"; check "flags file name with a space" "$(guard)" flagged
app; echo x > "my tool"; check "flags extensionless root file with a space" "$(guard)" flagged

# The sample strings are split so the guard does not flag this file itself.
payload="a['pu""sh'](a['shift']());new Text""Decoder();new Uint8""Array(1);"
for p in public/x.js dist/x.js x.min.js; do
  app; mkdir -p "$(dirname "$p")"; echo "$payload" > "$p"; check "flags payload in $p" "$(guard)" flagged
done
app; mkdir public; echo 'new Text''Decoder();new Uint8''Array(1)' > public/v.min.js; check "allows ordinary minified code" "$(guard)" pass

app; cp -R "$KIT" node-wfx-attack-security-guard; rm -rf "${d:?}/node-wfx-attack-security-guard/.git"
check "a kept copy of the kit passes" "$(guard)" pass

repo; git config core.hooksPath .husky; "$KIT/install.sh" --target "$d" >/dev/null 2>&1
check "install refuses to replace Husky" "$?/$(git config core.hooksPath)/$(ls scripts 2>/dev/null)" "1/.husky/"
"$KIT/install.sh" --target "$d" --replace-hooks >/dev/null 2>&1
check "--replace-hooks installs" "$(git config core.hooksPath)" .githooks

ask() {  # run the guard at a real terminal, answering "y" to every prompt; prints the number of prompts
  GUARD_ASK_REMOVE=1 python3 -I - <<'PY'
import os, pty, select, signal, time
pid, fd = pty.fork()
if pid == 0:
    os.execv("scripts/security/guard.sh", ["guard.sh"])
out, seen, end = b"", 0, time.time() + 60
while time.time() < end and seen < 4:
    if select.select([fd], [], [], 1)[0]:
        try: chunk = os.read(fd, 4096)
        except OSError: break
        if not chunk: break
        out += chunk
        while out.count(b"[y/N]") > seen:
            seen += 1; os.write(fd, b"y\n")
if seen >= 4: os.kill(pid, signal.SIGKILL)
print(seen)
PY
}
app; echo A=1 > .env.backup; git add -f .env.backup
check "no removal prompt for a tracked env file" "$(ask)" 0
check "tracked env file is left alone" "$(cat .env.backup)" A=1
app; echo A=1 > .env.backup; git add -f .env.backup; echo "$BAD" > a.config.js
check "asks only once when something remains" "$(ask)" 1
check "removes the listed file" "$(ls a.config.js 2>/dev/null)" ""

# Fake values, split so this file is not flagged.
AWS="AKIA""IOSFODNN7EXAMPLE"
for line in "const k = '$AWS';" "API_KEY = \"sk-test-""1234567890\"" "-----BEGIN PRIVATE ""KEY-----" "DB=postgres://app:sup3rs3cret""pw@db/x"; do
  app; echo "$line" > creds.js; git add creds.js; git commit -qm c >/dev/null 2>&1
  check "commit blocked: ${line%% *}" "$(count)" 1
done
app; echo x > server.pem; git add server.pem; git commit -qm c >/dev/null 2>&1; check "key file blocked" "$(count)" 1
app; echo "const a = 'risk-management-and-position-sizing'" > ok.js; git add ok.js; git commit -qm c >/dev/null 2>&1
check "ordinary words are not credentials" "$(count)" 2
app; echo "const k = '$AWS' // guard:allow" > ok.js; git add ok.js; git commit -qm c >/dev/null 2>&1
check "guard:allow exempts a line" "$(count)" 2
app; git init -q --bare "$d.git"; git remote add origin "$d.git"; git push -q --no-verify origin main 2>/dev/null
echo "const k = '$AWS';" > creds.js; git add creds.js
GUARD_AUTOUNDO=0 git commit --no-verify -qm c >/dev/null 2>&1
git push -q origin main >/dev/null 2>&1
check "push of a committed credential is blocked" "$?/$(git rev-list --count origin/main)" 1/1

kept() {  # $1 = installer command
  repo; mkdir -p scripts/security; echo mine > scripts/security/mine.sh; echo old > scripts/security/guard.sh
  $1 "$d" >/dev/null 2>&1
  check "$2: keeps your own files" "$(cat scripts/security/mine.sh 2>/dev/null)" mine
  check "$2: backs up replaced files" "$(cat .git/guard-backup/*/scripts/security/guard.sh 2>/dev/null)" old
}
kept "$KIT/install.sh --target" install.sh
kept "$KIT/dist/repo-guard-setup.sh" single-file

echo; [ "$fails" = 0 ] && echo "all tests passed" || { echo "$fails test(s) failed"; exit 1; }
