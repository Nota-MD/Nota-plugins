-- Panel content for writing stats: ② small-text data overview and ④ record cards (split from `main.lua` on 2026-10-04).
--
-- The ruler for this split is the **same one** as `ticks.lua`, just with a different number: after this batch (converting the panel to the sports
-- watch layout), `main.lua` hit 1055 lines again, while `.lua`'s hard limit is 1000
-- (`docs/09` §4). This section was chosen because it is the **only part of the whole plugin that holds no state**:
-- it only reads numbers computed elsewhere and only emits fields (`kind = "fields"` / `kind = "cards"`); moving it
-- cannot affect any timeline.
--
-- ⚠️⚠️ **Variable names must be ASCII; Chinese is only allowed in comments and strings** (same as the rule at the top of `main.lua`
-- ): Lua identifiers must not contain non-ASCII characters; doing so is a **syntax error**, and the symptom is that the whole plugin
-- fails to load, with the panel and menu disappearing together.
--
-- ⚠️ The translation side arrives one step later (`nota` is not available until `on_load`), so `T` is first given a stub that "returns
-- as-is", later replaced by `bind_text` (same as `ticks.lua` / `long.lua`).
--
-- ⚠️ **It reads state via `ctx` (a table describing "how this beat is doing"), not `require("main")`**:
-- Lua's `require` is one-way; referencing back would create a cycle. The table is built fresh by `main.lua` each time the panel is drawn
-- (`card_ctx`) — the cost of one table per second is negligible, and in exchange "which things these functions actually know about"
-- is written on the lines at the call site, rather than scattered across dozens of upvalues.
-- ⚠️ `ctx` is **read-only**: these functions do not write back a single field (writing back would make it state hidden in parameters).

local M = {}

--- Text getter. Returns input as-is by default — module-level strings should not wait for `nota` anyway.
local T = function(s) return s end

--- Wire in the real getter. `main.lua` is called in `on_load` (that is when `nota` becomes available).
function M.bind_text(f)
  T = f
end

--- ② Those few small lines: this round's breakdown + **how** the big number is **computed**.
--
-- `ctx` needs four things: `round_words` (how many characters written this round), `elapsed_ms` (how long recorded),
-- `peak_rate` (peak chars/min), `window_s` (how many seconds the big number looks back over, added 2026-10-04);
-- also borrows `ctx.span_text` (to phrase duration in plain words).
-- ⚠️ Only include **numbers beyond those already on the record card**: the big number on the card is speed; these lines are its annotations.
-- ⚠️ "Whole document" is **not** here — it is in the summary line below the record cards. "The same number written in two places"
-- will sooner or later have one place forgotten (this used to be written once here and once on the share image).
--
-- ⚠️ **The window line was added on 2026-10-04** (the user asked that day for the big number to be computed over "the last Δt seconds",
-- with Δt as a slider on the settings page): after dragging the slider, you must immediately see whether it took effect.
-- ⚠️ The label and the slider use the **same key** (`"Speed window"`): translate once, both are correct.
function M.overview(ctx)
  return {
    { label = T("Written this round"), value = string.format(T("%d words"), ctx.round_words) },
    { label = T("Recorded for"), value = ctx.span_text(ctx.elapsed_ms) },
    {
      label = T("Peak speed"),
      value = string.format(T("%d words/min"), math.floor(ctx.peak_rate + 0.5)),
    },
    { label = T("Speed window"), value = string.format(T("last %d s"), ctx.window_s) },
  }
end

--- The points on this round's curve.
--
-- `ctx` needs several things: `phase`, `round_mins`, `last_minute()` (which minute this round has recorded up to),
-- `spread(mins, from, to)`, `plot()` (per-second samples from the last three minutes).
--
-- ⚠️ While running/paused, provide the **per-second** series (samples from the last three minutes, i.e. the original "ECG"), and after
-- settlement switch to the **whole-round per-minute** series: while running you want to see "how the last few minutes fluctuated" (user's words:
-- "real-time display… s-t chart below"), and after settlement you want to see "how the whole round went".
-- Neither is fake; they are just two granularities of the same process.
function M.round_points(ctx)
  if ctx.phase == "done" then
    return ctx.spread(ctx.round_mins, 0, ctx.last_minute()).pts
  end
  return ctx.plot()
end

--- ④ That series of record cards.
--
-- `ctx` needs: the items from `round_points` above, plus `num_text` (numbers written as words), `group_text`
-- (numbers with thousands separators), `long_stats()` (the long-term ledger).
--
-- ⚠️ Order is **newest first** (this round → today → long-term). The three on the reference image list dates in reverse
-- (10/3, 9/27, 9/13), same meaning: the most recent is at the top.
-- ⚠️ **Still emit even when there are none** (see the section below): the "whole document" in the summary line is always present.
-- ⚠️ **Starting 2026-10-07, the idle screen also has the this-round card** (user's words: "default watch interface") —
-- that screen goes from "one line of explanation + one button" to "the sports-watch face, just with all numbers at 0".
--- `shown` is the speed reading for this beat (`panel_content` has already computed it by phase; when paused it is the
--- frozen value) — **do not compute it again here**; see `docs/13` §14.4 "freeze" for the reason.
function M.record_cards(ctx, shown, words, day_row)
  local items = {}

  -- This-round series: **emit in all four phases**.
  -- ⚠️ Also emit on the "not started yet" screen (2026-10-07, user's words "default watch interface"): as soon as the panel opens
  -- it should look like the sports watch — one big number + a line below, except at this moment it honestly shows 0
  -- (a real watch also shows 00:00 when powered on; this screen should not express "not started yet" by "showing nothing").
  -- ⚠️ **The idle big number must not go through `num_text(shown)`**: in the idle phase `shown` is `nil`,
  -- and `num_text(nil)` returns an empty string, which the render layer draws as a dash — "not started yet" should show `0`,
  -- not "no reading" (that is what `running` looks like when it has just started and has not sampled enough; see the test case at `bignum`).
  items[#items + 1] = {
    icon = "round",
    value = ctx.phase == "idle" and "0" or ctx.num_text(shown),
    unit = T("words / min"),
    caption = string.format(
      T("This round · %s words · %s"),
      ctx.group_text(ctx.round_words),
      ctx.span_text(ctx.elapsed_ms)
    ),
    -- ⚠️ When idle, `plot()` is empty (samples only accumulate while running), so this line is naturally empty
    -- — no need to special-case a `{}` here.
    points = M.round_points(ctx),
  }

  local r = day_row
  if r and r.words > 0 then
    local series = ctx.spread(r.mins, r.first or 0, r.last or 0)
    items[#items + 1] = {
      icon = "today",
      value = ctx.group_text(r.words),
      unit = T("words"),
      caption = string.format(T("Today · %d rounds"), r.rounds),
      points = series.pts,
    }
  end

  -- Long-term series: ⚠️ threshold matches `can_share("long")` (**starts at two days**), otherwise you get
  -- "long-term on the record card but not in the share button" — two places that disagree.
  local st = ctx.long_stats()
  if st and st.days >= 2 then
    items[#items + 1] = {
      icon = "long",
      value = ctx.group_text(st.total),
      unit = T("words"),
      caption = string.format(
        T("The last %d weeks · %d days with writing"),
        st.weeks,
        st.days
      ),
      points = {},
    }
  end

  -- ⚠️ **Still emit even when there is not a single record**: the summary line below (whole document) is present on every screen;
  -- if it were omitted too, the screen for "no records yet" would be left with just one line of explanation and one button.
  -- In that case, do not draw that small heading line (there is no box for it to head).
  return {
    kind = "cards",
    title = #items > 0 and T("Writing record") or "",
    items = items,
    -- The summary line gives the **whole document**, not the sum of the items above: the intervals of the three records **nest inside each other**
    -- (long-term ⊇ today ⊇ this round), so adding them up gives a meaningless number.
    -- ⚠️ Therefore the label says "whole document" rather than "total" — "total" would make people think it is a sum.
    total = {
      label = T("Whole document"),
      value = ctx.group_text(words),
      unit = T("words"),
    },
  }
end

return M
