-- Writing stats (originally "Writing ECG", renamed at user request on 2026-09-27).
--
-- User 2026-09-26 (then called "Writing ECG"): "Writing ECG. Track typing speed, display in real time,
-- big red number/min, s-t chart below"
-- + "like a sports watch's workout record, with start, pause, stop"; 2026-09-27: "sharing should support all-day state,
-- and also support the state of a single session. Also the axis ticks must be labeled".
--
-- ⚠️ **The long per-block explanation is in `docs/13` §14.4** (every "why it's done this way", including "which branch can't be hand-placed"
-- is there). Here only the four things **you must have on hand while writing code**: the state diagram, the three timing rules, the two ledgers, the ASCII rule.
--
-- ⚠️ Before round 2 it **timed continuously and automatically** (sampled whenever the panel was open); after the user named the sports-watch model it became an **explicit session**:
--
-- ```text
-- idle ──"start recording"──▶ running ──"pause"──▶ paused
--                            ▲                    │
-- └─────"resume"────────┘
--                            │                    │
-- └────"stop"─────────┴──▶ done ──"another round"──▶ running
-- ```
--
-- ⚠️ `done` **keeps the result for display**, it does not reset (the reset happens on "another round").
--
-- **Timing rules**: ① **Switching documents = auto-pause** (not stop), because the raw material counted is the **current document's**
-- "char/word" count; once you switch away it's unrelated to this session's start — ⚠️ two new documents that were never saved both have `path` as an empty string and can't be told apart, so in that case
-- don't pause (a known rough edge); ② **no sampling while the panel is closed** (the frontend only pulls the active page): that time still counts toward the **total
-- and duration**, but no points are drawn and no peak is computed — there's no sampling in between, so drawing it would be a fake spike; ③ time only has `stats().clock_ms`
-- (a **monotonic** millisecond count since Nota started; the sandbox has no `os`), so "session duration" is accumulated.
--
-- **What is counted**: how much `stats().words` (the current document's **"char/word" count**) grew since last time — **no keyboard reading**.
-- Typing in other windows doesn't count; deleting doesn't count (negative deltas are treated as 0); **pasting a big block does count**.
--
-- ⚠️ **Before 2026-09-27 this read `stats().chars` (code points)**; the user called out the change that day
-- ("Note, **if it's English you must count words**… if the tokenizer code is too much, don't use it"):
-- the code-point rule is right for Chinese but wrong for English (`hello` counts as 5 chars, so writing one English sentence inflates the reading
-- four or five times). Now this counts the host's `nota.document.stats().words`, with the rule
-- **one Chinese character = one + a run of consecutive English letters/digits = one word** (no tokenizer, see
-- the rule table at the top of `src-tauri/src/lua/api/document.rs::词数`).
-- ⚠️ So **the historical data from those days and everything from today on use different rules** (the old numbers in `days.txt` are code points).
-- There are no real users yet and `days.txt` is also just this machine's own record, so **no conversion and no version field**;
-- but **don't compare old data with today's** — recorded in `docs/13` §14.4.
--
-- **Two ledgers** (the second was added 2026-09-27):
--
-- | Ledger | When it accumulates | Where it's stored | What it draws |
-- |---|---|---|---|
-- | **This session** | Only when `running` | Memory (`total_add` / `round_mins`) | Panel curve + this session's share image |
-- | **Today** | Same as above (**same code**) | `nota.data`'s `days.txt` | Panel's "today…" + today's share image |
--
-- ⚠️ Both ledgers count the same thing, just with **different keys** (this session by "minute N of the session", today by "minute N of the day").
-- ⚠️ **Only the today ledger is persisted** (`data.own`, plain text; deleting it just restarts today's ledger from scratch); this session is "the workout just now", so it would be odd for it to survive a restart.
--
-- ⚠️ **The share image side only provides fields** (`kind = "share"`: title, big number, three-cell numbers, points, x-axis ticks),
-- how it's drawn is the frontend's business (`src/ui/share-card.ts`) — same reason as "the host doesn't understand Markdown".
--
-- ⚠️⚠️ **Variable names are always ASCII; Chinese may only appear in comments and strings.** Lua identifiers may not contain non-
-- ASCII characters; doing so is a **syntax error** — the symptom is the whole plugin failing to load, with the panel and menu both disappearing
-- (this pitfall is recorded in `plugins/README.md`).

local M = {}

-- Panel id. ⚠️ On 2026-09-27 it was changed from `"heartbeat"` to `"stats"` along with the plugin rename — at that time
-- there were no users yet, so no one-time migration was written (the paragraph at the top of `plugin.toml` says this).
local PANEL_ID = "stats"

-- Keep history and curve this long (ms). Three minutes: at one point per second in a 260px-wide column that's 180 points.
local KEEP_MS = 180000

-- The **boundary** (seconds) of the sliding window used to compute the big number. ⚠️ The window itself is **no longer a constant**:
-- on 2026-10-04 the user asked to "not count globally, but over the last Δt seconds", and Δt is dragged by them on
-- the "Settings → Extensions" page (`plugin.toml`'s `[[settings]]`, default 5 seconds).
-- These two numbers here are the **fallback**: the plugin doesn't trust externally supplied numbers (the file may be hand-corrupted,
-- or `nota.settings` may be unreadable), which is the other half of the same thing described at `window_ms`.
local MIN_WINDOW_S = 1
local MAX_WINDOW_S = 60
local DEFAULT_WINDOW_S = 5

-- The three numbers above and the `[[settings]]` entry in the manifest (min / max / default) **must match**.
-- ⚠️ Writing them in both places is **intentional**: the manifest copy is for the host to draw the slider, this copy is for the plugin's own arithmetic.
-- `docs/11` "add a settings cell for an extension" states this "both places" rule —
-- the symptom of a mismatch is "the slider can be dragged to 60 while the plugin computes with 20", which is completely invisible in the UI.

-- If the data span is shorter than this, **don't show a number** (draw a dash).
-- ⚠️ It's not "can't be computed", it's that **the number is meaningless with too few samples**: three characters in two seconds multiplies out to 90 chars/min, and that isn't anyone's writing speed, it's a division.
-- ⚠️ `done` (whole session) and today's average speed use it; the `running` branch uses
-- **"the smaller of Δt and it"** (see `average_rate`): when the window is dragged to 5 seconds, once 5 seconds of samples have accumulated
-- a number should appear — gating on 10 seconds would leave the big number blank for 5 wasted seconds at the default setting.
local MIN_SPAN_MS = 10000

-- Two samples further apart than this = a gap in between (the panel wasn't open).
-- ⚠️ From round 2 on it **no longer resets the session** (a session is delimited by "start/stop"); it only decides "whether this sample gets drawn on the curve" — see the file header and `tick`.
local GAP_MS = 15000

-- Max number of points on the chart. The frontend has the same cap (`ui/panel-nodes.ts::每块上限`).
local MAX_POINTS = 200

-- This session's state (state diagram in the file header). ⚠️ Use strings, not numbers: "what is 3" is not memorable in logs.
-- ⚠️ It is **module-level**: it lives as long as the whole plugin, and **is gone on app restart** (this session is not persisted).
local phase = "idle"

-- Sample sequence, one item = `{ t = 时刻, dt = 这一段有多久, add = 这一段长了几个字 }`.
-- ⚠️ Store `dt` / `add` and **not** the computed speed (reason in `docs/13` §14.4 "how weighting is computed").
local samples = {}

-- **This session's** chars/words per minute (key = minute N of the session, from 0; value = how many "chars/words" were written that minute).
-- ⚠️ The panel curve uses `samples` (last three minutes, per second); **the share image uses this one** (whole session). The two are just
-- different granularities, not two sources of truth — both accumulate at `take_sample`.
local round_mins = {}

-- Last sample. `nil` = no baseline yet (just started, or just resumed).
local last_t = nil
local last_words = nil

-- Last seen document path. Used to detect "the user switched documents" (→ auto-pause).
local last_path = nil

-- This session's totals: how many chars written, how long it ran, peak.
-- ⚠️ These are **accumulated**, not `words - 起点词数`: the latter would also count chars typed **during pauses**.
local total_add = 0
local elapsed_ms = 0
local peak_rate = 0

-- The reading frozen at `paused` (**why it must be frozen** see `docs/13` §14.4, the "freeze" row).
-- ⚠️ It is updated by `panel_content` on every sample, not written again in `take_sample` (two sources of truth).
local frozen_rate = nil

-- ── The today ledger (cross-session, persisted) ────────────────────────────────────────────────
--
-- ⚠️ **The file-format half moved to `ledger.lua` on 2026-09-27** (`require`, the plugin's multi-file
-- third user): after the long-term block was merged in, this file hit 1033 lines, while this repo's `.lua` hard limit is
-- 1000 (`docs/09` §4). The filename, the two retention limits, `M.new_day` / `M.prune` /
-- `M.load` / `M.save` are all over there; **this side only has the few forwarding lines below** (names and call sites unchanged).
--
-- The split is by "does it know about state": that side only knows "what these lines look like", state stays on this side.

-- `[ymd] = 记录`, one record = one day. Fields correspond one-to-one with `days.txt`:
--
-- ```text
-- v1
-- d 2026-09-27 1284 754000 210 3    -- date chars/words ms peak rounds
-- m 2026-09-27 1334 42              -- date minute-of-day how much written that minute
-- ⚠️ The second cell is `words` (Chinese char count + English word count, see file header), **not code points**.
-- ```
--
-- ⚠️ The minute ledger **only records minutes with text** (sparse): a full day would be 1440 lines, and the vast majority are 0.
-- Gaps on the curve are filled back in by `spread` (fill with 0, not skip).
local days = {}

-- The record currently being written (the **same table** in `days[ymd]`, not a copy).
-- ⚠️ `nil` = no time source yet (`nota.time` unavailable); then the whole "today" section doesn't appear.
local today = nil

-- The in-memory ledger differs from the on-disk one (something wasn't written back).
local dirty = false

-- `on_unload` can't get `nota` (the host just doesn't pass it, as noted at `lua/mod.rs`), so keep a copy in `on_load` — the final persist relies on it.
local saved_nota = nil

-- Sample counter: persist every 30 samples (≈30 seconds). ⚠️ A crash/force-kill loses at most half a minute, and one write is "overwrite a few KB of text", far cheaper than writing every second.
local ticks_since_save = 0
local SAVE_EVERY = 30

-- Which ledger the share screen is currently showing: `nil` = not open, `round` / `day`. ⚠️ It is **not a fifth
-- phase**, it's a display state layered on top of `phase`: close it and the original screen comes back as-is.
local share_scope = nil

-- The **wall-clock time** obtained this tick (the `nota.time.now()` one; `nil` = unavailable).
-- ⚠️ Re-query it every tick, and **store it for reuse by later spots in the same tick** (today ledger, card date, filename): querying twice in one sample would yield two inconsistent times at the instant of crossing midnight.
local nowinfo = nil
-- Text getter. Rebind once in `on_load` — `nota` only becomes available then.
-- ⚠️ Calling it before that only returns the raw text, which is correct (module-level strings shouldn't wait for `nota` anyway).
local T = function(s) return s end

--- Clear this whole session (both `idle` and "another round" go through it).
local function reset_round()
  samples = {}
  round_mins = {}
  last_t = nil
  last_words = nil
  last_path = nil
  total_add = 0
  elapsed_ms = 0
  peak_rate = 0
  frozen_rate = nil
end

-- ── The today ledger: read, write, page-turn ─────────────────────────────────────────────
--
-- The four functions that do the real work are in `ledger.lua` (reason in the paragraph above); here it's **forwarding**, so that
-- the rest of the code on this side doesn't change a single character. ⚠️ The forwarding **carries `days`**: the ledger is this side's state.

local ledger = require("ledger")

local function new_day(ymd)
  return ledger.new_day(ymd)
end

local function prune_days()
  ledger.prune(days)
end

local function load_ledger(nota)
  ledger.load(days, nota)
end



--- Switch to the "today" record (create one if absent). Auto page-turn on day change.
---
--- ⚠️ A page-turn **is not a reset**: yesterday's record stays in `days` and is still written back to disk (the panel doesn't show it, but the ledger is still there). So today's share-image numbers always come only from the current record.
local function roll_day(tinfo)
  if not tinfo or tinfo.ymd == "" then
    return nil
  end
  if today and today.ymd == tinfo.ymd then
    return today
  end
  local r = days[tinfo.ymd]
  if not r then
    r = new_day(tinfo.ymd)
    days[tinfo.ymd] = r
    prune_days()
  end
  today = r
  return today
end

--- Write the in-memory ledger back to disk. **Don't write if not dirty** (writing every tick means overwriting the file every second).
--
-- ⚠️ This side only handles **whether to write** (dirty flag, `today`) and "clear the dirty flag once written"; line assembly, persisting,
-- and error logging are all in `ledger.lua`'s `M.save`.
local function save_ledger(nota)
  if not dirty or not today then
    return
  end
  if ledger.save(days, nota) then
    dirty = false
  end
end

--- Record one minute into today's record.
local function add_minute(r, mn, n)
  if not r or n <= 0 then
    return
  end
  r.mins[mn] = (r.mins[mn] or 0) + n
  if not r.first or mn < r.first then
    r.first = mn
  end
  if not r.last or mn > r.last then
    r.last = mn
  end
end

--- Count ticks; once `SAVE_EVERY` ticks are reached, write the ledger back once.
-- ⚠️ Ticks are counted by **sampling**, not by time: this plugin has no timer, the only reliable heartbeat is "the host pulled the
-- panel again". The cost is no persist while the panel is closed — and there's no new ledger data during that time anyway.
local function tick_save()
  ticks_since_save = ticks_since_save + 1
  if ticks_since_save >= SAVE_EVERY then
    ticks_since_save = 0
    save_ledger(saved_nota)
  end
end


--- Receive one sample point. **Called on every `render`**; what it does is decided by `phase`.
-- ⚠️ Only `running` accumulates; the other three states do the same thing: **just move the baseline to now**.
-- `minute_of_day` / `day_row` may be `nil` (no time source), in which case **the whole today ledger is not recorded**
-- — this session is still recorded as usual, the UI is unchanged, only the "today" block doesn't appear.
local function take_sample(now, words, path, minute_of_day, day_row)
  if phase ~= "running" then
    last_t, last_words, last_path = now, words, path
    return
  end

  -- Baseline not set yet (just started or just resumed): this sample is only the starting point.
  if last_t == nil then
    last_t, last_words, last_path = now, words, path
    return
  end

  -- ⚠️ Switching documents → **auto-pause** (not stop). Reason in the file header "when the stopwatch stops itself".
  -- ⚠️ Here we **don't freeze `frozen_rate`**: it's updated by `panel_content` on every sample, and the reading "at the moment before switching away" was already stored by the previous sample (see
  -- the `frozen_rate` paragraph).
  if last_path ~= path then
    phase = "paused"
    last_t, last_words, last_path = now, words, path
    return
  end

  local dt = now - last_t
  local add = words - last_words
  -- ⚠️ This minute is computed **before adding `dt`**: when one sample crosses a minute boundary, which minute those chars belong to can only be rounded anyway.
  -- "Which minute this sample falls in" is more accurate than "which minute after this sample", and at a 1-second sampling interval the two differ by at most one minute, only at boundaries.
  local rel_min = math.floor(elapsed_ms / 60000)
  last_t = now
  last_words = words

  -- ⚠️ `dt <= 0` is possible (pulled twice in the same millisecond); the division would blow up to inf.
  if dt <= 0 then
    return
  end
  -- Deleting doesn't count as typing volume: can't go negative, and a big deletion mustn't drag the average speed down.
  if add < 0 then
    add = 0
  end

  -- ⚠️ These two lines are **above** the gap branch: the panel was closed just now, but the user really was writing, so that time should count toward the total and duration. The gap only affects "whether this sample is drawn on the curve".
  total_add = total_add + add
  elapsed_ms = elapsed_ms + dt

  -- The today ledger's char count and duration are also here (same code, same condition).
  -- ⚠️ The rule must be **exactly the same** as this session's: otherwise "this session 100 chars" and "today went up 300 chars" would make the user think one of them is wrong (it's really just a disagreement over whether chars typed during pauses count).
  if day_row then
    day_row.words = day_row.words + add
    day_row.ms = day_row.ms + dt
    dirty = true
  end

  -- Gap: there are no sample points in between, so drawing it would be a fake spike (five minutes' worth computed as "300 chars in this second"), same for the peak. So only accumulate, don't plot, don't compute peak.
  if dt > GAP_MS then
    tick_save()
    return
  end

  table.insert(samples, { t = now, dt = dt, add = add })

  local rate = add * 60000 / dt
  if rate > peak_rate then
    peak_rate = rate
  end

  -- This session's ledger: drop one cell by "minute N of the session" (the share image can't draw the whole session with `samples`, see `round_mins`).
  round_mins[rel_min] = (round_mins[rel_min] or 0) + add

  -- Today's ledger: peak and minute cells. ⚠️ Both the peak and the plotting are **after the gap gate** — the "speed" during a gap is a fake number (five minutes' worth divided by one second), counting it toward the peak would be lying.
  if day_row then
    if rate > day_row.peak then
      day_row.peak = rate
    end
    if minute_of_day then
      add_minute(day_row, minute_of_day, add)
    end
  end

  tick_save()

  -- Trim old points outside the window. ⚠️ Delete from the **front** (oldest), so that `while` runs at most one or two iterations at a time.
  local from = now - KEEP_MS
  while #samples > 0 and samples[1].t < from do
    table.remove(samples, 1)
  end
end

--- How long the current window is (ms).
--
-- This is exactly what the user asked for on 2026-10-04: **"count the typing volume within some Δt"**,
-- Δt is dragged on the "Settings → Extensions" page (a host-drawn slider), default 5 seconds, 1–60 seconds.
--
-- ⚠️ **Read fresh every sample** (no caching): after the host writes settings it sends a "the panel should re-pull"
-- (`commands/plugin.rs::nota_plugin_setting_set`), and the next sample should use the new window —
-- with caching, the user would have to restart after dragging the slider, and "dragged but nothing happened" is exactly the behavior this cell must never have.
-- One read is fetching one key from a Lua table, far cheaper than the things drawn in this sample.
--
-- ⚠️ **Never trust externally supplied numbers**: the user can edit the settings file directly with an editor
-- (that's what the `lua/api/settings.rs` file header says), writing `0` / `"五秒"` / `999`
-- Neither should this shot produce an absurd division. If unavailable, default to 5 seconds.
--
-- ⚠️ Use `saved_nota` and **not** the `panel_content` parameter: this one must also be called in `card_ctx`
-- where that table is built **without parameters** (same as the `save_ledger` spots).
-- Old plugins (before api = 2) lack the `nota.settings` object, so check for its existence first.
local function window_ms()
  local n = nil
  if saved_nota and saved_nota.settings then
    n = saved_nota.settings.get("window_seconds")
  end
  if type(n) ~= "number" then
    n = DEFAULT_WINDOW_S
  end
  n = math.floor(n + 0.5)
  if n < MIN_WINDOW_S then
    n = MIN_WINDOW_S
  end
  if n > MAX_WINDOW_S then
    n = MAX_WINDOW_S
  end
  return n * 1000
end

--- Average speed over the last Δt seconds (chars/min). Return `nil` if samples are insufficient.
--
-- Definition: **sum the chars of the sample points in the window, sum the durations, then convert to "chars per minute"**.
-- With a 5-second window that is "chars typed in the last 5 seconds ×12" — still a per-minute number,
-- just over a much shorter, jumpier lookback (which is what the user wants: **current** typing speed,
-- not a full-minute average).
--
-- ⚠️ The window is **sliding**, not "the last N points": `from = now - 窗`. When a sample straddles
-- the window boundary, it is either fully counted or fully excluded; the error is bounded by one sample interval (≈1 s),
-- and the minimum window is 1 s — so at the shortest setting the two approaches differ (0 chars vs 1 point).
-- No interpolation for this: **a per-second reading is not worth inventing a half-sample algorithm for**.
--
-- ⚠️ `nil` and 0 are **two different things**: `nil` = "no conclusion yet" (draw a dash), 0 = "concluded, just not typing".
local function average_rate(now, win)
  local total, span = 0, 0
  local from = now - win
  for _, s in ipairs(samples) do
    if s.t >= from then
      total = total + s.add
      span = span + s.dt
    end
  end
  -- ⚠️ Sufficiency uses **min(Δt, MIN_SPAN_MS)**: when the window is shorter than 10 s, "a full window accumulated"
  -- means **Δt seconds of lookback are already covered** (the converted number is exactly what the user wants);
  -- gating on 10 s would make the big number stay blank for 10 s at the default 5 s setting.
  local need = win
  if need > MIN_SPAN_MS then
    need = MIN_SPAN_MS
  end
  if span < need then
    return nil
  end
  return math.floor(total / span * 60000 + 0.5)
end

--- Average speed for the **whole round** (chars/min). Return `nil` if too short (same reason as `MIN_SPAN_MS`).
-- ⚠️ It does **not** read `samples`; it reads `total_add` / `elapsed_ms`: `samples` keeps only three minutes, so using it
-- for the whole round is wrong.
local function round_rate()
  if elapsed_ms < MIN_SPAN_MS then
    return nil
  end
  return math.floor(total_add / elapsed_ms * 60000 + 0.5)
end

--- The point series for the frontend: one per sample, value = instantaneous speed at that sample (chars/min).
local function plot_points()
  local out = {}
  local start = #samples - MAX_POINTS + 1
  if start < 1 then
    start = 1
  end
  for i = start, #samples do
    local s = samples[i]
    table.insert(out, s.add * 60000 / s.dt)
  end
  return out
end

--- Render a duration in plain language.
local function human_span(ms)
  if ms < 60000 then
    return string.format(T("%d s"), math.floor(ms / 1000))
  end
  return string.format(
    T("%d m %d s"),
    math.floor(ms / 60000),
    math.floor(ms % 60000 / 1000)
  )
end


-- ── Share images and ticks ─────────────────────────────────────────────────────────
--
-- ⚠️ **The "how to write numbers, where to place ticks" half moved to `ticks.lua` on 2026-09-27** (`require`, plugin
-- multi-file): those are the only part of the whole plugin that **touches no state**; moved only to bring this file back under 1000 lines
-- . The lines below are **forwarders** — names and dozens of call sites unchanged, just passing in the
-- two conventions only the caller knows (`MAX_POINTS`, `samples`) as parameters.
--
-- ⚠️ **Moved again on 2026-10-04**: the button section (the toggle's phase table, the three share-image buttons),
-- the three share-card fields, and the long-term panel all went to **`share.lua`** — same reason as `ticks.lua` /
-- `cards.lua`: the Δt window batch pushed this file to 1065 lines (hard limit 1000, `docs/09` §4).
-- Like `cards.lua`, it goes through **an explicitly passed read-only `ctx` table** (`share_ctx` below),
-- not upvalues: `require` is one-way; referencing back would create a cycle.

local ticks = require("ticks")

-- ⚠️ **Every "char count" on cards and panels goes through `group_text`** (with thousands separators): the largest
-- number on this image and the three small cells beside it must not differ in commas (`209,758` vs `34225`), or they read like
-- numbers printed in two different places. The comment at `ticks.lua` explains why commas are inserted backwards.
local num_text, group_text = ticks.num_text, ticks.group_text

--- When laying out points/drawing ticks, include "max points per image" (that convention lives in the caller).
local function spread(mins, from_i, to_i)
  return ticks.spread(mins, from_i, to_i, MAX_POINTS)
end

-- ⚠️ There used to be a `window_ticks` here (passing the sample series into `ticks.window_ticks` to
-- compute x-axis ticks), **deleted 2026-10-04**: its only user was the standalone curve on the panel
-- (`kind = "chart"`), which was folded into the record card the same day — the narrow curve there has no ticks
-- ("which minute" won't fit on an 18px image). `ticks.window_ticks` was deleted along with it.


-- ── The long-term ledger (heatmap, 2026-09-27) ──────────────────────────────────────
--
-- User: "Add a feature, a heatmap like Contribution Graph, recording long-term data.
-- Record only char counts. Belongs to the ECG plugin."
--
-- ⚠️ **The computation half is in `long.lua`** (`require`, second user of plugin multi-file): how the window is defined,
-- which days count, how the string is assembled — pure arithmetic, just needs the ledger passed in.
-- This line is a **forwarder**: passes the two things only the caller knows (the `days` ledger, this tick's `nowinfo`)
-- as parameters; names and call sites unchanged.

local long = require("long")

--- The numbers computed from the long-term ledger this tick (window, days with chars, total chars…). Entry point for half of `long.lua`.
local function long_stats()
  return long.stats(days, nowinfo)
end

local share = require("share")

--- Read one text setting without trusting its file representation.
local function setting_text(key)
  if not saved_nota or not saved_nota.settings then
    return ""
  end
  local value = saved_nota.settings.get(key)
  if type(value) ~= "string" then
    return ""
  end
  return value:gsub("[\0-\31\127]", ""):match("^%s*(.-)%s*$")
end

--- Read one boolean setting, with a caller-provided fallback.
local function setting_on(key, fallback)
  if not saved_nota or not saved_nota.settings then
    return fallback
  end
  local value = saved_nota.settings.get(key)
  if type(value) == "boolean" then
    return value
  end
  return fallback
end

--- A table of "what to show on this screen", read by the `share.lua` functions.
-- ⚠️ Same as `card_ctx`: it holds **only values** (plus a few pure functions); nothing is written back.
-- ⚠️ Build a fresh one each time (one per panel tick): the cost is negligible vs. a Lua table construction, and in exchange
-- "exactly what those functions know about" is written in the ~20 lines below.
local function share_ctx()
  return {
    phase = phase,
    total_add = total_add,
    elapsed_ms = elapsed_ms,
    peak_rate = peak_rate,
    round_mins = round_mins,
    today = today,
    days = days,
    nowinfo = nowinfo,
    long = long,
    long_stats = long_stats,
    round_rate = round_rate,
    spread = spread,
    min_span_ms = MIN_SPAN_MS,
    num_text = num_text,
    group_text = group_text,
    -- The tick batch: only the share-image functions use it; the main file uses none, so **no longer**
    -- aliased above — taken directly from `ticks` (fewer names passed between just two places).
    clock_span = ticks.clock_span,
    date_text = ticks.date_text,
    stamp_text = ticks.stamp_text,
    three_ticks = ticks.three_ticks,
    round_tick = ticks.round_tick,
    clock_tick = ticks.clock_tick,
    day_ticks = ticks.day_ticks,
    minor_per_gap = ticks.minor_per_gap,
    share_options = {
      title = setting_text("share_title"),
      subtitle = setting_text("share_subtitle"),
      metric_label = setting_text("share_metric_label"),
      note = setting_text("share_note"),
      show_date = setting_on("share_show_date", true),
    },
  }
end


--- Current **wall-clock time** (local timezone). Return `nil` if unavailable.
-- ⚠️ When `nil`, **the whole "today" section is omitted** rather than showing a fake date: a ledger that writes wrong dates is far worse
-- than none. ⚠️ By capability this cannot happen (`nota.time` is always available), but "if you can't get it, don't say it" follows the same rule as
-- `document.stats()` — both are `pcall`.
local function wall_clock(nota)
  local ok, t = pcall(function()
    return nota.time.now()
  end)
  if not ok or type(t) ~= "table" then
    return nil
  end
  local ymd = tostring(t.ymd or "")
  if ymd == "" then
    return nil
  end
  local hh = tonumber(t.hh) or 0
  local mi = tonumber(t.mi) or 0
  return {
    ymd = ymd,
    y = tonumber(t.y) or 0,
    mo = tonumber(t.mo) or 0,
    d = tonumber(t.d) or 0,
    hh = hh,
    mi = mi,
    minute_of_day = hh * 60 + mi,
  }
end

-- ── ② Small-text data overview and ④ Record card (added/revised 2026-10-04) ──────────────────────
--
-- That day the user gave two sports-watch screenshots as reference ("Workout Record" screens) and fixed the layout:
-- **one record per box** — a round icon on the left, a big number + one line of small text on the right; the line under the box is
-- the summary. Since then the panel's four sections are:
--
-- ```text
-- ① Heatmap (long-term ledger)        ← share.long_blocks()
-- ② Small-text data overview (this round's details)   ← cards.overview()
-- ③ Buttons (one toggle + "Terminate")   ← BUTTONS
-- ④ Record cards (this round / today / long-term)  ← cards.record_cards() + the three share buttons below
-- ```
--
-- ⚠️ **How it's drawn is not here**: this only supplies fields; box corners, icons, narrow curves are all in
-- `src/ui/PanelBody.tsx` (`kind = "cards"`) — same rule as share images: "the plugin says **what**,
-- the host says **how to display it**".
--
-- ⚠️ **The big numbers of the three records are each a different thing**, intentionally: this round is **speed**
-- (the user's first words were "big red number /minute"), today and long-term are **char counts** — they are
-- "ledgers", not "how fast right now". Changing this round to a char count too would leave no "how fast now" on this panel.
-- ⚠️ **This section's content moved to `cards.lua` on 2026-10-04** (`require`, same as `ticks.lua` /
-- `long.lua`): after this batch the file hit 1055 lines (hard limit 1000, `docs/09` §4), and
-- "② the three small lines / ④ the record-card series" is the only part of the whole plugin that **touches no state** — moving it affects no
-- timeline. The lines below are **forwarders**: names and call sites remain; only "what these functions know about"
-- became an explicitly passed table (field list at the head of each function in `cards.lua`).

local cards = require("cards")

--- A table of "how this tick is going", read by the `cards.lua` functions.
-- ⚠️ It holds **only values** (plus a few pure functions). If `cards.lua` wrote back, it would become state hidden in parameters,
-- exactly what this split must not introduce — so every function there is read-only and only emits fields.
local function card_ctx()
  return {
    phase = phase,
    round_words = total_add,
    elapsed_ms = elapsed_ms,
    peak_rate = peak_rate,
    round_mins = round_mins,
    spread = spread,
    plot = plot_points,
    -- ⚠️ That function (which minute we're on) now lives in `share.lua`: both sides use the **same**
    -- implementation; computing it twice would yield two disagreeing "where this round is".
    last_minute = function() return share.round_last_minute(round_mins) end,
    span_text = human_span,
    num_text = num_text,
    group_text = group_text,
    long_stats = long_stats,
    -- ⚠️ The window (added 2026-10-04) is a **setting**, not this round's ledger, but it must appear on the panel:
    -- after dragging that slider in "Settings → Extensions", the user must **see immediately** whether it took effect —
    -- otherwise they return to the panel and the big number looks unchanged (the window only affects how it's computed),
    -- and everyone assumes the slider is broken. Shown in the small-text overview as a note beside the big number.
    window_s = window_ms() / 1000,
  }
end

--- What this panel page looks like right now. **Recomputed on every pull**, so everything is "how it is now".
local function panel_content(nota)
  local ok, st = pcall(nota.document.stats)
  if not ok or type(st) ~= "table" then
    return {
      { kind = "empty", text = T("Can't read this document's length.") },
    }
  end

  local now = tonumber(st.clock_ms) or 0
  local words = tonumber(st.words) or 0
  local path = st.path or ""

  -- This tick's wall-clock time (once is enough; reused later in the same tick, see the `nowinfo` section).
  nowinfo = wall_clock(nota)
  local day_row = roll_day(nowinfo)

  -- ⚠️ Sample this shot before drawing the panel: the number on screen must **include this moment**.
  take_sample(now, words, path, nowinfo and nowinfo.minute_of_day or nil, day_row)

  -- What the `share.lua` functions read; build one per tick (field list in `share_ctx`).
  -- ⚠️ Placed **before the share screen**: that screen uses it too (the three cards and buttons are in `share.lua`).
  local sx = share_ctx()

  -- The share screen: **overlaid on `phase`**, `phase` untouched (the `share_scope` section).
  if share_scope then
    -- ⚠️ Persist once before drawing: the card numbers come from memory (already latest), but "the last image seen before closing Nota" and "the numbers on the ledger after restart" should be the same.
    save_ledger(nota)
    local card
    if share_scope == "round" then
      card = share.round_card(sx)
    elseif share_scope == "day" then
      card = share.day_card(sx)
    else
      local st = long_stats()
      card = st and share.long_card(sx, st) or nil
    end
    -- ⚠️ When the date is unavailable (the `nota.time` step failed), **don't leave a blank block**: say why.
    if not card then
      return {
        { kind = "text", text = T("Can't read today's date, so the long-term ledger can't be drawn.") },
        { kind = "buttons", items = share.buttons_for(sx, "share") },
      }
    end
    return {
      card,
      { kind = "buttons", items = share.buttons_for(sx, "share") },
      {
        kind = "text",
        tone = "muted",
        text = T("The two buttons under the card: save it as a PNG, or copy it to the clipboard."),
      },
    }
  end

  -- The panel's four sections (order and sources in the long comment above). ⚠️ Each is **on demand**:
  -- an empty section emits no block at all, rather than an empty block.
  local out = {}

  -- What the `cards.lua` functions read; build one per tick (field list in `card_ctx`).
  local cx = card_ctx()

  -- ① The long-term ledger (heatmap + one plain sentence). **No ledger, no block**.
  for _, b in ipairs(share.long_blocks(sx)) do
    table.insert(out, b)
  end

  -- This tick's speed reading (used by `record_cards`, and the only place the "frozen" convention is computed).
  -- Big number: running/paused shows "last Δt seconds"; after termination shows "whole round" (table at file head).
  -- ⚠️⚠️ **The paused branch must use `frozen_rate` directly, not recompute** — reason and measurements in
  -- `docs/13` §14.4 "Freeze": writing "use the computed value if not nil" means no freeze.
  local shown = nil
  if phase == "done" then
    shown = round_rate()
  elseif phase == "paused" then
    shown = frozen_rate
  elseif phase == "running" then
    -- ⚠️ The window is **read fresh every shot** (user drags it in settings; this shot should use the new window).
    local live = average_rate(now, window_ms())
    if live then
      frozen_rate = live
    end
    shown = live or frozen_rate
  end

  -- ② Small-text data overview (this round's details).
  -- ⚠️⚠️ **Show all four phases** (changed 2026-10-07): user's words "default watch face" — opening the panel
  -- should look like the sports-watch face, just with all zeros when "not started". Before the change, a
  -- `if phase == "idle"` skipped this whole block (that screen had only one line of text + one button),
  -- and the screen gave no hint what this panel was for.
  out[#out + 1] = { kind = "fields", items = cards.overview(cx) }

  -- ⚠️ The idle line **stays**: the one thing this screen should convey is still "press that button", and the button is on
  -- the next line. What's removed is "can't tell what this panel is for", not "don't tell the user how to start".
  if phase == "idle" then
    out[#out + 1] = {
      kind = "text",
      text = T("Not started yet. Press “Start” and this round will count how much you write, how long it takes, and how fast you go."),
    }
  elseif phase == "paused" then
    -- ⚠️ The paused line is **only shown for a real pause**. Auto-pause (document switch) also comes here, so the line must explain both
    -- paths, or the user wonders why it stopped when they pressed nothing.
    -- ⚠️ The settlement line (the old "you wrote N chars this round") was **deleted 2026-10-04**: the record card's
    -- this-round small text already says "this round · N chars · duration" — same thing twice.
    out[#out + 1] = {
      kind = "text",
      text = T("Paused. Anything you type now doesn't count toward this round — press “Resume” to continue."),
    }
  end

  -- ③ Buttons: one toggle (start/pause/resume/another round) + the irreversible "Terminate".
  out[#out + 1] = { kind = "buttons", items = share.buttons_for(sx, phase) }

  -- ④ Record cards (this round / today / long-term). ⚠️ **Always emitted** (guaranteed by `cards.record_cards`),
  -- because the summary line "whole document" must be on every screen; **the this-round entry is always there too**
  -- (drawn even when idle since 2026-10-07, see the section in `cards.lua`).
  local record = cards.record_cards(cx, shown, words, day_row)
  out[#out + 1] = record

  -- The three "make share image" buttons under the record cards. ⚠️ If none can be emitted (nothing to share), emit no block.
  local shares = share.share_buttons(sx)
  if #shares > 0 then
    out[#out + 1] = { kind = "buttons", items = shares }
  end

  -- ⚠️ This line is **necessary honesty**: without it, a user who switches away for half an hour and returns sees an empty curve, with nothing on the panel
  -- explaining why that stretch is empty.
  out[#out + 1] = { kind = "text", tone = "muted", text = T("Only recorded while this panel is open.") }

  return out
end

--- Plugin load.
function M.on_load(nota)
  -- ⚠️ **First**: wire the text getter to the table the host provides (the `local T` section above).
  T = function(fmt, ...)
    local s = nota.i18n and nota.i18n.text(fmt) or nil
    s = s or fmt
    if select("#", ...) > 0 then
      return string.format(s, ...)
    end
    return s
  end
  -- ⚠️ **Second**: hand the same getter to `ticks.lua` / `long.lua` / `cards.lua` /
  -- `share.lua` (their own `T` is still a pass-through stub).
  ticks.bind_text(T)
  long.bind_text(T)
  cards.bind_text(T)
  share.bind_text(T)

-- Keep a `nota` for `on_unload` (the host calls it **without arguments**), then read back today's ledger.
-- ⚠️ **Today's record is not created here**: that requires asking `nota.time`, and "what time is it" is re-asked every tick
-- (the one in `panel_content`) — asking again gives two time points for one thing, which conflicts across midnight.
-- ⚠️ Ledger reads **fail silently**: a plugin must not block the panel because its own cache can't be read.
  saved_nota = nota
  load_ledger(nota)

-- ⚠️ Four states, each an **explicit** command; no "one button, three faces" toggle command: the `command` on the panel
-- are four hardcoded strings; all state logic is on the plugin side, the frontend adds no `if`.
-- ⚠️ Each returns `{ ok = … }` (consistent with `plugins/slidev`): the frontend ignores it, but errors must surface.
  nota.command.register("start", function()
    reset_round()
    phase = "running"
    -- Today's ledger: rounds +1 (**counted at start**: a round that starts counts as started today, even if it crashes midway).
    -- ⚠️ Persist once along the way, in case the app is closed in the next half minute.
    if today then
      today.rounds = today.rounds + 1
      dirty = true
      save_ledger(nota)
    end
    -- ⚠️ Leave the baseline empty; the next shot establishes it: the command side has **no** `clock_ms` (that's from `document.stats()`
    -- ), at the cost of starting up to one second late — exactly the heartbeat interval.
    nota.ui.refresh(PANEL_ID)
    return { ok = true, phase = phase }
  end)

  nota.command.register("pause", function()
    if phase == "running" then
      phase = "paused"
    end
    nota.ui.refresh(PANEL_ID)
    return { ok = true, phase = phase }
  end)

  nota.command.register("resume", function()
    if phase == "paused" then
      phase = "running"
      -- Same as "Start": leave the baseline empty; the next shot re-establishes it.
      -- ⚠️ This is where "typing during pause doesn't count" lands — the new baseline uses `words` from **that moment**,
      -- so the delta accumulated during the pause falls outside the baseline.
      last_t = nil
      -- ⚠️⚠️ **The old frozen value is invalidated in place** (caught during the 2026-10-04 window inspection, see `docs/06` §5.29b).
      -- `frozen_rate` belongs to **the paused screen**; after resuming it belongs to the previous segment.
      -- If not cleared: right after "resume" the sample hasn't accumulated enough `MIN_SPAN_MS` (10 seconds), `average_rate` returns
      -- `nil`, and `shown = live or frozen_rate` falls back to it — so **even though you're typing**, the card's
      -- big number is the reading from before the pause (`0 字/分钟` on the day of testing, the most misleading kind).
      -- ⚠️ The "start" branch already cleared the same value via `reset_round()`, **only this one was missed** —
      -- both buttons lead to the same `running` screen, so the numbers on screen should come from the same source.
      frozen_rate = nil
    end
    nota.ui.refresh(PANEL_ID)
    return { ok = true, phase = phase }
  end)

  nota.command.register("stop", function()
    -- ⚠️ Here we **only change state, no settlement**: `total_add` / `elapsed_ms` / `peak_rate` under `done` are no
    -- longer accumulated by any branch, so they **are the settlement** — storing another copy only adds another place that can mismatch.
    if phase == "running" or phase == "paused" then
      phase = "done"
    end
    -- End of a round = the moment today's ledger most needs to be persisted (the user will likely close the app next to view the share image).
    save_ledger(nota)
    nota.ui.refresh(PANEL_ID)
    return { ok = true, phase = phase }
  end)

-- The three share buttons: `share_round` / `share_day` only **switch a screen**, `share_close` closes it.
-- ⚠️ They **don't read the ledger or compute anything** — the fields that screen needs are computed each tick in `panel_content`; the command
-- side only moves `share_scope`: one less "second settlement" means one less chance of mismatch.
  nota.command.register("share_round", function()
    if share.can_share(share_ctx(), "round") then
      share_scope = "round"
      nota.ui.refresh(PANEL_ID)
      nota.ui.review(PANEL_ID)
      return { ok = true }
    end
    nota.ui.refresh(PANEL_ID)
    return { ok = true }
  end)

  nota.command.register("share_day", function()
    if share.can_share(share_ctx(), "day") then
      share_scope = "day"
      nota.ui.refresh(PANEL_ID)
      nota.ui.review(PANEL_ID)
      return { ok = true }
    end
    nota.ui.refresh(PANEL_ID)
    return { ok = true }
  end)

  nota.command.register("share_long", function()
    if share.can_share(share_ctx(), "long") then
      share_scope = "long"
      nota.ui.refresh(PANEL_ID)
      nota.ui.review(PANEL_ID)
      return { ok = true }
    end
    nota.ui.refresh(PANEL_ID)
    return { ok = true }
  end)

  nota.command.register("share_close", function()
    share_scope = nil
    nota.ui.refresh(PANEL_ID)
    nota.ui.review(nil)
    return { ok = true }
  end)

  nota.ui.register_panel({
    id = PANEL_ID,
    title = T("Writing Stats"),
    -- Right-side plugin bar (default value, written out so it's visible at a glance).
    location = "right",
    -- ⚠️ **This line is the entire source of "real-time"**: only when the host sees it does it call "time to re-pull" every second; remove it and this
    -- panel degrades to "pull once when switching over". ⚠️ Cost: `render` runs **once per second**, so it may only contain in-memory
    -- arithmetic (if you need subprocesses or network requests, come back and look at this line first).
    live = true,
    render = function()
      return panel_content(nota)
    end,
  })
end

--- Plugin unload (disable, reinstall, app exit). **The final shot at persisting**.
-- ⚠️ This is the only safeguard so "today's ledger" isn't lost: normal exit goes through here, crashes/force-kills don't — at most losing
-- `SAVE_EVERY` seconds (30 seconds) of ledger, a deliberately accepted cost. ⚠️ Errors are only logged; the unload flow shouldn't be blocked by one
-- plugin's remains.
function M.on_unload()
  save_ledger(saved_nota)
end

return M
