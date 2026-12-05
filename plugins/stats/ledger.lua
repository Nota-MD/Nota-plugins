-- File format of today's ledger: how to read, how to write, when to drop (split from `main.lua` on 2026-09-27).
--
-- The only reason for the split is **line count**, but it's hard: after merging the long-term part, `main.lua` hit 1033
-- lines, while this repo's hard limit for `.lua` is 1000 (`docs/09` §4). The `require` path was
-- first blazed by `ticks.lua` (multi-file plugin, `docs/12` §5.9) — this is the **third** user.
--
-- ⚠️ The split is **by "does it know about state"**, not by length:
--
-- * This file **does not know `days`** — the whole ledger is passed in by the caller (`M.load(days, …)`);
-- it also **does not know `today` / `dirty`**, let alone ask about `nota.time`. "Whether to clear the dirty bit after writing"
-- is the caller's business (`M.save` only answers "did it write").
-- * What stays in `main.lua` is the state itself: `days` / `today` / `dirty`, plus paging
-- (`roll_day` needs to touch `today`, and `today` is "the entry currently being recorded").
--
-- ⚠️⚠️ **Variable names must be ASCII; Chinese only in comments and strings** (same as the rule at the top of `main.lua`
-- ): Lua identifiers must not contain non-ASCII characters; writing one is a **syntax error**, and the symptom is the whole plugin
-- failing to load, with panel and menu both disappearing.
--
-- ⚠️ This file **leaves no opening for `T`**: it shows the user nothing (only one line on failure,
-- `nota.log.warn`, which is a log, not UI), so it doesn't need the `bind_text` machinery.

local M = {}

-- The filename on disk. **ASCII**: `nota.data` only accepts ASCII names (see `lua/api/data.rs`).
local LEDGER = "days.txt"

-- How many days to keep the ledger: **the two kinds of rows are counted separately** (since 2026-09-27).
--
-- Before that it was "keep everything for 7 days", because back then the ledger only served "today" and "this round". The heatmap wants
-- **long-term** data (user's words: "record long-term data"), so the daily row must be kept longer — a bit over a year.
--
-- ⚠️ The split is based on **how fat the row is**: one `d` row per day (tens of bytes; 400 days is only a dozen KB), while
-- `m` can be up to 1440 rows per day (one per minute; 7 days caps at a hundred-odd KB). Together the two limits are still
-- far below `nota.data`'s 1 MiB.
-- ⚠️ Days beyond `KEEP_MIN_ROWS` **drop only the minute ledger, not the daily ledger**: the panel's curve and
-- "today" need the minutes within a day, while the heatmap needs "how many characters were written that day" — the latter is in the `d` row.
local KEEP_DAY_ROWS = 400
local KEEP_MIN_ROWS = 7

--- An empty record.
function M.new_day(ymd)
  return { ymd = ymd, words = 0, ms = 0, peak = 0, rounds = 0, mins = {} }
end

--- Derive "first write" and "last write" (both the minute of the day) from the sparse minute ledger.
--- ⚠️ These two numbers **are not stored in the file**: they are a function of the minute ledger, and storing two copies would eventually disagree.
function M.fill_bounds(r)
  r.first, r.last = nil, nil
  for mi in pairs(r.mins) do
    if not r.first or mi < r.first then r.first = mi end
    if not r.last or mi > r.last then r.last = mi end
  end
end

--- Delete old ledger entries beyond "keep N days". `ymd` is a fixed-width string like `2026-09-27`, so **lexicographic order is time order**.
-- ⚠️ It must come **before** `M.load` (Lua is declare-before-use): treating it as an undeclared name is a
-- "call on nil" — the symptom is that **people who can read back a ledger fail to load the plugin** (people with an empty ledger are fine, so it won't show up on a dev machine).
--
-- Two cuts, see the two constants above: whole entries dropped are the oldest days (beyond `KEEP_DAY_ROWS`),
-- and only the **minute ledger** is dropped for the days before that (beyond `KEEP_MIN_ROWS`).
function M.prune(days)
  local keys = {}
  for ymd in pairs(days) do
    table.insert(keys, ymd)
  end
  table.sort(keys)
  while #keys > KEEP_DAY_ROWS do
    days[table.remove(keys, 1)] = nil
  end
  -- ⚠️ Count from the **oldest** end forward (`keys` is ascending) until `KEEP_MIN_ROWS` days remain.
  for i = 1, #keys - KEEP_MIN_ROWS do
    local r = days[keys[i]]
    -- ⚠️ Also wipe `first` / `last`: those two numbers are a function of the minute ledger (`fill_bounds`),
    -- and once the minute ledger is gone they become **numbers with no source**, and keeping them only makes people think that day still has a minute ledger.
    if r and (next(r.mins) ~= nil or r.first) then
      r.mins = {}
      r.first, r.last = nil, nil
    end
  end
end

--- Read back the ledger. **If it can't be read, treat it as absent** (no error, no partial read).
--
-- ⚠️ The three "don't recognize" criteria are deliberate: first line isn't `v1` (version newer than this plugin), a number can't be parsed, or the date string is malformed. A partially read ledger is a ledger with **mismatched numbers**, and "today's ledger is missing
-- 300 characters" leaves no clue to investigate — better to treat today as starting from scratch.
function M.load(days, nota)
  local ok, text = pcall(function()
    return nota.data.read(LEDGER)
  end)
  if not ok or type(text) ~= "string" then
    return
  end

  local saw_version = false
  for lines in text:gmatch("[^\n]+") do
    if lines == "v1" then
      saw_version = true
    elseif not saw_version then
      return
    else
      local kind, rest = lines:match("^(%a+) (.+)$")
      if kind == "d" then
        local ymd, c, ms, pk, rd = rest:match("^(%S+) (%d+) (%d+) (%d+) (%d+)$")
        if ymd then
          days[ymd] = {
            ymd = ymd,
            words = tonumber(c),
            ms = tonumber(ms),
            peak = tonumber(pk),
            rounds = tonumber(rd),
            mins = {},
          }
        end
      elseif kind == "m" then
        local ymd, mi, c = rest:match("^(%S+) (%d+) (%d+)$")
        local r = ymd and days[ymd]
        -- ⚠️ Drop a `m` row whose day can't be identified: fabricating a record with only a minute ledger and no total would make "0 characters written today" and a curve appear on the panel at the same time.
        if r then
          r.mins[tonumber(mi)] = tonumber(c)
        end
      end
    end
  end

  for _, r in pairs(days) do
    M.fill_bounds(r)
  end
  M.prune(days)
end

--- Write the ledger back to disk; returns `true` on success. **Whether to write** is decided by the caller (the dirty bit is on that side).
function M.save(days, nota)
  if not nota then
    return false
  end

  local keys = {}
  for ymd in pairs(days) do
    table.insert(keys, ymd)
  end
  table.sort(keys)
  local lines = { "v1" }
  for _, ymd in ipairs(keys) do
    local r = days[ymd]
    table.insert(
      lines,
      string.format("d %s %d %d %d %d", r.ymd, r.words, r.ms, math.floor(r.peak + 0.5), r.rounds)
    )
    local mn = {}
    for mi in pairs(r.mins) do
      table.insert(mn, mi)
    end
    table.sort(mn)
    for _, mi in ipairs(mn) do
      table.insert(lines, string.format("m %s %d %d", r.ymd, mi, r.mins[mi]))
    end
  end

  local ok, err = pcall(function()
    return nota.data.write(LEDGER, table.concat(lines, "\n") .. "\n")
  end)
  if ok then
    return true
  end
  -- ⚠️ Failing to write is **not** this screen's problem: the panel still shows the in-memory ledger (which is correct), it just loses a chunk after restart. So log one line, don't pop a notification.
  nota.log.warn("今日的账没能写回磁盘：" .. tostring(err))
  return false
end

return M
