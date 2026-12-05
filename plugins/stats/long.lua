--
-- Long-term writing statistics ledger (split from `main.lua` on 2026-09-27; needed by the heatmap).
--
-- Reason for the split is the same as `ticks.lua`, but more pressing: **line count**. With this section added, `main.lua`
-- is 1117 lines, while this repo's hard limit for `.lua` is 1000 (`docs/09` §4). This block also happens to be a chunk that can be moved
-- out wholesale — it touches no state; it only needs the ledger and "now" passed in (the two parameters below).
--
-- It **compresses the `days` ledger into a sendable form**: the one-cell-per-day record series (`days` field,
-- format determined by the host, see `src/ui/heatmap.ts` header — the host has a limit of 200
-- items per layer, so one item per day can't be sent at all), plus three numbers (total chars / days with writing / max in a single day).
--
-- ⚠️ The window (how many weeks, from which day to which day) is **decided here**; the host takes it as-is: the host only recognizes `weeks` and
-- `to`; it has no concept of "since the ledger began". So the panel and the share-image card use the **same** window and
-- the same numbers — computing each separately would show two different total char counts on the same screen.
--
-- ⚠️⚠️ **Variable names must be ASCII** (same as the rule at the top of `main.lua`): Lua identifiers may not contain non-
-- ASCII characters; doing so is a syntax error, and the symptom is the entire plugin failing to load.
--
-- It **does not know `nota`**: the ledger and "now" are passed in by `main.lua` (`days` / `nowinfo`),
-- the translation side lags one step behind (`bind_text`, same scheme as `ticks.lua`).

local ticks = require("ticks")

local M = {}

--- Text accessor. Returns input as-is by default — module-level strings shouldn't wait on `nota`.
local T = function(s) return s end

--- Wire in the real accessor. `main.lua` is called in `on_load`.
function M.bind_text(f)
  T = f
end

--- Max columns for the long-term ledger (half a year) / min columns (two months).
-- ⚠️ The lower bound of 8 matches the host's clamp (`ui/heatmap.ts`): when the ledger has just started, spreading over half a year leaves only
-- two lonely colored cells on the chart — that's not "long-term data", that's two months of data spread over half a year.
local WEEKS_MAX = 26
local WEEKS_MIN = 8

--- How many columns to spread in the long-term ledger: from the week of the **first record with writing** to the current week.
-- ⚠️ Count by "Monday to Monday", not by dividing days by 7: on the host side one column is one week (Monday to Sunday);
-- dividing by days would add an extra column on weeks that straddle the boundary.
function M.weeks(days, today_n)
  local first_n = nil
  for ymd, r in pairs(days) do
    if (r.words or 0) > 0 then
      local n = ticks.ymd_number(ymd)
      if n and (not first_n or n < first_n) then
        first_n = n
      end
    end
  end
  if not first_n then
    return WEEKS_MIN
  end
  local w = math.floor((ticks.monday_of(today_n) - ticks.monday_of(first_n)) / 7) + 1
  if w < WEEKS_MIN then
    return WEEKS_MIN
  end
  if w > WEEKS_MAX then
    return WEEKS_MAX
  end
  return w
end

--- Window and three numbers for the long-term ledger. If the date is unavailable, returns `nil` (in which case the whole long-term section is hidden).
-- ⚠️ **Still returns** when nothing was written on any day (`days == 0`) — "this ledger has been open 12 weeks, not a single word written" is
-- a fact; the caller just doesn't draw that block based on it (see `panel_content`).
function M.stats(days, tinfo)
  if not tinfo or not tinfo.ymd or tinfo.ymd == "" then
    return nil
  end
  local today_n = ticks.ymd_number(tinfo.ymd)
  if not today_n then
    return nil
  end
  local weeks = M.weeks(days, today_n)
  -- First day of the window = Monday of the current week, counting back `weeks - 1` weeks (same origin as the host's cell layout).
  local from_n = ticks.monday_of(today_n) - (weeks - 1) * 7

  local total, held, peak = 0, 0, 0
  for ymd, r in pairs(days) do
    local n = ticks.ymd_number(ymd)
    -- ⚠️ Records outside the window **are excluded**: the 400 days kept in the ledger are longer than the window; including them all would make the "total chars"
    -- not match what's drawn on the chart (the chart only draws the days in the window).
    if n and n >= from_n and n <= today_n then
      local c = r.words or 0
      total = total + c
      if c > 0 then
        held = held + 1
      end
      if c > peak then
        peak = c
      end
    end
  end

  return {
    ymd = tinfo.ymd,
    weeks = weeks,
    from_n = from_n,
    today_n = today_n,
    total = total,
    days = held,
    max = peak,
    -- Daily average is over "**days with writing**", not window days: with a denominator of 182, someone who only writes on weekends
    -- would be counted as 30 chars per day, when their real rhythm is "400 chars on a weekend day".
    avg = held > 0 and math.floor(total / held + 0.5) or 0,
  }
end

--- The days in the window are compressed into **a single string**: `2026-09-27:1284 2026-09-26:0 …` (ascending).
-- ⚠️ Ascending order is just for readability in logs; the host builds the table by date, so order doesn't affect it.
-- ⚠️ **Days with 0 chars are also sent**: that day exists in the ledger (`d` row); "ledger recorded but nothing written" and
-- "ledger not yet started that day" both appear as blank cells on the chart, but the former at least shows that day's data is complete.
function M.days_text(days, st)
  local rows = {}
  for ymd, r in pairs(days) do
    local n = ticks.ymd_number(ymd)
    if n and n >= st.from_n and n <= st.today_n then
      table.insert(rows, { n = n, ymd = ymd, words = r.words or 0 })
    end
  end
  table.sort(rows, function(a, b)
    return a.n < b.n
  end)
  local out = {}
  for _, row in ipairs(rows) do
    table.insert(out, row.ymd .. ":" .. tostring(row.words))
  end
  return table.concat(out, " ")
end

--- The long-term human-readable sentence (one line on the panel, one in the card footer). **Shared by both places** to avoid inconsistent wording.
function M.saying(st)
  return string.format(
    T("The last %d weeks: %d days with writing, %s words"),
    st.weeks,
    st.days,
    ticks.group_text(st.total)
  )
end

--- Fields for the "long-term" card (**heatmap**: `shape = "heat"`).
-- ⚠️ `days` is the **first parameter**: this module doesn't know the ledger (see file header); building that cell string relies on
-- `days_text`, which needs the ledger itself.
function M.card(days, st, tinfo)
  return {
    kind = "share",
    shape = "heat",
    days = M.days_text(days, st),
    weeks = st.weeks,
    to = st.ymd,
    less = T("Less"),
    more = T("More"),
    title = T("Writing Stats"),
    subtitle = "Writing Stats",
    date = ticks.date_text(tinfo),
    label = T("Total in this window"),
    value = ticks.group_text(st.total),
    unit = T("words"),
    stats = {
      { k = T("Days with writing"), v = tostring(st.days), small = T("days") },
      { k = T("Daily average"), v = ticks.group_text(st.avg), small = T("words/day") },
      { k = T("Busiest day"), v = ticks.group_text(st.max), small = T("words") },
    },
    foot = M.saying(st),
    file = "nota-stats-long-" .. st.ymd .. ".png",
  }
end

return M
