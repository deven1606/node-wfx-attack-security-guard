#!/usr/bin/env node
// repo-guard installer entry point for macOS, Linux and Windows (needs Node and git; on Windows
// also Git for Windows, which provides bash). Run from your project folder:
//   node node-wfx-attack-security-guard/install.js [--target <dir>] [--keep-folder] [--replace-hooks]
"use strict";
const { spawnSync } = require("node:child_process");
const fs = require("node:fs");
const path = require("node:path");

const fwd = (p) => p.replace(/\\/g, "/");

function findBash() {
  if (process.platform !== "win32") return "bash";
  const roots = [];
  const w = spawnSync("where", ["git"], { encoding: "utf8" });
  for (const g of (w.stdout || "").split(/\r?\n/).filter(Boolean)) {
    const d = path.dirname(g);
    roots.push(path.resolve(d, ".."), path.resolve(d, "..", ".."));
  }
  for (const e of ["ProgramFiles", "ProgramFiles(x86)", "LocalAppData"]) {
    if (process.env[e]) roots.push(path.join(process.env[e], "Git"), path.join(process.env[e], "Programs", "Git"));
  }
  for (const r of roots) for (const rel of ["bin/bash.exe", "usr/bin/bash.exe"]) {
    const c = path.join(r, rel);
    if (fs.existsSync(c)) return c;   // Git's bash, never WSL's System32\bash.exe
  }
  console.error("✗ Git Bash not found. Install Git for Windows: https://git-scm.com/download/win");
  process.exit(1);
}

const args = process.argv.slice(2);
if (!args.includes("--target")) args.unshift("--target", fwd(process.cwd()));
const r = spawnSync(findBash(), [fwd(path.join(__dirname, "install.sh")), ...args], { stdio: "inherit" });
if (r.error) { console.error("✗ " + r.error.message); process.exit(1); }
process.exit(r.status === null ? 1 : r.status);
