-- "AI-readable files": pick a few `.md` from the workspace and send them to the model together (`docs/07` item 61 (c)).
--
-- The user's exact words were "**you can choose the AI-readable scope, i.e. md files, at most 5, with a size limit of the AI
-- context length**". This file governs those three things: **which**, **how many**, **how big**.
--
-- # All three are **verifiable**, so the rules are fixed
--
-- | Question | Answer | Why |
-- |---|---|---|
-- | Who owns the scope | **The conversation** (`chat.scope`) | The user said "you can create multiple conversations", and "let the AI look at this one" is an intent within that turn. If it were global, switching to another conversation would leave that reference in place, invisible and unexpected to the user |
-- | Max count | **5** (`MAX_FILES`) | A number the user fixed |
-- | How size is measured | **Character count**, total `scope_chars` (default 20000, configurable in settings) | ⚠️ **Not tokens**. Counting tokens requires a model-specific tokenizer table—hundreds of KB of data that must track model generations, and this plugin doesn't even bundle JSON. Character count is a **rough but universally computable** measure; the panel hint is worded the same way and doesn't pretend to be tokens |
--
-- ⚠️ "size limit is the AI context length" is **not implemented literally**: the plugin knows its endpoint
-- and model name, but **not the context window of that model** (varies by provider, changes with versions,
-- no lookup table exists). So it becomes **a user-supplied number**—too small wastes capacity, too large gets rejected
-- by the server (a 400 with the reason in the body, visible to the user). This is a **deliberate trade-off**, recorded in `docs/07`.
--
-- # Where files are found
--
-- `nota.fs.list(".")`: the level directly under the **workspace root**, only `.md`, sorted by name.
-- ⚠️ **No recursion**: `nota.fs.list` means "one level", and "recursively scan the workspace" is a different matter
-- (tens of thousands of syscalls in a large repo; the plugin has no reason to do that just to list files).
-- Handle it when needed; don't silently expand here.
--
-- ⚠️ Variable names are always ASCII (rationale in the `main.lua` file header).

local util = require("util")

local M = {}

-- ── Text ──────────────────────────────────────────────────────────────────
-- Each module has its own `T`, all wired up by `on_load` in `main.lua` (see `util.lua` file header).
local T = function(s) return s end

--- Wire the text getter to the host (called by `on_load` in `main.lua`).
function M.bind_text(f)
  T = f
end

-- ── Parameters ──────────────────────────────────────────────────────────────────

--- Max files attached per conversation. **The number the user sees**, shown on the panel.
M.MAX_FILES = 5

--- Max selectable files drawn on the panel. **Display only**—200 buttons would make the column unusable.
M.SHOW_MAX = 40

-- ── File discovery ────────────────────────────────────────────────────────────────

--- Which files are selectable for this scope.
---
--- Returns `{ "a.md", "b.md" }`, or `nil, 原因` (host gave no `nota.fs`, no sentence root,
--- directory unreadable). ⚠️ **Failure has something to say**, so this differs from `store.load`'s
--- "unreadable means empty": that one is "normally not there yet", this one is "can't do it right now".
---
--- ⚠️ **2026-10-10: the "root" no longer has to be the workspace**. The user reported "**can't find workspace**"
--- (with a screenshot: they opened a `.md` directly without "open folder", so this column listed nothing).
--- The host now uses the same fallback as `nota.git`: **workspace root → directory of the active document**
--- (`lua/api/fs.rs::挑根`). So the only remaining case where nothing is listed is **the document has never been saved**
--- —say that plainly; stop telling users to "open folder" (they opened a file).
function M.available(nota)
  if not (nota.fs and nota.fs.list) then
    return nil, T("This host build has no nota.fs, so no files can be listed.")
  end

  local ok, names = pcall(function()
    return nota.fs.list(".")
  end)
  if not ok then
    return nil, T("This document has never been saved, so the folder next to it cannot be listed. Save it once, or open a folder first.")
  end
  if type(names) ~= "table" then
    return {}
  end

  local out = {}
  for _, name in ipairs(names) do
    -- ⚠️ Only lowercase `.md` is recognized: `.MD` sorts elsewhere in the same directory, and suffix-based
    -- selection would add another place to keep in sync. Revisit when `.MD` actually comes up (i.e. a user asks).
    if type(name) == "string" and string.sub(name, -3) == ".md" and #out < M.SHOW_MAX then
      out[#out + 1] = name
    end
  end
  return out
end

--- Whether this name is attached in this conversation.
function M.has(c, path)
  for _, p in ipairs(c.scope or {}) do
    if p == path then
      return true
    end
  end
  return false
end

--- Attach / detach. Returns `true` if attached, `false` if detached, `nil, 原因` on failure.
---
--- ⚠️ The limit is enforced **here**, not in the UI: commands can be invoked from menus or other plugins,
--- so merely graying out the button would still let a 6th file in via another path.
function M.toggle(nota, c, path)
  if type(path) ~= "string" or path == "" then
    return nil, T("No file was named.")
  end
  c.scope = c.scope or {}

  for i, p in ipairs(c.scope) do
    if p == path then
      table.remove(c.scope, i)
      return false
    end
  end

  if #c.scope >= M.MAX_FILES then
    return nil, T("At most %d files can be readable in one chat; unselect one first.", M.MAX_FILES)
  end
  c.scope[#c.scope + 1] = path
  return true
end

--- budget: total **characters** the reference files may occupy this turn.
function M.budget(nota)
  local raw = util.read_setting(nota, util.KEY_SCOPE, util.DEFAULT_SCOPE)
  local n = tonumber(raw)
  -- ⚠️ A non-numeric value (`"20k"`) falls back to the default: **no error**. That's "can't be bothered to compute",
  -- not "I want an empty scope"—an error would block what the user intended to do.
  if not n or n < 0 then
    n = tonumber(util.DEFAULT_SCOPE)
  end
  return math.floor(n)
end

-- ── Assembling into the system message ──────────────────────────────────────────

--- The body of this turn's reference files plus an account of "who got truncated".
---
--- Returns `text` (the assembled block, **empty string when no files attached**), `used` (characters used),
--- `notes` (a string array: unreadable, truncated, and dropped due to exhausted budget).
function M.render(nota, c)
  local picked = c.scope or {}
  if #picked == 0 then
    return "", 0, {}
  end

  local budget = M.budget(nota)
  local left = budget
  local used = 0
  local notes = {}
  local parts = {}

  for _, path in ipairs(picked) do
    if left <= 0 then
      notes[#notes + 1] = T("%s was not sent: the size budget (%d characters) is used up.", path, budget)
    else
      local ok, body = pcall(function()
        return nota.fs.read(path)
      end)
      if not ok or type(body) ~= "string" then
        notes[#notes + 1] = T("%s could not be read (it may have been moved or deleted).", path)
      else
        local whole = util.len(body)
        local take = body
        if whole > left then
          take = util.cut(body, left)
          notes[#notes + 1] = T("%s was cut short: it has %d characters and only %d were left in the budget.", path, whole, left)
        end
        parts[#parts + 1] = "──── " .. path .. " ────\n" .. take
        used = used + util.len(take)
        left = left - util.len(take)
      end
    end
  end

  if #parts == 0 then
    return "", 0, notes
  end
  return table.concat(parts, "\n\n"), used, notes
end

return M
