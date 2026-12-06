#!/usr/bin/env bash
# This repo's own gate (created 2026-10-09: after the plugin moved out of the main repo, the main repo's
# `tools/doc-sync-check.sh` no longer scans here — **the gate must not be lost along with the files**).
#
# Three things:
# ① Line count: no .lua / .py / .toml may be >= 1000 lines; > 800 raises WARN
# (same ruler as main repo `docs/09` §4: target 300–800)
# ② Headless tests: writing stats, AI streaming, Git panel, graph, backlinks,
# CJK/Latin spacing, spreadsheet formulas, Vim profiles
# ③ Names assigned without declaration (= intended globals): check every plugin one by one
# (added 2026-10-09 — the screenshot in `global 'picked'` is this family)
#
# How to run (at repo root; ⚠️ on this machine lua is inside the container):
#   bash tools/check.sh
#
# Exit code: 0 = all pass; 1 = some FAIL.
set -uo pipefail

cd "$(dirname "$0")/.." || exit 1
ROOT=$PWD

if [ -t 1 ]; then R=$'\e[31m'; Y=$'\e[33m'; G=$'\e[32m'; B=$'\e[1m'; N=$'\e[0m'
else R=''; Y=''; G=''; B=''; N=''; fi
FAILS=0; WARNS=0
fail() { printf '%sFAIL%s %s\n' "$R" "$N" "$1"; FAILS=$((FAILS + 1)); }
warn() { printf '%sWARN%s %s\n' "$Y" "$N" "$1"; WARNS=$((WARNS + 1)); }
ok()   { printf '%s  ok%s %s\n' "$G" "$N" "$1"; }
head_() { printf '\n%s── %s%s\n' "$B" "$1" "$N"; }

LUA=""
if command -v lua5.4 >/dev/null 2>&1; then LUA=lua5.4
elif command -v lua >/dev/null 2>&1; then LUA=lua; fi

run_lua() {
  if [ -n "$LUA" ]; then
    "$LUA" "$@"
  else
    podman exec -u 1000 -w "$ROOT" tauri-dev lua "$@"
  fi
}

head_ "⓪ Host/API metadata sync"
if node tools/check-metadata-sync.mjs; then
  ok "host API, manifests, compatibility.json, latest.json and API docs agree"
else
  fail "host/API metadata is inconsistent"
fi

head_ "① Identifier semantic audit"
if node tools/identifier-audit.mjs; then
  ok "no literal-translation identifier candidates"
else
  fail "identifier semantic audit found candidates"
fi

head_ "② 行数（硬线 1000，> 800 报 WARN）"
OVER=0
while IFS= read -r f; do
  n=$(wc -l <"$f")
  if [ "$n" -ge 1000 ]; then
    fail "$f 有 $n 行，超上限了 —— 按职责拆"
    OVER=$((OVER + 1))
  elif [ "$n" -gt 800 ]; then
    warn "$f 有 $n 行，过了 800（目标 300–800），按功能拆"
  fi
done < <(find plugins tools -type f \( -name '*.lua' -o -name '*.py' -o -name '*.toml' \) | sort)
[ "$OVER" -eq 0 ] && ok "没有超限的文件"

head_ "③ 九份无头测试"
# ⚠️ All three **must be run at the repo root** (they resolve paths relative to the script's own location).
if [ -n "$LUA" ] || command -v podman >/dev/null 2>&1; then
  for t in stats-state-test ai-stream-test personas-test git-panel-test graph-test backlinks-test cjk-spacing-test; do
    if out=$(run_lua "tools/$t.lua" 2>&1); then
      # ⚠️ The three do **not** share the same final line (`ALL PASS（N 条断言）` / `全部通过`)
      ok "$t：$(printf '%s' "$out" | grep -E 'ALL PASS|全部通过' | tail -1)"
    else
      fail "$t 没过："
      printf '%s\n' "$out" | tail -12
    fi
  done
  if out=$(node tools/vim-profile-test.mjs 2>&1); then
    ok "vim-profile-test：$(printf '%s' "$out" | grep -E 'ALL PASS' | tail -1)"
  else
    fail "vim-profile-test 没过："
    printf '%s\n' "$out" | tail -12
  fi
else
  warn "没装 lua/podman —— ② 这一栏跳过"
fi

head_ "④ 没声明就赋值（想写全局）的名字"
# ⚠️ This one is **static** (reads source only, does not run plugins): if `local` is dropped it won't error, it just leaves a
# global that happens to be `nil` — the 2026-10-09 screenshot `global 'picked'` is exactly this.
# The runtime half is covered by `git-panel-test` in ② (it actually runs `on_load` and panel rendering).
if [ -n "$LUA" ] || command -v podman >/dev/null 2>&1; then
  BAD=0
  while IFS= read -r f; do
    if ! out=$(run_lua tools/undeclared-globals.lua "$f" 2>&1); then
      printf '%s\n' "$out"
      BAD=$((BAD + 1))
    fi
  done < <(find plugins -type f -name '*.lua' | sort)
  [ "$BAD" -eq 0 ] && ok "所有插件的每一份 .lua 都干净"
else
  warn "没装 lua/podman —— ③ 这一栏跳过"
fi

printf '\n%s── 汇总%s\n' "$B" "$N"
if [ "$FAILS" -eq 0 ]; then
  printf '0 项 FAIL、%s 项 WARN\n' "$WARNS"
  exit 0
fi
printf '%s 项 FAIL、%s 项 WARN\n' "$FAILS" "$WARNS"
exit 1
