-- Stats buttons and share screen: ③ the toggle, ④ the three "make share image" buttons, and the three share images
-- (session / today / long-term) fields (split out of `main.lua` on 2026-10-04).
--
-- Same rule as the `ticks.lua` / `cards.lua` splits: after the Δt window batch was done
-- `main.lua` hit 1065 lines, while `.lua` has a hard limit of 1000 (`docs/09` §4).
--
-- ⚠️ Picked this chunk for the same reason as `cards.lua`: it is **read-only** — every spot is "read a value someone else computed,
-- send out a card or a row of buttons", and writes back no field. It reads state via `ctx` (an explicitly passed-in table)
-- and **not** `require("main")`: Lua's `require` is one-way, so referencing back would create a cycle.
-- ⚠️ `ctx` contains **reads only**: none of these functions writes back a field (writing would make it state hidden in parameters).
--
-- ⚠️ There is **no** `require("ticks")` here: the scale functions used (`three_ticks` / `day_ticks` /
-- `num_text` …) are all passed in by `ctx` — same rule as `cards.lua`; the benefit is that "which things these functions
-- actually know about" is written on the lines at the call site, not scattered across a pile of `require` at the module top.
--
-- ⚠️⚠️ **Variable names must be ASCII; Chinese may appear only in comments and strings** (same as the rule at the top of `main.lua`):
-- Lua identifiers may not contain non-ASCII characters; doing so is a **syntax error**, whose symptom is the whole plugin failing to load,
-- with the panel and menu disappearing together. This batch tripped on it once (a parameter in `average_rate` was written in Chinese).
--
-- ⚠️ The translation side arrives one step later (`nota` only reaches `on_load`), so `T` first provides a "return as-is"
-- stub, replaced by `bind_text` (same as `ticks.lua` / `cards.lua` / `long.lua`).

local M = {}

--- Text getter. Returns as-is by default — module-level strings should not wait for `nota` anyway.
local T = function(s) return s end

--- Wire in the real getter. `main.lua` is called in `on_load` (that is when `nota` becomes available).
function M.bind_text(f)
  T = f
end

-- ── Buttons ─────────────────────────────────────────────────────────────────
--
-- The buttons on the panel (**consolidated into one toggle on 2026-10-04**).
--
-- That day the user sent two sports-watch screenshots as reference and said: "Combine into one toggle:
-- 'start/pause/resume' as one button plus 'end'". So:
--
-- | State | The toggle | The "end" button |
-- |---|---|---|
-- | `idle` | "Start recording" | not shown |
-- | `running` | "Pause" | "Stop" |
-- | `paused` | "Resume" | "Stop" |
-- | `done` | "Go again" | not shown |
--
-- ⚠️ The benefit of merging is not just one fewer button: "Start recording" and "Go again" were two different labels
-- but ran the same code path (`start`) — on the state diagram they were always **two names for the same action**.
-- After consolidating into one toggle, "this button advances the session by one step" is a single line in the table.
-- ⚠️ "Stop" still **appears only while running/paused** and is always **rightmost**: it is the only irreversible action,
-- so a fixed position matters more than looks (unchanged since the first version).
local TOGGLE = {
  idle = { label = "Start recording", command = "start", style = "primary" },
  running = { label = "Pause", command = "pause" },
  paused = { label = "Resume", command = "resume", style = "primary" },
  done = { label = "Start another round", command = "start", style = "primary" },
}

--- The "stop" button. ⚠️ **No state** (that row in the table refuses to hardcode a phase): it is the same thing in `running` and
--- `paused`; writing it twice would create two copies that can disagree.
local STOP = { label = "Stop", command = "stop", style = "danger" }

local BUTTONS = {
  idle = { TOGGLE.idle },
  running = { TOGGLE.running, STOP },
  paused = { TOGGLE.paused, STOP },
  done = { TOGGLE.done },
  -- The share screen has only one "Back" button: this screen is for **viewing**; all actions are below the card (the two frontend buttons).
  share = {
    { label = "Back", command = "share_close" },
  },
}

-- The three "make a share image" buttons (moved out of the group above on 2026-10-04, placed **below the record card**).
--
-- ⚠️ They do not belong to "control this session" (that is the group above); they "take this record away" — placed together with the record card,
-- the order the user sees is "this is the record → it can be made into an image". ⚠️ Conversely, **the panel has
-- only these two button groups**: ③ control this session, ④ take away that record.
-- ⚠️ `needs` is **for the plugin's own use** (not sent to the frontend): when there is nothing to share, that button does not appear
-- — a button that "only yields an empty message when clicked" is worse than a greyed-out button.
local SHARE_BUTTONS = {
  { label = "Make this round's card", command = "share_round", needs = "round" },
  { label = "Make today's card", command = "share_day", needs = "day" },
  { label = "Make the long-term card", command = "share_long", needs = "long" },
}

--- Whether there is anything to share right now. `round` = the session just finished; `day` = there is data today; `long` = the long-term ledger is worth drawing.
function M.can_share(ctx, needs)
  if needs == "round" then
    return ctx.phase == "done" and ctx.total_add > 0
  end
  if needs == "long" then
    -- ⚠️ At least **two days** must have text: one day's data is a lone cell on the half-year chart, and "this button
    -- yields a chart that looks broken when clicked" is worse than "this button temporarily does not appear" (same as `needs` above).
    local st = ctx.long_stats and ctx.long_stats() or nil
    return st ~= nil and st.days >= 2
  end
  return ctx.today ~= nil and ctx.today.words > 0
end

--- A list of button definitions → the list that can be sent out (those with `needs` go through `can_share` first).
--- ⚠️ `T()` must come after module load (translations are only wired in at `on_load`), so translate **on the fly**, not hardcoded in the table.
local function buttons_of(ctx, list)
  local out = {}
  for _, b in ipairs(list or {}) do
    if not b.needs or M.can_share(ctx, b.needs) then
      table.insert(out, { label = T(b.label), command = b.command, style = b.style })
    end
  end
  return out
end

--- ③ That group (the current state's entry).
function M.buttons_for(ctx, now_phase)
  return buttons_of(ctx, BUTTONS[now_phase])
end

--- ④ The group below (the three make-share-image buttons). **Returns an empty table if none can be sent** (the caller omits that block).
function M.share_buttons(ctx)
  return buttons_of(ctx, SHARE_BUTTONS)
end

-- ── The three share images ───────────────────────────────────────────────────────────
--
-- ⚠️ This section **only counts and writes fields**, drawing not a single pixel (drawing is `src/ui/share-card.ts`).
-- What is produced here is the entire content of the `kind = "share"` block.
--
-- ⚠️ **The "how to write the numbers, where to place the ticks" half moved to `ticks.lua` on 2026-09-27**: those are the only part of the whole
-- plugin that **does not touch state**; moved only to push `main.lua` back under 1000 lines. Here we get
-- `num_text` / `group_text` / `three_ticks` / `day_ticks` via `ctx`.

--- Today's average speed (chars/minute). Too short means `nil` (same reason as `MIN_SPAN_MS` in `main.lua`).
local function day_rate(ctx)
  if not ctx.today or ctx.today.ms < ctx.min_span_ms then
    return nil
  end
  return math.floor(ctx.today.words / ctx.today.ms * 60000 + 0.5)
end

--- The minute this session reached (the largest key in `round_mins`, 0-based). 0 if nothing was recorded.
--- ⚠️ Extracted because **two places** need it: the share-image card (per-minute for the whole session) and the record card on the panel
--- (the curve after settlement, see `cards.lua::round_points`). Computing it twice would give two "where this session got to" values that can disagree.
--- ⚠️ It is a **pure function** (takes the `round_mins` table, does not touch state),
--- so `main.lua` also calls it directly.
function M.round_last_minute(mins)
  local to_i = 0
  for mi in pairs(mins) do
    if mi > to_i then
      to_i = mi
    end
  end
  return to_i
end

--- Apply user-authored copy to a freshly built card.
local function with_share_options(ctx, card)
  local opt = ctx.share_options or {}
  if opt.title and opt.title ~= "" then
    card.title = opt.title
  end
  if opt.subtitle and opt.subtitle ~= "" then
    card.subtitle = opt.subtitle
  end
  if opt.metric_label and opt.metric_label ~= "" then
    card.label = opt.metric_label
  end
  if opt.note and opt.note ~= "" then
    card.foot = opt.note
  end
  if opt.show_date == false then
    card.date = ""
  end
  return card
end

--- Fields for the "this session" card.
function M.round_card(ctx)
  local series = ctx.spread(ctx.round_mins, 0, M.round_last_minute(ctx.round_mins))
  return with_share_options(ctx, {
    kind = "share",
    title = T("Writing Stats"),
    subtitle = "Writing Stats",
    date = ctx.date_text(ctx.nowinfo),
    label = T("Round average"),
    value = ctx.num_text(ctx.round_rate()),
    unit = T("words / min"),
    points = series.pts,
    x_ticks = ctx.three_ticks(0, series.bucket, #series.pts, ctx.round_tick),
    x_minor = ctx.minor_per_gap(),
    stats = {
      { k = T("Total"), v = ctx.group_text(ctx.total_add), small = T("words") },
      { k = T("Duration"), v = ctx.clock_span(ctx.elapsed_ms), small = "" },
      { k = T("Peak"), v = tostring(math.floor(ctx.peak_rate + 0.5)), small = T("words/min") },
    },
    foot = string.format(T("This round you wrote %s words"), ctx.group_text(ctx.total_add)),
    file = "nota-stats-round-" .. ctx.stamp_text(ctx.nowinfo) .. ".png",
  })
end

--- Fields for the "today" card. No card if there is no data today (the caller blocks it earlier).
function M.day_card(ctx)
  local r = ctx.today
  local series = ctx.spread(r.mins, r.first or 0, r.last or 0)
  -- ⚠️ The today card **does not use three tiers**: its x-axis is **clock time**; on 2026-09-27 the user asked for "an x-axis ruler in units of
  -- one hour" plus "use a slightly larger font at the hour marks" — `ticks.day_ticks` picks 1/2/3/4/6/8/12 hours per tier based on the span,
  -- each tier on the hour and each enlarged by one size.
  -- ⚠️ **Fall back to three clock-time ticks if fewer than two tiers fit** (start/middle/end): when only seven or eight minutes were written today, the hourly ruler
  -- shows only a single "22:00", harder to read than the ticks — at that span, "from what time to what time" is what this chart should say.
  local axis = ctx.day_ticks(r.first or 0, series.bucket, #series.pts)
  if #axis < 2 then
    axis = ctx.three_ticks(r.first or 0, series.bucket, #series.pts, ctx.clock_tick)
  end
  return with_share_options(ctx, {
    kind = "share",
    title = T("Writing Stats"),
    subtitle = "Writing Stats",
    date = ctx.date_text(ctx.nowinfo),
    label = T("Today's average"),
    value = ctx.num_text(day_rate(ctx)),
    unit = T("words / min"),
    points = series.pts,
    x_ticks = axis,
    x_minor = ctx.minor_per_gap(),
    stats = {
      { k = T("Written today"), v = ctx.group_text(r.words), small = T("words") },
      { k = T("Recorded today"), v = ctx.clock_span(r.ms), small = "" },
      { k = T("Today's peak"), v = tostring(math.floor(r.peak + 0.5)), small = T("words/min") },
    },
    foot = string.format(T("Today you wrote %s words"), ctx.group_text(r.words)),
    file = "nota-stats-day-" .. r.ymd .. ".png",
  })
end

-- ── The long-term ledger (heatmap, 2026-09-27) ──────────────────────────────────────
--
-- User: "Add a feature, a heatmap like Contribution Graph, recording long-term data.
-- Record only typing counts. The feature belongs to the ECG plugin."
--
-- ⚠️ **The computing half is in `long.lua`**: how the window is defined, which days count, how that string is assembled —
-- those are pure arithmetic; someone just has to pass the ledger in.

--- The long-term share card. `st` is the stats computed by `main.lua` (`long_stats()`).
function M.long_card(ctx, st)
  return with_share_options(ctx, ctx.long.card(ctx.days, st, ctx.nowinfo))
end

--- The day-cell string on that heatmap.
function M.days_text(ctx, st)
  return ctx.long.days_text(ctx.days, st)
end

--- That human-readable sentence ("in the last N weeks, you wrote X chars on M days").
function M.long_saying(ctx, st)
  return ctx.long.saying(st)
end

--- Panel block ① **long-term** (heatmap + one human-readable sentence). **Returns no block only when even the dates cannot be read**.
-- ⚠️ **Changed on 2026-10-07** (user's words: "'Long-term records' should also be shown by default"): previously there was also a
-- `st.days <= 0` — a ledger with not a single char written **drew no block at all**, so a freshly installed machine opening the panel could not see
-- the words "Long-term records". Now **an empty ledger is still drawn**: a full grid of empty cells + one sentence "in the last N weeks, you wrote 0 chars
-- on 0 days" (same principle as "default watch face": the cells on the dial should always be there).
-- ⚠️ **The cost is recorded honestly**: the panel redraws once per second, and this block assembles a string of several hundred chars and the frontend lays out
-- over 180 cells (`ui/heatmap.ts` spreads 182 days into 7×26 `<span>`) — **laid out even when there is no data**.
-- This is what the user explicitly asked for, not a missed optimization; if it is truly too costly, the right fix is to have the frontend cache that cell, not to swallow
-- the block (the symptom of swallowing is "nothing at all after install").
-- ⚠️ That human-readable sentence is **necessary**: the cells mean nothing to a screen reader (the frontend block attaches `aria-hidden`),
-- so "how many chars on how few days" needs a sentence that can be spoken.
-- ⚠️ **Since 2026-10-04 this block is at the very top** (in the user's reference image, the long-term record comes first),
-- so the leading `separator` is gone — it originally separated this from the block above, but now there is nothing
-- above it, so keeping it would be a stray horizontal line at the top of the panel.
function M.long_blocks(ctx)
  local st = ctx.long_stats()
  if not st then
    return {}
  end
  return {
    {
      kind = "heatmap",
      title = T("Long-term record"),
      unit = T("words"),
      days = M.days_text(ctx, st),
      weeks = st.weeks,
      to = st.ymd,
    },
    { kind = "text", tone = "muted", text = M.long_saying(ctx, st) },
  }
end

return M
