-- Writing stats (formerly "writing cardiogram"): **headless state-machine test** (runs `plugins/stats/main.lua`).
--
-- How to run (from repo root, **must use the container's lua**):
--
-- ```sh
-- podman exec -u 1000 -w "$PWD" tauri-dev lua tools/stats-state-test.lua
-- ```
--
-- Why it exists: this batch's behavior is all about "how time advances" (sampling, gaps, pause, settlement, freeze),
-- and **clicking buttons in the open window only shows one instant**—the `GAP_MS` (15 s) and `MIN_SPAN_MS`
-- (10 s) branches are nearly impossible to set up by hand. Here `nota` is stubbed and the clock is driven by the test,
-- so every branch can be set up precisely and runs in milliseconds.
--
-- ⚠️ **It caught a real bug**: the big number should freeze while paused, but the first version kept dropping
-- during pause (69 → 53)—the open-window frame looked "normal"; only laying out both timelines revealed it.
-- Section (10) is its regression test.
--
-- ⚠️ Assertions are written in **Chinese**, taken from `plugins/stats/lang/zh-CN.toml` (the stub really reads that table,
-- see `read_lang` below). So **changing copy requires changing this in the same batch**: change the English source in `main.lua`
-- or change the translation, and this file goes red.
--
-- ⚠️⚠️ **Identifiers must be ASCII**: Chinese identifiers are a Lua syntax error (the same pitfall is noted at the top of `main.lua`),
-- and the first version of this file fell into it.
--
-- ⚠️ Paths are **resolved relative to the script's own location** (`arg[0]`), not hardcoded absolute repo paths: wherever anyone clones it,
-- it runs. So **you must run from the repo root** (the command above does).
--
-- ⚠️ The `time` / `data` in the stub must have a shape `pcall` can accept: both plugin sites wrap them in
-- `pcall` ("if you can't get it, don't say it", same rule as `document.stats()`).
--
-- # Two instances, two paths
--
-- After adding "today's ledger" on 2026-09-27 (`nota.time` + `nota.data`), the plugin has **two
-- branches**, and both must be tested:
--
-- * **First instance** ((1)~(11)): the stub has **no** `time` / `data`—the "can't get a time
-- source" path. The whole "today" section should be absent (no row and no button on the panel),
-- while the current round is still recorded as usual.
-- * **Second instance** ((12)~): the stub **has** `time` (fake wall clock, starting 2026-09-27
-- 22:00) and `data` (fake disk). Here we test both ledgers with the same semantics, cross-day paging, the scales on both share images,
-- and persist/read-back/keep-only-last-seven-days.
-- * **Third instance** ((23)): covers one thing only—what the big number should be right after "resume". It is a separate instance
-- because that case requires **idling for 90 seconds**, which would skew all assertions in the first two timelines.
-- * **Fourth instance** ((24)): the Δt window cell (added 2026-10-04, user request: "count typing within a
-- delta t, t adjustable via a slider on the settings page"). It needs the stub `opts.settings`—
-- earlier instances **lack** that object, which is exactly the (24d) "if unreadable, default to 5 seconds" path.

local HERE = (arg and arg[0] or ""):match("^(.*)[/\\][^/\\]*$") or "."
local MAIN = HERE .. "/../plugins/stats/main.lua"

-- ⚠️⚠️ **The Chinese table must be really read from `lang/zh-CN.toml`** (fixed 2026-10-04, see file header).
-- The stub's `i18n.text` used to always return `nil`, so `T()` all fell back to **English source**—while
-- the assertions below are in Chinese. After the plugin switched on 2026-09-28 to "English in code, Chinese in lang table",
-- this test **silently rotted entirely** (67 FAILs, unnoticed: it isn't in the four gates).
--
-- Now the stub **really reads that table**: the Chinese in assertions is evidence of two things at once—"this source string is in the table" and
-- "the translation is this string". If any entry is missing, this goes red immediately.
--
-- ⚠️ Only `"原文" = "译文"` lines are recognized (the table has only that shape). ⚠️ The quotes in keys/values
-- are all **Chinese** `“「`, none are ASCII `"`, so the greedy match below won't split wrongly.
local function read_lang()
  local fh = io.open(HERE .. "/../plugins/stats/lang/zh-CN.toml", "r")
  if not fh then
    error("读不到 plugins/stats/lang/zh-CN.toml")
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

-- ⚠️ Since 2026-09-27 `main.lua` does `require("ticks")` (plugin is multi-file). In the **sandbox** that require
-- is handled by the host and only searches the plugin's own directory (`lua/mod.rs`'s `装require`); here it's **real Lua
-- `require`**, so we must add that directory to `package.path` ourselves (the default `./?.lua` is relative to the **current
-- working directory**, so running from repo root won't find `plugins/stats/ticks.lua`).
package.path = HERE .. "/../plugins/stats/?.lua;" .. package.path

local fails = 0
-- ⚠️ Also count **how many actually ran**: `docs/06` §5.29b has always said "24 groups / N cases",
-- and that N used to be **counted by hand** (methods differed; each change required guessing). From 2026-10-07
-- this file reports it itself—copy the last line, no second counting method.
local checks = 0
local function eq(actual, want, what)
  checks = checks + 1
  if actual == want then
    print("  ok   " .. what .. " = " .. tostring(actual))
  else
    fails = fails + 1
    print("  FAIL " .. what .. ": want [" .. tostring(want) .. "] got [" .. tostring(actual) .. "]")
  end
end

-- Fake wall clock: starts 2026-09-27 22:00; `ms` is the plugin's **monotonic** clock reading.
-- ⚠️ Only advances within September (this test doesn't need month-end).
local function wall(ms)
  local total = 22 * 60 + math.floor(ms / 60000)
  local day, mi = math.floor(total / 1440), total % 1440
  return {
    now_ms = ms,
    ymd = string.format("2026-09-%02d", 27 + day),
    y = 2026,
    mo = 9,
    d = 27 + day,
    hh = math.floor(mi / 60),
    mi = mi % 60,
  }
end

-- A stub. When `opts.time` / `opts.data` are false, **don't provide** those two APIs: that's exactly the first instance's
-- "can't get time source" path. `opts.store` can be preloaded with a prepared "disk".
local function make_nota(opts)
  local box = { cmds = {}, store = opts.store or {}, writes = 0, now = 0, words = 100, path = "A" }
  local n = {
    i18n = { text = function(s) return LANG[s] end },
    ui = {
      register_panel = function(spec)
        box.panel, box.id = spec, spec.id
        return spec.id
      end,
      refresh = function() end,
      review = function(id) box.review = id end,
      notify = function() end,
    },
    command = { register = function(name, fn) box.cmds[name] = fn end },
    document = {
      stats = function()
        return { words = box.words, lines = 1, clock_ms = box.now, path = box.path }
      end,
    },
  }
  if opts.time then
    n.time = { now = function() return wall(box.now) end }
  end
  -- ⚠️ Settings stub (added 2026-10-04): `opts.settings` is the value behind the slider on the "Settings → Extensions" page.
  -- **Not providing this object** (`opts.settings` false) is also a path to test
  -- —the plugin must fall back to default 5 seconds (see (24d)). ⚠️ The table is held by the caller; modifying it means "user dragged the slider".
  if opts.settings then
    n.settings = { get = function(k) return opts.settings[k] end }
  end
  if opts.data then
    n.data = {
      read = function(name) return box.store[name] end,
      write = function(name, text)
        box.store[name] = text
        box.writes = box.writes + 1
        return true
      end,
      remove = function(name) box.store[name] = nil; return true end,
      dir = function() return "/tmp/nota-stats-test" end,
    }
  end
  return n, box
end

local function load(opts)
  local n, box = make_nota(opts)
  -- ⚠️ Clear those **module-level caches**: in the sandbox **each plugin load is a fresh Lua** (`lua/mod.rs`
  -- does one `硬化的_lua()`), so module caches don't cross instances anyway. If not cleared, the second instance gets the first instance's
  -- `ticks` / `long` / `cards` already bound to translations (all three have `T`), and "instances cross-contaminating" issues
  -- can't be tested. ⚠️ `ledger` has no `T`, but like the others it's "one per plugin", so clear it too to avoid
  -- forgetting this line when adding state later. ⚠️ `cards` (added 2026-10-04) too—if its own `T`
  -- stub isn't cleared, the second instance's ②④ blocks will draw with the first instance's accessor. ⚠️ `share` (split out the same day,
  -- second batch) likewise: the ③ buttons and three share cards are all inside it.
  package.loaded.ticks = nil
  package.loaded.long = nil
  package.loaded.ledger = nil
  package.loaded.cards = nil
  package.loaded.share = nil
  local mod = dofile(MAIN)
  mod.on_load(n)
  return mod, box
end

-- Advance clock / change word count / switch document, then pull the panel once (what the host tick does)
local function step(box, t, c, p)
  box.now, box.words = t, c
  if p then box.path = p end
  return box.panel.render()
end

local function blk(blocks, kind)
  for _, b in ipairs(blocks) do
    if b.kind == kind then return b end
  end
end

local function fields(blocks)
  local b, out = blk(blocks, "fields"), {}
  if b then
    for _, it in ipairs(b.items) do out[it.label] = it.value end
  end
  return out
end

--- **Every group** of buttons on the panel.
-- ⚠️ Since 2026-10-04 the panel has **two** button sites: ③ the toggle for this round (+ "stop"),
-- ④ the three share-image buttons under the record card. Within a group join with `+`, between groups separate with ` | `.
-- ⚠️ **Don't take only the first group**: then "did ④'s three appear when they should" can't be tested,
-- and they are the only observation point for the "is there anything to share" criterion (`needs`).
local function buttons(blocks)
  local groups = {}
  for _, b in ipairs(blocks) do
    if b.kind == "buttons" then
      local one = {}
      for _, it in ipairs(b.items) do table.insert(one, it.label) end
      table.insert(groups, table.concat(one, "+"))
    end
  end
  return table.concat(groups, " | ")
end

--- That record-card list block (`kind = "cards"`, added 2026-10-04). If absent, return `nil`.
local function cards(blocks)
  return blk(blocks, "cards")
end

--- **One entry** in the record-card list. Identified by icon: `round` (this round) / `today` (today) / `long` (long-term).
local function card(blocks, icon)
  local b = blk(blocks, "cards")
  if not b then return nil end
  for _, it in ipairs(b.items) do
    if it.icon == icon then return it end
  end
end

--- Render one record card as a line: `20 字（今天 · 1 轮）`. If absent, return `(no today card)`.
-- ⚠️ Compare big number, unit, and small text **together**: these three are all the info in this block; comparing separately misses
-- "count right but small text wrong".
local function record(blocks, icon)
  local c = card(blocks, icon)
  if not c then return "(no " .. icon .. " card)" end
  return c.value .. " " .. c.unit .. "（" .. c.caption .. "）"
end

--- The summary line below (`整篇文档 140 字` → `"140 字"`). If absent, return `(no total)`.
local function total(blocks)
  local b = blk(blocks, "cards")
  if not b or not b.total then return "(no total)" end
  return b.total.value .. " " .. b.total.unit
end

--- The big number on this round's record card (formerly the standalone curve's `bignum`, folded into the card 2026-10-04).
--- ⚠️ Empty string renders as a dash in the render layer; mark it as `-` here (same rule).
local function bignum(blocks)
  local c = card(blocks, "round")
  if not c then return "(no round card)" end
  if c.value == "" then return "-" end
  return c.value
end

--- Number of points on this round's card curve.
local function npoints(blocks)
  local c = card(blocks, "round")
  if not c then return -1 end
  return #c.points
end

local function hasText(blocks, want)
  for _, b in ipairs(blocks) do
    if b.kind == "text" and b.text == want then return true end
  end
  return false
end

-- Render a chart's scale as "pos=label|pos=label" (pos with three decimals) for easy comparison.
local function ticks(blocks, kind)
  local b = blk(blocks, kind or "chart")
  if not b or not b.x_ticks then return "(no ticks)" end
  local out = {}
  for _, t in ipairs(b.x_ticks) do
    table.insert(out, string.format("%.3f=%s", t.at, t.label))
  end
  return table.concat(out, "|")
end

-- Count days in the ledger (number of `d ` lines).
-- ⚠️ Date format is not validated: the 405 days in the latter half of (19) use **fake dates** (like `1000-0001`);
-- they just need to be numerous and sortable—that section tests "sort then drop oldest", date validity is irrelevant.
local function day_lines(text)
  local n = 0
  for _ in text:gmatch("d %S+ ") do n = n + 1 end
  return n
end

-- `n` → `YYYY-MM-DD` (Howard Hinnant's `civil_from_days`, inverse of `tk.day_number`).
-- ⚠️ This test **deliberately reimplements it**: if derived from `tk.day_number`, a sign error in that function
-- would be wrong on both sides and test nothing. The hardcoded numbers in (21) below come from another implementation
-- (Python's `datetime.date`); only matching both ways counts as correct.
local function civil_text(n)
  local z = n + 719468
  local era = math.floor(z / 146097)
  local doe = z - era * 146097
  local yoe = math.floor((doe - math.floor(doe / 1460) + math.floor(doe / 36524) - math.floor(doe / 146096)) / 365)
  local y = yoe + era * 400
  local doy = doe - (365 * yoe + math.floor(yoe / 4) - math.floor(yoe / 100))
  local mp = math.floor((5 * doy + 2) / 153)
  local d = doy - math.floor((153 * mp + 2) / 5) + 1
  local m = mp + (mp < 10 and 3 or -9)
  if m <= 2 then y = y + 1 end
  return string.format("%04d-%02d-%02d", y, m, d)
end

-- ============ First instance: stub has no time / data ==========================

local _, box1 = load({})
local panel, cmds = box1.panel, box1.cmds

print("-- (1) idle --")
assert(panel ~= nil, "panel not registered")
-- ⚠️ Panel id is `stats`: renamed from `heartbeat` with the plugin rename on 2026-09-27
-- (no users yet, so no one-time migration; see the note at the top of `plugins/stats/plugin.toml`).
assert(box1.id == "stats", "panel id")
assert(panel.live == true, "live is not true")
local s = step(box1, 0, 100)
eq(buttons(s), "开始记录", "buttons (no time source -> nothing to share either)")
eq(total(s), "100 字", "the summary row carries the whole document")
-- ⚠️ **From 2026-10-07 the idle screen also draws the current-round card** (user: "default watch face"):
-- opening the panel should show the sports-watch face—big number 0, empty curve, small text "this round · 0 chars · 0 s".
-- So here it changed from `(no round card)` to "one entry, and it's the all-zero one".
eq(#cards(s).items, 1, "the idle screen carries the round card (and only it, without a time source)")
eq(
  record(s, "round"),
  "0 字 / 分钟（本轮 · 0 字 · 0 秒）",
  "the idle round card reads zero, not a dash"
)
eq(bignum(s), "0", "bignum on the idle screen is 0 (a dash is for 'running but no sample yet')")

print("-- (2) start -> sampling --")
cmds.start()
s = step(box1, 2000, 100)
eq(buttons(s), "暂停+终止", "buttons")
eq(fields(s)["本轮写了"], "0 字", "written right after start")
s = step(box1, 4000, 110)
s = step(box1, 6000, 125)
s = step(box1, 8000, 140)
eq(fields(s)["本轮写了"], "40 字", "written")
eq(fields(s)["记录时长"], "6 秒", "elapsed")
eq(total(s), "140 字", "whole doc (the summary row under the records)")
eq(npoints(s), 3, "plot points")

print("-- (3) switch document -> auto pause --")
s = step(box1, 10000, 5, "B")
eq(buttons(s), "继续+终止", "buttons")
eq(fields(s)["本轮写了"], "40 字", "written (unchanged)")
eq(fields(s)["记录时长"], "6 秒", "elapsed (unchanged)")
eq(hasText(s, "已暂停。这期间打的字不算进这一轮——按「继续」接着算。"), true, "pause notice")

print("-- (4) typing while paused does not count --")
s = step(box1, 14000, 60, "B")
eq(fields(s)["本轮写了"], "40 字", "written (55 words typed while paused)")
eq(fields(s)["记录时长"], "6 秒", "elapsed")

print("-- (5) resume --")
cmds.resume()
s = step(box1, 16000, 60, "B")
s = step(box1, 18000, 70, "B")
eq(buttons(s), "暂停+终止", "buttons")
eq(fields(s)["本轮写了"], "50 字", "written (only the 10 after resume)")
eq(fields(s)["记录时长"], "8 秒", "elapsed")
eq(npoints(s), 4, "plot points")

print("-- (6) gap -> accumulate but no point, no peak --")
-- The gap deliberately carries a HUGE delta (+1000): "accumulate only" and
-- "also plot it" differ only in the peak, so a small delta would not test it.
s = step(box1, 60000, 1070, "B")
eq(fields(s)["本轮写了"], "1050 字", "written (gap counted)")
eq(fields(s)["记录时长"], "50 秒", "elapsed (gap counted)")
eq(npoints(s), 4, "plot points (this tick left no point)")
eq(fields(s)["峰值速度"], "450 字/分钟", "peak (would be 1428 if the gap were plotted)")

print("-- (7) stop -> summary --")
cmds.stop()
s = step(box1, 62000, 1070, "B")
eq(buttons(s), "再来一轮 | 制作本轮分享图", "buttons (round card offered, day card not)")
eq(bignum(s), "1260", "the round card's big number = round average (1050 words / 50 s)")
eq(card(s, "round").unit, "字 / 分钟", "…and its unit")
eq(card(s, "round").caption, "本轮 · 1,050 字 · 50 秒", "small print: the round's own tally")
eq(total(s), "1,070 字", "the summary row (with the thousands separator)")

print("-- (8) done accumulates nothing (and doc switch does not pause) --")
s = step(box1, 120000, 9999, "B")
eq(fields(s)["本轮写了"], "1050 字", "written (frozen)")
eq(fields(s)["记录时长"], "50 秒", "elapsed (frozen)")
s = step(box1, 200000, 9999, "C")
eq(buttons(s), "再来一轮 | 制作本轮分享图", "buttons (done + doc switch is not a pause)")

print("-- (9) start another round -> reset --")
cmds.start()
s = step(box1, 202000, 9999, "C")
eq(fields(s)["本轮写了"], "0 字", "written")
eq(fields(s)["记录时长"], "0 秒", "elapsed")
eq(bignum(s), "-", "bignum (not enough samples yet)")

print("-- (10) bignum freezes while paused (regression: it used to keep sliding) --")
-- NOTE: start from 9999, the length step (9) left behind. Starting from a smaller
-- number makes the first tick look like a deletion (clamped to 0) and the count
-- comes out one sample short.
local t, c = 202000, 9999
for _ = 1, 8 do
  t, c = t + 2000, c + 20
  s = step(box1, t, c, "C")
end
eq(bignum(s), "600", "live reading (20 words every 2 s)")
cmds.pause()
s = step(box1, t + 2000, c, "C")
eq(bignum(s), "600", "right after pause")
s = step(box1, t + 22000, c, "C")
eq(bignum(s), "600", "still 600 twenty seconds later")

print("-- (11) still does not count while paused; resume counts only new --")
s = step(box1, t + 40000, c + 100, "C")
eq(fields(s)["本轮写了"], "160 字", "written (the 100 typed while paused do not count)")
cmds.resume()
s = step(box1, t + 42000, c + 100, "C")
s = step(box1, t + 44000, c + 130, "C")
eq(fields(s)["本轮写了"], "190 字", "written (the 30 after resume count)")

-- ============ Second instance: has time + data (today's ledger, share images, scales) ======

local _, box2 = load({ time = true, data = true })
local cmds2 = box2.cmds

print("-- (12) 今日那本账：同一支代码、同一口径 --")
s = step(box2, 0, 100)
eq(card(s, "today"), nil, "0 字的今天不占地方（那条记录已经建好了）")
cmds2.start()
eq(box2.writes, 1, "start flushes once (rounds +1)")
s = step(box2, 10000, 110) -- ⚠️ 这一枪只是重新立基线（「开始」把基线清了），+10 不算
s = step(box2, 20000, 130) -- +20，同一分钟（22:00）
eq(record(s, "today"), "20 字（今天 · 1 轮）", "today's record card")
eq(fields(s)["本轮写了"], "20 字", "round total is the same number")
eq(box2.writes, 1, "plain ticks do not write to disk")
s = step(box2, 440000, 190) -- 断档 7 分钟：+60 只累加
eq(record(s, "today"), "80 字（今天 · 1 轮）", "gap still counts into today")
s = step(box2, 450000, 200) -- +10，22:07
s = step(box2, 460000, 210) -- +10，22:07
eq(record(s, "today"), "100 字（今天 · 1 轮）", "today total")
eq(fields(s)["本轮写了"], "100 字", "round total (same accrual)")

print("-- (13) 暂停期间今日那本账也不动 --")
cmds2.pause()
s = step(box2, 470000, 310) -- 暂停里打 100 字
eq(record(s, "today"), "100 字（今天 · 1 轮）", "today unchanged while paused")
cmds2.resume()
cmds2.stop()

print("-- (14) 落盘：days.txt 的格式与内容 --")
local f = box2.store["days.txt"]
eq(type(f) == "string", true, "days.txt written")
eq(f:match("^v1\n") ~= nil, true, "first line is the version")
eq(f:match("d 2026%-09%-27 100 450000 120 1\n") ~= nil, true, "d line: ymd words ms peak rounds")
eq(f:match("m 2026%-09%-27 1320 20\n") ~= nil, true, "m line: 22:00 -> 20 words")
eq(f:match("m 2026%-09%-27 1327 20\n") ~= nil, true, "m line: 22:07 -> 20 words")

print("-- (15) 本轮分享图：字段、点数、刻度 --")
cmds2.share_round()
s = step(box2, 460000, 210)
local sh = blk(s, "share")
eq(card ~= nil, true, "share screen is up")
eq(buttons(s), "返回", "share screen has one button")
eq(sh.title, "写作统计", "title")
eq(sh.subtitle, "Writing Stats", "subtitle")
eq(sh.date, "2026年9月27日 22:07", "date line")
eq(sh.label, "本轮平均速度", "big number label")
eq(sh.value, "13", "round average (100 words / 450 s)")
eq(sh.unit, "字 / 分钟", "unit")
eq(#sh.points, 8, "8 round-minutes (0..7)")
eq(sh.points[1], 20, "minute 0")
eq(sh.points[2], 0, "minute 1 is a zero, not skipped")
eq(sh.points[8], 20, "minute 7")
eq(ticks(s, "share"), "0.000=开始|0.571=4 分|1.000=结束", "round card x ticks")
eq(sh.stats[1].k .. sh.stats[1].v .. sh.stats[1].small, "总字数100字", "stat 1")
eq(sh.stats[2].k .. sh.stats[2].v, "时长7:30", "stat 2 (colon clock, not 7 分 30 秒)")
eq(sh.stats[3].k .. sh.stats[3].v .. sh.stats[3].small, "峰值120字/分钟", "stat 3")
eq(sh.foot, "这一轮，你写下了 100 个字", "foot")
eq(sh.file, "nota-stats-round-20260927-2207.png", "file name")

print("-- (16) 今日分享图：钟点刻度、补 0、文件名带日期 --")
cmds2.share_close()
cmds2.share_day()
s = step(box2, 460000, 210)
sh = blk(s, "share")
eq(sh.label, "今日平均速度", "big number label")
eq(sh.value, "13", "today average")
eq(#sh.points, 8, "8 numbers of the day (22:00..22:07)")
eq(sh.points[1], 20, "22:00")
eq(sh.points[2], 0, "22:01 is a zero (the panel was not open)")
eq(sh.points[8], 20, "22:07")
eq(ticks(s, "share"), "0.000=22:00|0.571=22:04|1.000=22:07", "day card x ticks are clock times")
eq(sh.stats[1].k .. sh.stats[1].v .. sh.stats[1].small, "今日写了100字", "stat 1")
eq(sh.stats[3].k .. sh.stats[3].v .. sh.stats[3].small, "今日峰值120字/分钟", "stat 3")
eq(sh.foot, "今天，你写下了 100 个字", "foot")
eq(sh.file, "nota-stats-day-2026-09-27.png", "file name carries the date")
cmds2.share_close()
s = step(box2, 460000, 210)
eq(buttons(s), "再来一轮 | 制作本轮分享图+制作今日分享图", "back to the done screen")

print("-- (17) 跨天：翻页不是清零 --")
cmds2.start() -- 新一轮（此刻还是 09-27，所以那一轮记在 09-27 头上）
s = step(box2, 470000, 210) -- 这一枪只是重新立基线
eq(record(s, "today"), "100 字（今天 · 2 轮）", "rounds counter went up on the day it started")
s = step(box2, 7260000, 240) -- 2026-09-28 00:01（断档 1 小时 53 分）：+30 记到新的一天
eq(record(s, "today"), "30 字（今天 · 0 轮）", "the new day starts its own account")
eq(fields(s)["本轮写了"], "30 字", "the round carried over midnight")
cmds2.stop()
f = box2.store["days.txt"]
eq(f:match("d 2026%-09%-27 100 450000 120 2\n") ~= nil, true, "yesterday's line is still there")
eq(f:match("d 2026%-09%-28 30 ") ~= nil, true, "and today's line is appended")
eq(f:match("^v1\nd 2026%-09%-27") ~= nil, true, "days are written in date order")

print("-- (18) 重新加载：账读得回来（含分钟格）--")
local _, box3 = load({ time = true, data = true, store = box2.store })
s = box3.panel.render() -- 这个实例的时钟又回到 2026-09-27 22:00
eq(record(s, "today"), "100 字（今天 · 2 轮）", "yesterday's account came back from disk")
box3.cmds.share_day()
s = box3.panel.render()
sh = blk(s, "share")
eq(#sh.points, 8, "the minute buckets came back too")
eq(sh.points[1], 20, "22:00")
eq(sh.points[8], 20, "22:07")

print("-- (19) 账本的两刀：日账留 400 天，分钟账只留最近 7 天 --")
-- ⚠️ Before 2026-09-27 it was "keep only 7 days total". The heatmap needs long-term (user: "record long-term data"),
-- so the daily ledger line now keeps 400 days, while the **minute ledger** (max 1440 lines/day) still keeps only 7 days—
-- two separate cuts; constants and rationale at the top of `ledger.lua`.
local lines, seed = { "v1" }, {}
for day = 1, 9 do
  table.insert(lines, string.format("d 2026-09-%02d 10 60000 60 1", day))
  -- Put one minute-ledger entry every day: this reveals which days got wiped.
  table.insert(lines, string.format("m 2026-09-%02d 600 5", day))
end
seed["days.txt"] = table.concat(lines, "\n") .. "\n"
local _, box4 = load({ time = true, data = true, store = seed })
box4.panel.render() -- 立"今天"那条（09-27）
box4.cmds.start() -- 脏了 → 落盘
local f4 = box4.store["days.txt"]
eq(day_lines(f4), 10, "day rows are all kept (ten days is far below 400)")
eq(f4:match("d 2026%-09%-01") ~= nil, true, "the oldest seeded day still has its day row")
eq(f4:match("d 2026%-09%-27") ~= nil, true, "today is there too")
-- The minute-ledger cut: after sorting `keys` ascending, keep only the last 7 days (09-04..09-09 + 09-27); the first three days
-- **lose only minute ledger, daily ledger kept** (the "how many chars that day" is in `d` lines, still needed by heatmap).
eq(f4:match("m 2026%-09%-03") == nil, true, "an old day's minute buckets are dropped")
eq(f4:match("m 2026%-09%-04") ~= nil, true, "the newest seven days keep theirs")
eq(f4:match("m 2026%-09%-09") ~= nil, true, "09-09 keeps its minute bucket")
eq(f4:match("d 2026%-09%-03") ~= nil, true, "…and that old day's day row survives")

-- The other half of the daily-ledger cut: beyond 400 days, drop from the **oldest** end. ⚠️ This section uses **fake dates**
-- (`1000-0001`): it only tests "sort then drop oldest few", and generating 405 real dates would require
-- rewriting the calendar in the test; fake dates all sort before `2026-09-27` (lexicographic), so the oldest are necessarily dropped.
local lines400 = { "v1" }
for k = 1, 405 do
  table.insert(lines400, string.format("d 1000-%04d 10 60000 60 1", k))
end
local _, box4b = load({
  time = true,
  data = true,
  store = { ["days.txt"] = table.concat(lines400, "\n") .. "\n" },
})
box4b.panel.render()
box4b.cmds.start()
local f4b = box4b.store["days.txt"]
eq(day_lines(f4b), 400, "the day rows are capped at 400")
eq(f4b:match("d 1000%-0001") == nil, true, "the oldest rows are the ones dropped")
eq(f4b:match("d 1000%-0405") ~= nil, true, "the newest seeded row survives")
eq(f4b:match("d 2026%-09%-27") ~= nil, true, "and today is there too")

print("-- (20) 全天：横轴变整点标尺（大一号），并且带上小格 --")
-- User 2026-09-27: "if it's a full day, use one-hour units for the x-axis scale" + "at hours, use
-- a slightly larger font to mark which hour". Here we set up a **ten-hour** day (09:00~19:00, ten chars every 10 seconds)
-- —this exercises the `ticks.day_ticks` branch, the only span where "on the hour" can be set up.
-- ⚠️ `wall()` starts at 09-27 22:00, so "next day 9 a.m." = (1440+540-1320) minutes.
-- ⚠️ **Advance only 10 seconds per shot** (not half an hour): two samples more than `GAP_MS` (15 s) apart is a gap;
-- such shots only add to the total, **don't fill minute cells** (that branch in `take_sample`)—with half-hour shots,
-- the whole day's minute ledger would be empty and the chart couldn't be drawn. The first version got this wrong.
local _, box5 = load({ time = true, data = true })
box5.cmds.start()
local nine_am = (1440 + 540 - 1320) * 60000
for k = 0, 3600 do -- 3600 × 10 秒 = 10 小时
  step(box5, nine_am + k * 10000, 100 + 10 * k) -- 每 10 秒 +10 字
end
box5.cmds.stop()
box5.cmds.share_day()
s = box5.panel.render()
sh = blk(s, "share")
eq(sh.x_ticks[1].at, 0, "the first hour tick sits at the left edge")
eq(sh.x_ticks[1].label, "09:00", "hour labels are clock times")
eq(sh.x_ticks[1].big, true, "and they are marked big (大单位)")
eq(#sh.x_ticks, 11, "09:00..19:00 is 11 ticks (<= 13, the host's cap)")
eq(sh.x_ticks[11].label, "19:00", "the last tick is the last whole hour")
eq(sh.x_minor, 4, "quarter-hour minor ticks between the hours")
-- ⚠️ Every tick must be on the hour: if one isn't, `day_ticks` counts from `first` (then every tick
-- is like 09:07, all noise).
local all_whole = true
for _, t in ipairs(sh.x_ticks) do
  if not t.label:match("^%d%d:00$") then all_whole = false end
end
eq(all_whole, true, "every tick lands on a whole hour")
-- This round's card also has small ticks (that half is likewise "the instrument's scale").
box5.cmds.share_round()
s = box5.panel.render()
eq(blk(s, "share").x_minor, 4, "the round card has minor ticks too")

print("-- (21) 长期那本账：窗口、三个数、热力图那张卡 --")
-- First verify two pure-arithmetic utilities separately (the section at the tail of `ticks.lua`). ⚠️ Expected values are **hardcoded**,
-- from another implementation (Python's `datetime.date`): 2026-09-27 is Sunday, 20723 days since 1970-01-01,
-- this week's Monday is 09-21 (20717).
-- ⚠️ Named `tk` not `ticks`: the same-named helper above (reads `x_ticks`) would be **shadowed**,
-- and the symptom is "from this line on, all `ticks(...)` calls become indexing the module table" (silent failure,
-- with errors pointing elsewhere). Renamed on 2026-10-04.
local tk = require("ticks")
eq(tk.day_number(2026, 9, 27), 20723, "day_number agrees with Python's calendar")
eq(tk.day_number(2000, 2, 29), 11016, "leap day")
eq(tk.day_number(1970, 1, 1), 0, "the epoch itself")
eq(tk.day_number(2026, 13, 1), nil, "month 13 is not a date")
eq(tk.day_number(2026, 0, 1), nil, "month 0 is not a date")
eq(tk.ymd_number("2026-09-27"), 20723, "ymd_number reads the ledger's format")
eq(tk.ymd_number("2026-9-27"), nil, "but the ledger's format is fixed-width")
eq(tk.ymd_number(20723), nil, "and it only takes strings")
eq(tk.monday_of(20723), 20717, "2026-09-27 is a Sunday — its Monday is 09-21")
eq(tk.monday_of(20719), 20717, "Wednesday 09-23 is in the same week")
eq(tk.monday_of(20717), 20717, "a Monday is its own Monday")
eq(civil_text(tk.day_number(2026, 9, 27)), "2026-09-27", "…and the round trip closes")
eq(tk.group_text(128400), "128,400", "thousands separators")
eq(tk.group_text(999), "999", "no leading comma when the digits divide by three")
eq(tk.group_text(1000), "1,000", "four digits")
eq(tk.group_text(0), "0", "zero")

-- A **realistic** ledger: from 2026-05-11 (Monday) to 09-26, writing on 4 of every 5 days, more on weekdays,
-- less on weekends. 4 of 5 days → 105 of 139 days have text.
--
-- ⚠️ Also insert an **old entry** (2026-01-01, 9999 chars): this tests two things at once—
--
-- 1. The window starts from "**the earliest record with text**", so it hits the 26-week **ceiling**
-- (user wants "long-term", but the half-year chart fills a screen and stops);
-- 2. After hitting the ceiling, this old entry **falls outside the window itself**: none of its numbers may enter
-- (ledger keeps 400 days, far more than 26 weeks). "How many cells on the chart" and "which days count toward total"
-- must be the same window, or numbers won't match the chart.
local rows21, lines21 = {}, { "v1" }
local FIRST_N, TODAY_N = 20584, 20723 -- 2026-05-11 … 2026-09-27（硬写死的两个端点）
local WINDOW_N = 20542 -- 2026-03-30：26 周那个上限下窗口的第一天
for k = 0, 138 do
  local n = FIRST_N + k
  local words
  if k % 4 == 3 then
    words = 0
  elseif k % 7 >= 5 then
    words = 200 + (k * 7) % 300
  else
    words = 1200 + (k * 37) % 1800
  end
  table.insert(rows21, { n = n, words = words })
  table.insert(lines21, string.format("d %s %d 600000 60 1", civil_text(n), words))
end
table.insert(lines21, "d 2026-01-01 9999 600000 60 1")
local _, box6 = load({
  time = true,
  data = true,
  store = { ["days.txt"] = table.concat(lines21, "\n") .. "\n" },
})
local s6 = box6.panel.render()

local want_total, want_held, want_max = 0, 0, 0
for _, row in ipairs(rows21) do
  want_total = want_total + row.words
  if row.words > 0 then want_held = want_held + 1 end
  if row.words > want_max then want_max = row.words end
end

local view = blk(s6, "heatmap")
eq(view ~= nil, true, "the panel shows the long-term block")
eq(view.weeks, 26, "the window tops out at 26 weeks (half a year)")
eq(view.to, "2026-09-27", "…and ends today")
eq(view.title, "长期记录", "the block's title")
eq(view.unit, "字", "the block's unit (the cell tooltips use it)")
eq(view.days:sub(1, 10), civil_text(FIRST_N), "the string starts at the first day of the window")
eq(view.days:find(civil_text(FIRST_N) .. ":" .. rows21[1].words, 1, true) ~= nil, true, "…with that day's count")
eq(view.days:find(civil_text(FIRST_N + 3) .. ":0", 1, true) ~= nil, true, "zero days are sent too")
eq(view.days:find("2026-01-01", 1, true) == nil, true, "a row outside the window is not")
eq(select(2, view.days:gsub(":%d+", "")), 140, "140 days in the window (139 + today)")
eq(view.days:sub(-12), "2026-09-27:0", "and the last one is today")
eq(WINDOW_N < FIRST_N, true, "the window starts before the first row we seeded (that is the point)")
eq(tk.ymd_number("2026-01-01") < WINDOW_N, true, "…and the stray January row falls before it")

-- That human-readable sentence (the panel line and card footer are **the same**).
eq(
  hasText(s6, string.format("最近 26 周，你在 %d 天里写下了 %s 个字", want_held, tk.group_text(want_total))),
  true,
  "the panel says the same numbers the grid draws"
)

-- Panel ④'s **long-term** record card (added 2026-10-04).
-- ⚠️ The threshold and the share-button criterion are **the same** (`st.days >= 2`): if one is loose and one strict, you get
-- "long-term on card but not in buttons" or vice versa, and that inconsistency looks like two different things in the UI.
-- ⚠️ This instance **never pressed start** (phase always idle): **the current-round entry is now drawn** (from 2026-10-07
-- idle also shows the watch face, all 0), but today's entry still shouldn't exist (no text written today).
eq(record(s6, "long"), tk.group_text(want_total) .. " 字（最近 26 周 · 105 天有字）", "the long record card")
eq(record(s6, "round"), "0 字 / 分钟（本轮 · 0 字 · 0 秒）", "the idle round card is there, at zero")
eq(card(s6, "today"), nil, "no today card (today has nothing written yet)")
eq(total(s6), "100 字", "…but the summary row is there (the whole document)")
eq(buttons(s6), "开始记录 | 制作长期分享图", "③ the toggle, ④ the long card's share button")

box6.cmds.share_long()
s6 = box6.panel.render()
local heat = blk(s6, "share")
eq(heat.shape, "heat", "the long card is the heatmap shape")
eq(heat.weeks, 26, "…with the same window")
eq(heat.days == view.days, true, "the card and the panel use one window, not two")
eq(heat.less, "少", "the low end of the legend")
eq(heat.more, "多", "the high end of the legend")
eq(heat.label, "长期总字数", "the big number's label")
eq(heat.value, tk.group_text(want_total), "the total is the window's total")
eq(heat.unit, "字", "…in 字")
eq(heat.stats[1].v, tostring(want_held), "days with writing")
eq(heat.stats[2].v, tk.group_text(math.floor(want_total / want_held + 0.5)), "daily average")
eq(heat.stats[3].v, tk.group_text(want_max), "busiest day")
eq(heat.foot, string.format("最近 26 周，你在 %d 天里写下了 %s 个字", want_held, tk.group_text(want_total)), "the footer")
eq(heat.file, "nota-stats-long-2026-09-27.png", "the file name carries today")
-- ⚠️ The extreme value was computed before the zero-text day: that day's cell is still **empty** (not the lightest level),
-- so levels are divided by the max among "days with text"—leveling is done host-side (`ui/heatmap.ts`).
eq(want_max > 0, true, "the fixture really does have writing")

print("-- (22) 账本刚开张：窗口兜底 8 周；**空格子照画**（2026-10-07 改）--")
local _, box7 = load({
  time = true,
  data = true,
  store = { ["days.txt"] = "v1\nd 2026-09-26 0 0 0 0\n" },
})
local s7 = box7.panel.render()
-- ⚠️ **Semantics changed 2026-10-07** (user: "'long-term record' should also display by default"): previously "no text written"
-- meant **that whole block** wasn't emitted, so a freshly installed machine showed no "long-term record" at all. Now an empty ledger
-- **draws a full grid of empty cells** and still shows the sentence (all zeros)—the watch-face grid should always be there.
local hv7 = blk(s7, "heatmap")
eq(hv7 ~= nil, true, "an empty ledger still draws the long-term block")
eq(hv7.title, "长期记录", "…with its title (that is the whole point of this change)")
eq(hv7.weeks, 8, "…over the 8-week fallback window")
eq(hasText(s7, "最近 8 周，你在 0 天里写下了 0 个字"), true, "…and the saying reads zero, not nothing")
eq(card(s7, "long"), nil, "the long record card still needs two days of writing (it is tied to the share button)")
eq(buttons(s7), "开始记录", "…so no long share button either")
eq(hasText(s7, "还没开始。按「开始记录」，这一轮写了多少字、用了多久、什么速度，就都算起来了。"), true, "the idle notice is still there")
eq(total(s7), "100 字", "the summary row survives on an otherwise empty screen")
-- ⚠️ Empty ledger + never pressed start: **only the current-round 0 remains** (from 2026-10-07 idle draws it too),
-- so the title is back too (a frame needs a title). Today/long-term entries still aren't drawn at all.
eq(#cards(s7).items, 1, "…with only the idle round card above the summary")
eq(cards(s7).title, "写作记录", "and the heading is back (there is a card to head)")
box7.cmds.share_long() -- needs = "long" 不成立 → 不进那一屏
s7 = box7.panel.render()
eq(blk(s7, "share") == nil, true, "and the long card does not open")

local two = {}
for k = 0, 1 do
  two[#two + 1] = string.format("d 2026-09-%02d 800 60000 60 1", 25 + k)
end
local _, box8 = load({
  time = true,
  data = true,
  store = { ["days.txt"] = "v1\n" .. table.concat(two, "\n") .. "\n" },
})
local s8 = box8.panel.render()
local v8 = blk(s8, "heatmap")
eq(v8 ~= nil, true, "two days of writing is enough for the long block")
eq(v8.weeks, 8, "a brand-new ledger still gets the 8-week floor")
eq(v8.to, "2026-09-27", "…ending today")
eq(select(2, v8.days:gsub(":%d+", "")), 3, "and only three days have rows in it")
box8.cmds.share_long()
s8 = box8.panel.render()
local small = blk(s8, "share")
eq(small.shape, "heat", "the long card opens once two days have writing")
eq(small.value, "1,600", "both days counted")
eq(small.stats[1].v, "2", "two days with writing")

print("-- (23) 刚「继续」时的大数：旧的冻结值必须作废（2026-10-04 开窗目检抓出来的） --")
-- ⚠️ This one was **found by watching the open window**, not imagined: that day on `:96`, pressed "resume", typed 13 chars on the spot,
-- but the card said **0 chars/min**. Root cause is `shown = live or frozen_rate`—right after "resume" there aren't enough samples
-- `MIN_SPAN_MS` (10 s), `average_rate` returns `nil` (in Lua `0` is **true**, `nil` is false, so
-- the fallback always gets that frozen value). The "start" branch already cleared the same value via `reset_round()`; **only
-- "resume" missed it**—both buttons lead to the same `running` screen, so the number on screen should come from the same source.
-- ⚠️ The key to setting this up is **idling over 60 seconds** (longer than `WINDOW_MS`): no samples remain in the window,
-- `average_rate` necessarily returns `nil`, so the fallback path is reachable (pausing 18 s won't do it).
local _, box9 = load({ time = true, data = true })
local cmds9 = box9.cmds
cmds9.start()
local t9, c9 = 0, 100
t9, c9 = t9 + 2000, c9 + 20
step(box9, t9, c9) -- 立基线
local s9
for _ = 1, 8 do
  t9, c9 = t9 + 2000, c9 + 20
  s9 = step(box9, t9, c9)
end
eq(bignum(s9), "600", "跑着的时候是实读数（20 字 / 2 秒）")
cmds9.pause()
s9 = step(box9, t9, c9)
eq(bignum(s9), "600", "暂停那一屏：冻住的那个数")
cmds9.resume()
t9 = t9 + 90000 -- 静置 90 秒（> 60 秒的窗口）
c9 = c9 + 30 -- ⚠️ 这一格要**跟着走**：`step` 只改桩里的字数，不改上面这个变量
s9 = step(box9, t9, c9) -- 这一枪只立基线（「继续」把基线清了），那 30 个字不算
eq(bignum(s9), "-", "刚「继续」：还没有结论 → 破折号（**不是**暂停前那个 600）")
for _ = 1, 6 do
  t9, c9 = t9 + 2000, c9 + 10
  s9 = step(box9, t9, c9)
end
eq(bignum(s9), "300", "样本攒够之后才是真读数（60 字 / 12 秒）")

print("-- (24) Δt 窗口：拖一下滑杆，下一枪就换算法（2026-10-04 加） --")
-- User 2026-10-04: "count typing speed, not global, but within a certain delta t.
-- This delta t can be changed on the extension settings page, default 5 seconds. Should be a slider,
-- selectable from 1 second to 1 minute."
-- The slider lives on "Settings → Extensions" (`plugin.toml`'s `[[settings]]`, shape in `docs/11`),
-- value written by the **host** into `plugin-settings/nota.stats.toml`; the plugin side **reads it live** from
-- `nota.settings.get("window_seconds")` (that reading is what's stubbed here).
--
-- ⚠️ The `knobs` table is **held by the test**; modifying it means "user dragged the slider on settings page".
-- This is also the only observation point for "read live each shot, no caching": if cached, the second pair of assertions
-- would get the first shot's numbers unchanged—which is exactly "no response after dragging".

print("-- (24a) 窗口就按设置走，停了手它就是 0 --")
local knobs = {}
local _, box10 = load({ time = true, data = true, settings = knobs })
local cmds10 = box10.cmds
cmds10.start()
local t10, c10 = 2000, 120
s = step(box10, t10, c10) -- 立基线
for _ = 1, 4 do -- 每 2 秒 20 个字，跑 8 秒
  t10, c10 = t10 + 2000, c10 + 20
  s = step(box10, t10, c10)
end
eq(fields(s)["速度窗口"], "最近 5 秒", "没设过就是默认 5 秒（桩里那张表还是空的）")
eq(bignum(s), "600", "窗口里那 6 秒的平均速度（60 字 / 6 秒 → 600 字/分钟）")
-- Stop typing for 20 seconds: word count unchanged, panel stays open (sampling continues, each shot +0).
-- ⚠️ This section is **the reason this cell exists**: the user wants "current typing speed", not "average over a whole minute".
for _ = 1, 10 do
  t10 = t10 + 2000
  s = step(box10, t10, c10)
end
eq(bignum(s), "0", "停了手就是 0（有结论、就是没在打——不是破折号）")
knobs.window_seconds = 60
s = step(box10, t10 + 2000, c10) -- 拖完滑杆之后的**下一枪**
eq(fields(s)["速度窗口"], "最近 60 秒", "小字那一行当场跟着变了")
eq(bignum(s), "160", "同一支采样序列，换个窗口就是另一个数（80 字 / 30 秒）")

print("-- (24b) 外面来的怪数字一律夹回去（面板那一行是唯一观测点） --")
knobs.window_seconds = 0
eq(fields(step(box10, t10 + 4000, c10))["速度窗口"], "最近 1 秒", "0 夹到下限 1")
knobs.window_seconds = 999
eq(fields(step(box10, t10 + 6000, c10))["速度窗口"], "最近 60 秒", "999 夹到上限 60")
knobs.window_seconds = "五秒"
eq(fields(step(box10, t10 + 8000, c10))["速度窗口"], "最近 5 秒", "不是数 → 退回默认 5 秒")
knobs.window_seconds = 12.4
eq(fields(step(box10, t10 + 10000, c10))["速度窗口"], "最近 12 秒", "带小数的舍到整秒（12.4 → 12）")
knobs.window_seconds = 20.6
eq(fields(step(box10, t10 + 12000, c10))["速度窗口"], "最近 21 秒", "…而且是四舍五入（20.6 → 21）")
knobs.window_seconds = nil
eq(fields(step(box10, t10 + 14000, c10))["速度窗口"], "最近 5 秒", "键没了也是默认 5 秒")

print("-- (24c) 够不够出数是 min(Δt, 10 秒)，不是拿 10 秒卡 --")
-- ⚠️ If gated on 10 seconds: at the default 5-second setting the big number would **blank for 5 seconds** (window already full,
-- yet no number); conversely, the 60-second setting wouldn't actually wait 60 seconds to show a number.
local _, box11 = load({ time = true, data = true, settings = { window_seconds = 60 } })
box11.cmds.start()
local t11, c11 = 0, 100
s = step(box11, t11, c11) -- 立基线
t11, c11 = t11 + 2000, c11 + 20
s = step(box11, t11, c11)
eq(bignum(s), "-", "60 秒的窗口也不会等满 60 秒（够不够看的是 min(Δt, 10 秒)）")
for _ = 1, 4 do
  t11, c11 = t11 + 2000, c11 + 20
  s = step(box11, t11, c11)
end
eq(bignum(s), "600", "攒到 10 秒就出数（100 字 / 10 秒）")

-- Default 5-second setting (empty table → 5 s): once 5 seconds accumulate, a number should appear, no need to wait 10 s.
local _, box12 = load({ time = true, data = true, settings = {} })
box12.cmds.start()
local t12, c12 = 0, 100
s = step(box12, t12, c12)
t12, c12 = t12 + 2000, c12 + 20
s = step(box12, t12, c12)
eq(bignum(s), "-", "默认 5 秒档：只攒了 2 秒，还不够")
t12, c12 = t12 + 2000, c12 + 20
s = step(box12, t12, c12)
eq(bignum(s), "-", "4 秒也还不够（要回看满 Δt）")
t12, c12 = t12 + 2000, c12 + 20
s = step(box12, t12, c12)
eq(bignum(s), "600", "满 5 秒就出数了（60 字 / 6 秒的窗口 → 600 字/分钟）")

print("-- (24d) 连 nota.settings 都没有（老宿主 / 老 api）→ 默认 5 秒 --")
local _, box13 = load({ time = true, data = true })
box13.cmds.start()
s = step(box13, 2000, 100)
eq(fields(s)["速度窗口"], "最近 5 秒", "读不到那一号对象也照常按默认 5 秒算")
eq(next(fields(s)) ~= nil, true, "小字那一块照发（不是整块消失）")

print("-- (25) 自定义分享图文案与日期开关 --")
local _, box14 = load({
  time = true,
  data = true,
  settings = {
    window_seconds = 5,
    share_title = "我的周记",
    share_subtitle = "MY WRITING",
    share_metric_label = "手速",
    share_note = "今晚继续",
    share_show_date = false,
  },
})
box14.cmds.start()
s = step(box14, 2000, 100)
s = step(box14, 4000, 120)
box14.cmds.stop()
box14.cmds.share_round()
s = step(box14, 4000, 120)
sh = blk(s, "share")
eq(sh.title, "我的周记", "custom title")
eq(sh.subtitle, "MY WRITING", "custom subtitle")
eq(sh.label, "手速", "custom metric label")
eq(sh.foot, "今晚继续", "custom footer note")
eq(sh.date, "", "date toggle hides the date")

print("")
if fails == 0 then
  print("ALL PASS（" .. checks .. " 条断言）")
else
  print(fails .. " FAILED")
  os.exit(1)
end
