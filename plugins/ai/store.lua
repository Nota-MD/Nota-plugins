-- Conversation **persistence**: a custom line format with encode/decode (`docs/07` item 57).
--
-- Previously conversations lived only in memory (`chat.lua`'s `chats`), lost on app close. This persists them.
--
-- # Where: `nota.data` (**not** `nota.settings`)
--
-- Item 57 originally said "use the plugin's own settings section". That was written 2026-09-25, and **two days later
-- (2026-09-27) the host added `nota.data`**: `~/.local/share/nota/plugin-data/<id>/`
-- The following are **text files belonging to this plugin**, written atomically, capped at 1 MiB.
--
-- The `data.rs` file header fixes the division of labor between the two, and its example is **exactly this case**:
--
-- > `nota.settings` that's for **settings**... the storable types are deliberately small — text, numbers, booleans.
-- > But a writing record is naturally a **sequence** of records; using a settings file as a database turns it into an
-- > untyped blob with no schema.
--
-- A chat log is exactly "a sequence of records", so the location changes to `nota.data`. **Two headaches avoided**:
-- No need to stuff JSON into a TOML string (three layers of escaping for newlines, quotes, control chars),
-- and the file users hand-edit for keys won't gain a big unreadable blob.
--
-- ⚠️ This is a **deliberate deviation**, recorded on the item 57 line in `docs/07`.
--
-- # Format
--
-- ```text
-- nota-ai-chats/1
-- chat <id> <open> <title>
-- msg <role> <body>
-- chat 2 1 another conversation
-- msg user help me polish this
-- ```
--
-- One record per line, fields space-separated (**body is always the last field**, so spaces inside it
-- don't matter). Newlines / carriage returns / backslashes in the body are encoded first, see `enc` / `dec`.
--
-- ⚠️ **The first line is the version number**, and **if unrecognized the whole file is discarded** (the rule in `load`). Rationale:
-- the format will change, and "half-understanding it on read" is far worse than "can't read it" — the latter is visible to the user
-- (conversations gone, they know something broke), the former puts a garbled record in front of them.
-- This matches the host's "unrecognized means empty" convention (the `api` rule in `plugin.toml`).
--
-- # ⚠️ Not persisted: pending changes (`patch`)
--
-- It's temporary state **awaiting user approval**, and its `-` lines must match the **current** document
-- verbatim. Persist it, redraw it next launch, and the change likely no longer matches the document,
-- and "apply" just reports "not found". Not worth keeping.
--
-- ⚠️ Variable names are always ASCII (rationale in the `main.lua` file header).

local util = require("util")

local M = {}

-- ── Text ──────────────────────────────────────────────────────────────────
-- Each module has its own `T`, all wired up by `main.lua`'s `on_load` (see `util.lua` file header).
local T = function(s) return s end

--- Wire the text getter to the host (called by `main.lua`'s `on_load`).
function M.bind_text(f)
  T = f
end

-- ── Parameters ──────────────────────────────────────────────────────────────────

--- Persistence file name (`nota.data` naming rules: ASCII, no separators).
local FILE = "chats.txt"

--- Format version. **It's the first line**; change the format, change this.
local VERSION = "nota-ai-chats/1"

--- Max messages stored per conversation (oldest dropped first).
---
--- ⚠️ The cap exists because of `nota.data`'s 1 MiB: chat logs grow, and exceeding it makes that
--- write **fail entirely** (host errors), i.e. "the more you chat the less it saves". Keeping it under a safe
--- count and dropping oldest on overflow — the panel only shows the latest 8 anyway.
M.MSGS_MAX = 200

-- ── Encoding ──────────────────────────────────────────────────────────────────
--
-- Bodies may contain newlines, and **one line is one record**, so newlines must be encoded.
-- Backslash is encoded **first** (otherwise the backslash produced by the next step gets encoded again),
-- decoding is a **single pass** (can't do three `gsub`: sequences like `\\n` get misread by a later pass).

--- Encode to one line: backslash → `\\`, newline → `\n`, carriage return → `\r`.
function M.enc(s)
  s = string.gsub(s, "\\", "\\\\")
  s = string.gsub(s, "\n", "\\n")
  s = string.gsub(s, "\r", "\\r")
  return s
end

--- Inverse of `enc`. Unrecognized escapes (`\q`) are kept as-is — dropping the backslash makes it unrecoverable.
function M.dec(s)
  return (string.gsub(s, "\\(.)", function(c)
    if c == "n" then
      return "\n"
    elseif c == "r" then
      return "\r"
    elseif c == "\\" then
      return "\\"
    end
    return "\\" .. c
  end))
end

-- ── Persistence format ──────────────────────────────────────────────────────────────

--- Encode a list of conversations into the full text to write to the file.
---
--- ⚠️ Takes a **list of tables** (`{id, open, title, msgs}`), not the state table in `chat.lua`
--- itself — this module doesn't know about "which is current"; it only moves strings
--- (dependency direction in `util.lua` file header).
function M.encode(chats)
  local lines = { VERSION }
  for _, c in ipairs(chats) do
    lines[#lines + 1] = string.format("chat %d %d %s", c.id, c.open and 1 or 0, M.enc(c.title))
    local from = math.max(1, #c.msgs - M.MSGS_MAX + 1)
    for i = from, #c.msgs do
      local m = c.msgs[i]
      lines[#lines + 1] = string.format("msg %s %s", m.role, M.enc(m.text))
    end
  end
  -- ⚠️ Append a trailing newline: without it the last line looks identical to "file truncated".
  return table.concat(lines, "\n") .. "\n"
end

--- Inverse: text → `{ {id, open, title, msgs}, … }`.
---
--- Return an **empty list** if unparseable (caller decides "no conversations" vs "use defaults"),
--- also empty list on version mismatch (rationale in file header).
function M.decode(text)
  local chats = {}
  local cur = nil
  local first = true

  -- ⚠️ Line-by-line **approach**: prepend a newline, then match with "non-greedy + newline".
  -- Writing `gmatch("([^\n]*)\n?")` also works, but that pattern **can match the empty string** —
  -- it only avoids looping thanks to `gmatch`'s concession on empty matches; readers have to think to be sure it won't hang.
  for line in (text .. "\n"):gmatch("(.-)\n") do
    if first then
      if line ~= VERSION then
        return {}
      end
      first = false
    elseif line ~= "" then
      local id, open, title = string.match(line, "^chat (%d+) (%d+) (.*)$")
      if id then
        cur = { id = tonumber(id), open = (open == "1"), title = M.dec(title), msgs = {} }
        chats[#chats + 1] = cur
      else
        local role, body = string.match(line, "^msg (%a+) (.*)$")
        -- ⚠️ A `msg` without `cur` is **dropped**: it's half a corrupt file, and forcing it into the previous conversation
        -- would show the user a conversation that doesn't belong there.
        if role and cur then
          cur.msgs[#cur.msgs + 1] = { role = role, text = M.dec(body) }
        end
      end
    end
  end

  return chats
end

-- ── Read/write ──────────────────────────────────────────────────────────────────

--- Bytes `nota.data` can write at once (`lua/api/data.rs::上限字节`).
---
--- ⚠️ **Don't copy the constant name as Chinese**: this is Lua, identifiers are ASCII-only (the `main.lua` file header rule).
--- The `上限字节` above is the **Rust-side** name; here it's only in a comment as a pointer.
---
--- ⚠️ Copying it into the plugin is **unavoidable**: exceeding it makes that write **fail entirely**, and "reading an over-limit file
--- next session" is worse — `nota.data.read` also rejects it, so the whole log can't be read back,
--- and the user sees **all conversations gone overnight**. So this copy is for **pre-computing**,
--- not post-hoc recovery. If the host changes the number, change it here too (noted in `docs/07` item 57).
local LIMIT_BYTES = 1024 * 1024

--- Write this list of conversations to the plugin's own file.
---
--- Returns `true`, or `true, 丢掉了几个`, or `nil, 原因`.
---
--- # ⚠️ On overflow it **mutates the passed-in table** (dropping oldest conversations first)
---
--- See `上限字节`: over-limit write is **total failure**, over-limit read is **total unreadability**. Neither is acceptable,
--- so measure first; on overflow drop the oldest conversation entirely and re-measure — **keep the recent,
--- drop the distant**, and report the count to the caller to inform the user.
---
--- ⚠️ Drop from **the table itself**, not a copy: with a copy, the segments kept in memory
--- would reappear and be dropped again next save, and the caller's `cur` (current index) would drift
--- on every save. **One source of truth**; the caller shifts `cur` by the returned count.
---
--- ⚠️ Why not drop "oldest message per conversation": that fragments every conversation, and when the user
--- looks back they **can't tell "this was always short" from "it was trimmed"**. Dropping whole conversations,
--- the user sees "the earliest ones are gone" — understandable and actionable.
---
--- ⚠️ Keep at least one conversation: with none left, the user sees "no conversations" next launch,
--- which isn't a reasonable consequence of "can't save". The remaining one may itself exceed the limit — let it,
--- the host errors, the caller reports it, and the user can delete messages themselves (it's their log).
---
--- ⚠️ **Don't throw**: the call site is "save on every state change"; a write failure crashing the whole command
--- (user thinks "I clicked and nothing happened") is worse than "couldn't save". The failure leaves a line
--- on the panel, see `chat.lua::touch`.
function M.save(nota, chats)
  if not (nota.data and nota.data.write) then
    return nil, T("This host build has no nota.data; chats will not be kept after you quit.")
  end

  local dropped = 0
  local text = M.encode(chats)
  while #text > LIMIT_BYTES and #chats > 1 do
    table.remove(chats, 1)
    dropped = dropped + 1
    text = M.encode(chats)
  end

  local ok, err = pcall(function()
    nota.data.write(FILE, text)
  end)
  if not ok then
    return nil, util.clean_error(err)
  end
  return true, dropped
end

--- Read back. **Unreadable / unparseable both give an empty list** (not an error): on first use of this plugin
--- the file doesn't exist, and that's not a fault.
---
--- ⚠️ Returns an **empty `{}`**, same value as "read a corrupt file". Indistinguishable on purpose:
--- both cases are handled as "no conversations"; an extra return value would just add a branch at the call site.
function M.load(nota)
  if not (nota.data and nota.data.read) then
    return {}
  end
  local ok, text = pcall(function()
    return nota.data.read(FILE)
  end)
  if not ok or type(text) ~= "string" or text == "" then
    return {}
  end
  return M.decode(text)
end

return M
