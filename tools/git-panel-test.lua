-- Git plugin: **headless tests for panel rendering and selection state** (runs the real
-- `plugins/git/diff.lua`).
--
-- How to run (from repo root, **must use the container's lua**):
--
-- ```sh
-- podman exec -u 1000 -w "$PWD" tauri-dev lua tools/git-panel-test.lua
-- ```
--
-- # Why this exists
--
-- 2026-10-09 a user posted a screenshot: opening the commit tree turned the whole Git panel into a screen of errors—
--
-- ```text
-- Lua error (extension nota.git): panel `git` render failed:
--   ...:484: attempt to get length of a nil value (global 'picked')
-- ```
--
-- Root cause: on 2026-09-29 when splitting `diff.lua`, the four module-level declarations `show_diff` / `show_graph` / `picked` /
-- `compared` were written in **the same block** and deleted wholesale, while only the first
-- should have been moved. The other three became "undeclared globals"—one Lua state per plugin,
-- so names never collided with others and reads/writes all worked; the bug **survived ten days**. It surfaced when
-- `picked` was never assigned an initial value: it was a `nil`, and `#nil` threw immediately.
--
-- This file recreates that day's scene: stub the host, `on_load` → open commit tree → click tree → select two
-- → clear → commit → the editor-area copy, all through real code.
--
-- ⚠️ **What it catches is invisible everywhere else**: the two `lua/tests.rs` only do "compile once /
-- evaluate the `require` chain", never actually running a line; the line-number table in `docs/13` §14.1 is just a table.
--
-- ⚠️ The Chinese in assertions comes from `plugins/git/lang/zh-CN.toml` (the stub really reads that table, see
-- `read_lang` below), so **changing the English source or the translation must update this in the same batch**—same rule as
-- `tools/stats-state-test.lua`.
--
-- ⚠️ Identifiers are always ASCII (Chinese identifiers are a Lua syntax error; this pitfall is noted at `main.lua`).
-- ⚠️ Paths are **relative to the script's own location** (`arg[0]`), so **must run from repo root**.

local HERE = (arg and arg[0] or ""):match("^(.*)[/\\][^/\\]*$") or "."
local DIR = HERE .. "/../plugins/git"

-- Real Lua's `require` (the sandbox one is taken over by the host and only searches the plugin dir; here it's a plain
-- `require`, so we must add the plugin dir to `package.path` ourselves).
package.path = DIR .. "/?.lua;" .. package.path

-- ── Chinese table ────────────────────────────────────────────────────────────────
--
-- ⚠️ Only `"原文" = "译文"` lines are recognized (that table has exactly this shape).
local function read_lang()
  local fh = io.open(DIR .. "/lang/zh-CN.toml", "r")
  if not fh then
    error("读不到 plugins/git/lang/zh-CN.toml")
  end
  local map = {}
  for line in fh:lines() do
    local k, v = line:match('^"(.+)" = "(.+)"$')
    if k then
      map[k] = v
    end
  end
  fh:close()
  return map
end

local LANG = read_lang()

--- Fetch a translation; if missing from the table, **error immediately** (don't silently fall back to the source—that would turn "table missing an entry"
--- into "assertion testing English", and that table is exactly what we're pinning down here).
local function zh(key)
  local s = LANG[key]
  if not s then
    error("zh-CN.toml 里没有这条键：" .. key)
  end
  return s
end

local fails, checks = 0, 0
local function eq(actual, want, what)
  checks = checks + 1
  if actual == want then
    print("  ok   " .. what)
  else
    fails = fails + 1
    print("  FAIL " .. what .. "\n         want [" .. tostring(want) .. "]\n         got  [" .. tostring(actual) .. "]")
  end
end

-- ── Stub host ────────────────────────────────────────────────────────────────
--
-- Shape **copied from `src-tauri/src/lua/api/git.rs`**: `status` gives `{code, raw, stderr}`,
-- `run` gives `{code, stdout, stderr, ok}`, `log_graph` gives `{ok, rows, stderr}`,
-- `parse_status` gives `{branch, entries}`, `diff` gives `{code, text, stderr}`.

local RUNS = {}      -- 跑过的每条 argv（拼成一行），断言"点这一下真去问 git 了吗"
local COMMANDS = {}  -- 注册过的命令
local PANELS = {}    -- 声明过的面板
local MENUS = {}     -- 声明过的菜单项
local NOTIFY = {}    -- 弹过的提示
local REFRESHES = 0  -- `nota.ui.refresh` 的次数
local REVIEWS = {}   -- `nota.ui.review` 的参数（`nil` 记成 "<nil>"）
local EMITS = {}     -- 广播过的事件通道
local LOGS = {}      -- `nota.log.warn` 的字
local STATUSES = 0   -- `nota.git.status` 问了几次

-- Fake repo: three commits, `c1` earliest. `--is-ancestor`'s criterion is the order in this table.
local HISTORY = { "c1", "c2", "c3" }
local function index_of(h)
  for i, x in ipairs(HISTORY) do
    if x == h then
      return i
    end
  end
  return nil
end

local SC = {
  repo = true,      -- 是不是 git 仓库
  identity = true,  -- `git var GIT_AUTHOR_IDENT` 算不算得出来
  branch = "main",
  entries = {},     -- `parse_status` 回的那张清单
}

local function res(code, stdout, stderr)
  return { code = code, stdout = stdout or "", stderr = stderr or "", ok = code == 0 }
end

local function ran(prefix)
  for _, line in ipairs(RUNS) do
    if line:sub(1, #prefix) == prefix then
      return true
    end
  end
  return false
end

local nota = {
  log = { warn = function(m) LOGS[#LOGS + 1] = m end },
  i18n = { text = function(fmt) return LANG[fmt] end },
  event = { emit = function(chan) EMITS[#EMITS + 1] = chan end },
  command = { register = function(id, fn) COMMANDS[id] = fn end },
  ui = {
    register_panel = function(spec) PANELS[spec.id] = spec end,
    register_menu = function(spec) MENUS[#MENUS + 1] = spec end,
    notify = function(msg, tone) NOTIFY[#NOTIFY + 1] = { msg = msg, tone = tone } end,
    refresh = function() REFRESHES = REFRESHES + 1 end,
    review = function(what) REVIEWS[#REVIEWS + 1] = what == nil and "<nil>" or tostring(what) end,
    stream = function() end,
  },
  git = {
    run = function(argv)
      RUNS[#RUNS + 1] = table.concat(argv, " ")
      local c = argv[1]
      if c == "merge-base" then
        -- `merge-base --is-ancestor <前者> <后者>`: exit code 0 = former is ancestor of latter.
        local a, b = index_of(argv[3]), index_of(argv[4])
        return res((a and b and a <= b) and 0 or 1)
      end
      if c == "var" then
        if SC.identity then
          return res(0, "Nota <you@example.com> 1 +0000\n")
        end
        return res(1, "", "fatal: unable to auto-detect email address")
      end
      if c == "rev-parse" then
        if argv[2] == "--verify" then
          -- "never committed yet"—this stub answers "has commits" (the other branch is in (7)).
          return res(SC.repo and 0 or 128, "c3\n")
        end
        return res(0, "/tmp/nota-stub\n")
      end
      return res(0, "")
    end,
    status = function()
      STATUSES = STATUSES + 1
      if not SC.repo then
        return { code = 128, raw = "", stderr = "fatal: not a git repository" }
      end
      return { code = 0, raw = "<porcelain -z>", stderr = "" }
    end,
    parse_status = function()
      return { branch = SC.branch, entries = SC.entries }
    end,
    log_graph = function()
      if not SC.repo then
        return { ok = false, code = 128, stderr = "fatal: not a git repository", rows = {} }
      end
      local rows = {
        { art = "*", hash = "c3", parent = "c2", refs = "HEAD -> main", subject = "第三个" },
        { art = "|" },                                   -- 纯连接线行
        { art = "*", hash = "c2", parent = "c1", refs = "", subject = "第二个" },
        { art = "*", hash = "c1", parent = "", refs = "", subject = "第一个" },
      }
      return { ok = true, code = 0, stderr = "", rows = rows }
    end,
    diff = function()
      return { code = 0, text = "", stderr = "" }
    end,
    repo_root = function()
      return "/tmp/nota-stub"
    end,
  },
  -- The diff half is resolved by the **host** (`nota.diff.parse_unified`, `src-tauri/src/lua/
  -- api/unified_diff.rs`); here we give a fixed resolution: one file, two lines. ⚠️ If given an empty table,
  -- "was the diff block drawn" would always be false, making that whole family of assertions tautological.
  diff = {
    parse_unified = function()
      return {
        {
          path = "a.md",
          lines = {
            { op = "del", text = "-旧的那一行" },
            { op = "add", text = "+新的那一行" },
          },
        },
      }
    end,
  },
}

-- ── Pull panel / pull editor-area copy ────────────────────────────────────────────────

local function render(id)
  local spec = PANELS[id]
  if not spec then
    error("没有注册 id = " .. id .. " 的面板")
  end
  return spec.render()
end

local function kinds(blocks)
  local out = {}
  for _, b in ipairs(blocks) do
    out[#out + 1] = b.kind
  end
  return table.concat(out, ",")
end

local function has_kind(blocks, kind)
  for _, b in ipairs(blocks) do
    if b.kind == kind then
      return true
    end
  end
  return false
end

local function has_text(blocks, want)
  for _, b in ipairs(blocks) do
    -- ⚠️ Looks at **all** blocks with `text`, not just `kind = "text"`:
    -- titles (`heading`) also carry `text`, and several strings argued here are titles
    -- ("Diff", "%s → %s between", "not a git repository here").
    if b.text == want then
      return true
    end
  end
  return false
end

--- **Label** of buttons / the thing on the graph line (`label`). The button texts on the panel are here.
local function has_label(blocks, want)
  for _, b in ipairs(blocks) do
    if b.items then
      for _, item in ipairs(b.items) do
        if item.label == want then
          return true
        end
      end
    end
  end
  return false
end

--- Every line of text in the panel's graph (the commit column).
local function graph_texts(blocks)
  for _, b in ipairs(blocks) do
    if b.kind == "graph" then
      local out = {}
      for _, item in ipairs(b.items) do
        out[#out + 1] = item.text
      end
      return out
    end
  end
  return nil
end

local M = dofile(DIR .. "/main.lua")

-- ── (1) Load: the on_load refresh is **silent** ───────────────────────────────
print("(1) 加载：还没开文件夹时不许弹警告")
SC.repo = false
M.on_load(nota)
eq(#NOTIFY, 0, "on_load 时不是仓库 ⇒ 一声不响（silent）")
eq(#LOGS, 0, "on_load 也没报错")
eq(STATUSES, 1, "on_load 真问过 git 一次")

-- ── (2) ★ User's 2026-10-09 screenshot: panel still renders after opening commit tree ────────────────
print("(2) ★ 开提交树（那张截图的回归测试）")
SC.repo = true
COMMANDS.toggle_graph({})
do
  local ok, blocks = pcall(render, "git")
  eq(ok, true, "★ 面板渲染没抛错（原来这里炸在 `#picked`）")
  eq(has_kind(blocks, "graph"), true, "提交树那一块画出来了")
  local rows = graph_texts(blocks)
  eq(rows ~= nil and #rows, 4, "四行（三个提交 + 一行纯连接线）")
  eq(rows[1], "c3  HEAD -> main · 第三个", "第一行：短哈希 + 分支标签 + 标题")
  eq(has_text(blocks, zh("Selected: %s"):format("c3")), false, "一个都没选 ⇒ 不画「已选」那一行")
end

-- ── (3) Select two: written out, direction normalized, the pair laid out below ───────────────────────────
print("(3) 选两个提交：方向理正（早的在前）")
COMMANDS.pick_commit({ hash = "c3" })
do
  local blocks = render("git")
  eq(has_text(blocks, zh("Selected: %s"):format("c3")), true, "选一个就写出来")
  eq(has_text(blocks, zh("Between %s → %s"):format("c3", "c2")), false,
     "只选了一个 ⇒ 不画「某一对」那一屏（自相矛盾的那一半）")
end

COMMANDS.pick_commit({ hash = "c2" })
do
  local blocks = render("git")
  eq(has_text(blocks, zh("Selected: %s"):format("c3、c2")), true, "「已选」按点击顺序写")
  eq(has_text(blocks, zh("Between %s → %s"):format("c2", "c3")), true,
     "点的是 3、2，画出来的是 c2 → c3（方向理正）")
  eq(has_kind(blocks, "diff"), true, "选了两个 ⇒ 底下摊开那一对")
end

-- ── (4) Cancel / full evicts earliest ──────────────────────────────────────────────
print("(4) 取消一个 ⇒ 那一对也收掉；满了再点 ⇒ 挤掉最早的")
COMMANDS.pick_commit({ hash = "c3" })
do
  local blocks = render("git")
  eq(has_text(blocks, zh("Selected: %s"):format("c2")), true, "取消 c3 之后只剩 c2")
  eq(has_text(blocks, zh("Between %s → %s"):format("c2", "c3")), false,
     "不成对 ⇒ 底下那一对收掉")
end

COMMANDS.clear_pick({})
COMMANDS.pick_commit({ hash = "c2" })
COMMANDS.pick_commit({ hash = "c3" })
COMMANDS.pick_commit({ hash = "c1" })
do
  local blocks = render("git")
  eq(has_text(blocks, zh("Selected: %s"):format("c3、c1")), true, "满了再点 = 挤掉最早那个")
  eq(has_text(blocks, zh("Between %s → %s"):format("c1", "c3")), true, "留下的两个照样理正方向")
end

-- ── (5) Click a key on the tree: view diff of this commit vs its parent ───────────────────────────
print("(5) 点左边的键 ⇒ 看「父 → 它」；编辑区那一份摊的是同一对")
COMMANDS.clear_pick({})
COMMANDS.bond_diff({ hash = "c2", parent = "c1" })
do
  local blocks = render("git")
  eq(has_text(blocks, zh("Between %s → %s"):format("c1", "c2")), true, "右栏摊的是 c1 → c2")
  eq(has_kind(blocks, "buttons"), true, "那一屏带「清空选择」那颗按钮")
  local ok, review = pcall(render, "review")
  eq(ok, true, "编辑区那一份渲染得出来")
  eq(has_text(review, zh("Between %s → %s"):format("c1", "c2")), true, "编辑区摊的**就是**同一对")
end

-- ── (6) Clear selection ⇒ editor area returns to working-tree copy ────────────────────────────────────
print("(6) 清空选择 ⇒ 编辑区回到「工作区 vs 最后一次提交」")
COMMANDS.clear_pick({})
do
  local review = render("review")
  eq(has_text(review, zh("Diff")), true, "标题回到「差异」")
  eq(has_text(review, zh("(red = removed, green = added, blue = where, grey = file info)")), true,
     "颜色说明那句也画着")
end

-- ── (7) Root commit key ⇒ `git show` (compare with empty tree) ────────────────────────────────
print("(7) 根提交没有父 ⇒ 走 git show")
RUNS = {}
COMMANDS.bond_diff({ hash = "c1", parent = "" })
do
  local blocks = render("git")
  eq(has_text(blocks, zh("The first commit %s (everything counts as newly added)"):format("c1")), true,
     "那一屏说的是「第一次提交（全部都算新加的）」")
  eq(ran("show --no-color -U3 --format= c1"), true, "真跑了 git show（`--format=` 是空格式）")
end

-- ── (8) Commit: identity gate comes after add ────────────────────────────────────────
print("(8) 提交两半：正常提交 / 身份没配就不跑那条注定失败的 commit")
COMMANDS.clear_pick({})
RUNS, REVIEWS = {}, {}
do
  local r = COMMANDS.commit({ message = "改一下" })
  eq(r.ok, true, "提交成功")
  eq(ran("add -A"), true, "先 add -A")
  eq(ran("commit -m 改一下"), true, "再 commit -m")
  eq(REVIEWS[#REVIEWS], "<nil>", "提交完把编辑区那一份收掉（nota.ui.review(nil)）")
end

do
  SC.identity = false
  RUNS, NOTIFY = {}, {}
  local r = COMMANDS.commit({ message = "改一下" })
  eq(r.ok, false, "身份没配 ⇒ 不提交")
  eq(ran("commit -m"), false, "★ 那条注定失败的 commit 一次都不跑")
  eq(ran("add -A"), true, "但 add 已经跑过了（判据：身份那道闸在 add 之后）")
  -- ⚠️ `M.commit` only **returns** `{ok = false, error = …}`; showing the prompt is done by the command layer
  -- (`nota.command.register("commit", …)`)—don't conflate the two.
  eq(#NOTIFY, 1, "命令那一层说了一句")
  eq(NOTIFY[1].tone, "error", "语气是错误")
  eq(NOTIFY[1].msg, zh("Set the Git identity (name and email) first — git will not commit without it."),
     "说的就是「先填身份」那句（译文）")
  SC.identity = true
end

do
  local r = COMMANDS.commit({ message = "" })
  eq(r.ok, false, "空提交信息 ⇒ 直接拒绝")
  eq(r.error, zh("The commit message cannot be empty"), "那句拒绝是译文")
end

-- ── (9) Not a repo: panel offers a way out, only speaks up on explicit refresh ───────────────────────
print("(9) 不是仓库那一屏")
SC.repo = false
NOTIFY = {}
do
  local blocks = render("git")
  eq(has_text(blocks, zh("This is not a git repository")), true, "画「这里不是 git 仓库」")
  eq(has_kind(blocks, "buttons"), true, "那一屏里有出路（初始化仓库 / 再试一次）")
end

COMMANDS.refresh({})
eq(#NOTIFY, 1, "用户主动点刷新 ⇒ 说一声")
eq(NOTIFY[1].tone, "warn", "语气是警示")

do
  local review = render("review")
  eq(has_text(review, zh("This is not a git repository")), true, "编辑区那一屏共用同一份")
end
SC.repo = true

-- ── (10) The diff toggle: display only, both places change together ────────────────────────────────
print("(10) 收起 / 展开差异：只改显示，不碰 git")
COMMANDS.clear_pick({})
do
  eq(has_kind(render("git"), "diff"), true, "默认面板里画着差异")
  eq(has_label(render("git"), zh("Hide diff")), true, "按钮写着「收起差异」")
  COMMANDS.toggle_diff({})
  eq(has_kind(render("git"), "diff"), false, "收起之后面板里不画了")
  eq(has_label(render("git"), zh("Show diff")), true, "那颗按钮改成「看差异」")
  -- ⚠️ **The editor-area copy is not governed by this toggle**: it's expanded by the user pressing "view in editor",
  -- and once expanded it should stay expanded (`review_blocks` has no `diff.show()` entry; this is intentional).
  eq(has_kind(render("review"), "diff"), true, "编辑区那一份照旧画着")
  COMMANDS.toggle_diff({})
  eq(has_kind(render("git"), "diff"), true, "再点一次又画回来")
end

-- ── (11) Broadcast: change list sent to other plugins, the UI sentence is a separate one ────────────────────
print("(11) 刷新会广播 `git:status`，并让界面重拉")
EMITS, REFRESHES = {}, 0
SC.entries = { { state = "modified", path = "a.md" } }
COMMANDS.refresh({})
eq(EMITS[#EMITS], "git:status", "广播的通道名")
eq(REFRESHES > 0, true, "也让界面重拉了一次")
do
  local blocks = render("git")
  eq(blocks[1].kind, "heading", "第一块是分支名")
  eq(blocks[1].text, "main", "分支名就是 git 报的那个")
  eq(blocks[2].kind, "list", "第二块是改动清单")
  eq(blocks[2].items[1].title, "a.md", "清单里那一条的路径写在 `title` 上")
  eq(blocks[2].items[1].badge, zh("modified"), "那一条的状态是译文")
  eq(blocks[2].items[1].tone, "warn", "语气跟着状态走（已修改 = 警示色）")
  eq(blocks[2].items[1].subtitle, "", "不是重命名 ⇒ 副标题是空串（不是 nil）")
end

-- ── Summary ──────────────────────────────────────────────────────────────────
print("")
if fails == 0 then
  print(("ALL PASS（%d 条断言）"):format(checks))
  os.exit(0)
end
print(("%d 条 FAIL（共 %d 条断言）"):format(fails, checks))
os.exit(1)
