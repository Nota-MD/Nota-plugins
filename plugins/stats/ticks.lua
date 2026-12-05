-- Writing statistics: **scales and "how numbers are written"** (split out of `main.lua` on 2026-09-27).
--
-- Two hard reasons for the split:
--
-- 1. **Line count**: `main.lua` hit 1000 lines (the hard limit for `.lua` in this repo, `docs/09` §4),
-- and this block is the **only purely functional** part of the whole plugin — moving it touches no state;
-- 2. It is the **first real user** of `require` (multi-file plugins, `docs/12` §5.9): on the day
-- it was split out, the plugin system had just learned to look for `.lua` in its own directory.
--
-- ⚠️⚠️ **Variable names must be ASCII; Chinese may appear only in comments and strings** (same as the rule at the top of `main.lua`):
-- Lua identifiers may not contain non-ASCII characters; doing so is a **syntax error**, and the symptom is that the whole plugin
-- fails to load and both the panel and the menu disappear.
--
-- This file **does not know `nota`**: it knows nothing about documents, the ledger, or disk I/O; it only arranges numbers and
-- timestamps into something drawable. The translation side comes later (`nota` is not available until `on_load`),
-- so `T` starts as an "identity" stub and is replaced by `bind_text` (same as the section at the top of `main.lua`).

local M = {}

--- Text getter. Returns input unchanged by default — module-level strings should not wait for `nota`.
local T = function(s) return s end

--- Install the real getter. `main.lua` calls it in `on_load` (by then `nota` is available).
function M.bind_text(f)
  T = f
end

--- Format a number as text. `nil` = no result → empty string (the frontend draws a dash, not 0).
function M.num_text(v)
  if not v then
    return ""
  end
  return tostring(v)
end

--- Format a duration as `12:34` (write `1:02:03` if over one hour).
-- ⚠️ **Deliberately different** from `human_span` on the panel (`12 分 34 秒`): the panel reads a sentence, the card reads
-- a single number — `12:34` can be read aligned with the adjacent numbers at a glance.
function M.clock_span(ms)
  local mn = math.floor(ms / 60000)
  local secs = math.floor(ms % 60000 / 1000)
  if mn >= 60 then
    return string.format("%d:%02d:%02d", math.floor(mn / 60), mn % 60, secs)
  end
  return string.format("%d:%02d", mn, secs)
end

--- The date-time in the card's top-right corner. Empty string if no time source is available (that section is not drawn).
function M.date_text(tinfo)
  if not tinfo then
    return ""
  end
  return string.format(T("%d-%02d-%02d %02d:%02d"), tinfo.y, tinfo.mo, tinfo.d, tinfo.hh, tinfo.mi)
end

--- Timestamp in the filename: `20260927-2214`. **Pure ASCII** — it goes into the filesystem.
function M.stamp_text(tinfo)
  if not tinfo then
    return "00000000-0000"
  end
  return string.format("%04d%02d%02d-%02d%02d", tinfo.y, tinfo.mo, tinfo.d, tinfo.hh, tinfo.mi)
end

--- Flatten "how many characters were written in minute N" into an **evenly spaced** speed series (characters/minute).
--
-- ⚠️ Gaps are **filled with 0, not skipped**: skipping would cut the lunch break between two writing sessions out of the x-axis, making the chart read as "writing the whole time" — and "when did it stop" is one of the things this chart is meant to show.
-- Evenly spaced time axis is mandatory (the x-axis is drawn by index).
--
-- ⚠️ When there are too many points, merge into **equal-length buckets** (bucket = whole minutes); value = characters in bucket ÷ minutes in bucket, still a **characters/minute** curve. The frontend accepts at most 200
-- points per chart (`每块上限`). ⚠️ `max_points` is passed in by the caller (`main.lua`'s `MAX_POINTS`): how many points can be drawn on one chart
-- is **a plugin-wide convention** and should not be redefined here.
function M.spread(mins, from_i, to_i, max_points)
  local out = { pts = {}, bucket = 1, from_i = from_i, to_i = to_i }
  if to_i < from_i then
    return out
  end
  local bucket = math.max(1, math.ceil((to_i - from_i + 1) / max_points))
  out.bucket = bucket
  local i = from_i
  while i <= to_i do
    local last_i = math.min(i + bucket - 1, to_i)
    local sums = 0
    for k = i, last_i do
      sums = sums + (mins[k] or 0)
    end
    table.insert(out.pts, math.floor(sums / bucket + 0.5))
    i = last_i + 1
  end
  return out
end

--- Three x-axis ticks for a curve: start, middle, end. ⚠️ Keep only one per position (duplicates overlap text).
--
-- `label_of` may return a string or `{ label = …, big = true }` — the latter means "this tick is a
-- whole hour" (user, 2026-09-27: "use a slightly larger font for hours"), and the host enlarges the font by one step.
function M.three_ticks(from_i, bucket, count, label_of)
  if count < 2 then
    return {}
  end
  -- One tick item: string → label only; table → include `big` as well.
  local function make(at, lb)
    if type(lb) == "table" then
      return { at = at, label = lb.label, big = lb.big }
    end
    return { at = at, label = lb }
  end

  local out = {}
  for _, f in ipairs({ 0, 0.5, 1 }) do
    local idx = math.floor(f * (count - 1) + 0.5)
    local at = idx / (count - 1)
    local item = make(at, label_of(from_i + idx * bucket, f))
    if #out > 0 and at == out[#out].at then
      out[#out] = item -- ⚠️ 撞位了**后写的赢**：点很少（两三个）时，"中间"和"最后"
      -- They land in the same slot — keeping "middle" would prevent the right end from reading "end".
      -- ⚠️ Replace the **entire item** (not just the label): otherwise the "small font" `big = nil` would remain.
    elseif #out == 0 or at > out[#out].at then
      table.insert(out, item)
    end
  end
  return out
end

--- X-axis labels for this round's chart: `开始` / `6 分` / `结束` (**not clock times**; see `main.lua` file header for why).
--
-- ⚠️ If the middle tick **falls exactly on a whole hour** (60 / 120 / … minutes), rewrite it as "2 hours" and **enlarge by one step**
-- — user, 2026-09-27: "for hours, mark how many hours with a slightly larger font". A round rarely reaches one hour,
-- so most of the time this is just "32 min"; when it does reach an hour, the word "hours" is the largest text on this axis.
function M.round_tick(mn, f)
  if f <= 0 then
    return T("Start")
  end
  if f >= 1 then
    return T("End")
  end
  if mn >= 60 and mn % 60 == 0 then
    return { label = string.format(T("%d h"), mn / 60), big = true }
  end
  return string.format(T("%d min"), mn)
end

--- X-axis labels for today's chart: clock times (`09:12`). The x-axis of this chart is **wall-clock time**.
function M.clock_tick(mn)
  local m = mn % 1440
  return string.format("%02d:%02d", math.floor(m / 60), m % 60)
end

--- Number of minor grid cells between major ticks.
--
-- ⚠️ This is the "instrument ruler" half the user asked for on 2026-09-27: major ticks give **numbers**, minor cells give only **density** —
-- without minor cells, the space between two ticks is empty and you cannot tell how close they are. The cell count is plugin-defined (only the plugin
-- knows how many minutes a cell is); **font size and length are host-defined** (`src/ui/share-card.ts`).
function M.minor_per_gap()
  return 4
end

--- Major x-axis ticks for today's card: **labeled by clock hour**.
--
-- User's exact words: "if it's the whole day, use one hour per unit for the x-axis ruler" + "for hours, mark how many
-- hours with a slightly larger font". So:
--
-- * Every tick is a **whole hour** (`09:00`), with `big = true` → the host draws it one size larger;
-- * If too crowded, use 2/3/4/6/8/12-hour steps (the frontend accepts at most 13 ticks per chart, `panel-nodes.ts`);
-- * If not even one tick fits (span under one hour), return an empty table — **do not invent positions**; better to let the host chart show only
-- minor cells than to invent a fake clock tick.
--
-- `from_i` / `bucket` / `count` follow the same convention as `spread`: point i covers
-- `[from_i + i*bucket, …]` minutes, and the x-axis is evenly spaced by index.
function M.day_ticks(from_i, bucket, count)
  if count < 2 or bucket < 1 then
    return {}
  end
  local span = (count - 1) * bucket
  -- Minutes per tick: start at 60 minutes and increase until the ticks fit (12 ticks is the frontend hard limit).
  local step = 0
  for _, h in ipairs({ 1, 2, 3, 4, 6, 8, 12 }) do
    if math.ceil(span / (60 * h)) + 1 <= 12 then
      step = 60 * h
      break
    end
  end
  if step == 0 then
    return {}
  end

  local last_m = from_i + span
  local out = {}
  -- Start from the **first whole hour** (not from `from_i`): `from_i` is "the first minute written today";
  -- if writing starts at 09:12 and we labeled 09:12, every tick would be a non-round number and read as pure noise.
  local m = math.ceil(from_i / step) * step
  while m <= last_m do
    local idx = math.floor((m - from_i) / bucket + 1e-9)
    table.insert(out, { at = idx / (count - 1), label = M.clock_tick(m), big = true })
    m = m + step
  end
  return out
end

-- ⚠️ There used to be a `M.window_ticks` here (the row of x-axis ticks on the panel curve showing "how long ago the oldest point was"),
-- **deleted on 2026-10-04**: that standalone curve (`kind = "chart"`) was folded into the record card
-- (`kind = "cards"`), and the narrow curve in the card has no ticks — it is only 36px tall and cannot fit
-- the "-2 min / -1 min / now" row. The local function that forwarded it in `main.lua` was deleted too.
-- If a ticked curve is needed again someday (e.g. enlarging the chart in the card), retrieve this section from git history.

-- ── Two small helpers needed by the long-term ledger (2026-09-27, heatmap) ──────────────────────────
--
-- ⚠️ This section **does arithmetic only**: which day number a date is, and how to add thousands separators to a number. It knows nothing about the ledger
-- or `nota` — "which window, how many characters in the window" is `main.lua`'s job.

--- Format a number with thousands separators: `128400` → `128,400`.
-- ⚠️ The big number on the card is a 210px-tall line; six digits run together and **you cannot count the digits**;
-- ⚠️ Only non-negative numbers are handled (this plugin only counts characters and days); negative numbers are returned unchanged.
function M.group_text(n)
  local v = math.floor(tonumber(n) or 0)
  if v < 0 then
    return tostring(v)
  end
  -- Insert a comma every three digits from the end: writing forward requires tracking "how many digits remain to the end"; writing backward only checks whether three digits are full.
  local rev = tostring(v):reverse():gsub("(%d%d%d)", "%1,")
  local out = rev:reverse()
  -- ⚠️ When the digit count is exactly a multiple of three, inserting backward adds an extra comma at the **very front** (`999` → `,999`).
  if out:sub(1, 1) == "," then
    out = out:sub(2)
  end
  return out
end

--- `2026-09-27` → day number (1970-01-01 = 0). Returns `nil` if unrecognized.
function M.ymd_number(ymd)
  if type(ymd) ~= "string" then
    return nil
  end
  local y, m, d = ymd:match("^(%d%d%d%d)-(%d%d)-(%d%d)$")
  if not y then
    return nil
  end
  return M.day_number(tonumber(y), tonumber(m), tonumber(d))
end

--- Day number for a Gregorian date (1970-01-01 = 0).
--
-- ⚠️ Computing it ourselves is **forced**: the sandbox only has `nota.time.now()` (giving year/month/day/hour/minute), no
-- `os.time`, no calendar library, and "how many characters written in the past half year" requires summing by day.
-- The algorithm is Howard Hinnant's `days_from_civil` (treat March as the start of the year, use a 400-year
-- leap-year cycle to eliminate all special cases) — **not** the "add 86400 seconds" approximation: that approach is off by a day
-- under daylight saving time and leap years.
function M.day_number(y, m, d)
  if type(y) ~= "number" or type(m) ~= "number" or type(d) ~= "number" then
    return nil
  end
  if m < 1 or m > 12 or d < 1 or d > 31 then
    return nil
  end
  local yy = m <= 2 and y - 1 or y
  local era = math.floor(yy / 400)
  local yoe = yy - era * 400
  local mp = (m + 9) % 12
  local doy = math.floor((153 * mp + 2) / 5) + d - 1
  local doe = yoe * 365 + math.floor(yoe / 4) - math.floor(yoe / 100) + doy
  return era * 146097 + doe - 719468
end

--- The **Monday** of the week containing that day (same day-number scheme).
-- ⚠️ 1970-01-01 is a **Thursday**, so the offset is 3, not 0 (`(n + 3) % 7`: Thursday → 3).
function M.monday_of(n)
  return n - (n + 3) % 7
end

return M
