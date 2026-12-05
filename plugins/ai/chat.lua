-- The **conversation half** of the AI assistant plugin: conversation state + message assembly + change blocks + a few state-mutating command bodies.
--
-- 2026-09-29 split out from `main.lua` by function (that file was 997 lines at the time). The split line is
-- "**the half that touches the network and documents**" — this file contains everything that "needs to run":
--
-- - **Conversation state**: three ledgers `chats` / `cur` / `next_id`;
-- - **Message assembly**: combine the current document, reference files, and the last `HISTORY_MAX` turns into one message table;
-- - **Change blocks**: the `nota-diff` block the model appends at the end; both parsing and applying call the host's `nota.diff`;
-- - **Several state-changing command bodies** (new / switch / close / delete / apply / discard) — ⚠️ **they follow
-- the state**, and do not stay in `main.lua`: those functions read and write `chats` and `cur` every time, and reaching across
-- a file only means the two places must always be changed together (same as the `plugins/git/diff.lua` item `show_diff`
-- reason). Only the `nota.command.register(...)` forwarding line remains in `main.lua`.
--
-- | File | Responsibility |
-- |---|---|
-- | `util.lua` | Shared vocabulary: setting keys, and the small utilities `read_setting` / `cut` / `len` |
-- | `request.lua` | **Send one request**: build spec, whole/streaming paths, parse response |
-- | **This file** `chat.lua` | Conversation (state + message building + change blocks + state-changing commands) |
-- | `store.lua` | Conversation persistence (custom line format in `nota.data`) |
-- | `scope.lua` | "AI-readable file" |
-- | `panel.lua` | Render conversation as right sidebar content blocks (**read-only**) |
-- | `main.lua` | Plugin shell: `on_load` / command registration / menu and panel declarations |
--
-- ⚠️ **The HTTP-sending section moved to `request.lua` on 2026-10-04**: this file was 977 lines then,
-- only 23 lines from the hard limit of 1000 (the 300–800 rule in `docs/09` §4). The split line was "**does it
-- send HTTP**", not "cut in half"—`request.lua` stands on its own ("how to talk to an
-- OpenAI-compatible API"), and the remaining half of this file also stands on its own ("what's in a conversation").
-- ⚠️ **Dependency direction: `chat` → `request` → `util`**, no reverse edges (`request` doesn't know
-- "conversation"; it takes a message list and returns an answer).
--
-- ⚠️ `T` also needs `bind_text` (the line in `main.lua`'s `on_load`); rationale in the `util.lua` file header.
-- ⚠️ Variable names are always ASCII (rationale in the `main.lua` file header).
--
-- # ⚠️ 2026-10-04 (items 57 / 61): conversations are split into **open** and **closed**
--
-- The user's 2026-09-25 wording includes "**closing a conversation automatically releases its context**". "Close" and
-- "delete" are **two different things**: close means "remove from context, can be reopened"; delete means "discard the record".
-- Previously there was only delete (`drop_chat`), and when only one remained it silently degraded to "clear" — two things sharing one button.
--
-- Now each conversation has a `open`. **Open** ones go into the "workspace": can be switched to, can be spoken to;
-- **closed** ones stay only in the list, and one click reopens them.
--
-- ⚠️ **Where the criterion lives** (this is the only verifiable reading of "release context"):
-- `build_messages` reads only `M.current()`, and `M.current()` **returns only one
-- `open = true` conversation** (returns `nil` if none found). So "the closed one no longer enters context"
-- is not a wish, it is this invariant: **a closed conversation can never be assembled into any request**.
--
-- ⚠️ Having none open is a **legal state** (the user can close them all): then the panel shows
-- "no open conversations" and the input box is not drawn. `M.current()` may therefore return `nil` —
-- every place that uses it must check first.

local util = require("util")
local store = require("store")
local scope = require("scope")
local request = require("request")
local prompt = require("prompt")

local M = {}

-- ── Copy ──────────────────────────────────────────────────────────────────
-- Each module has its own `T`, all wired up by `main.lua`'s `on_load` (see the `util.lua` file header).
local T = function(s) return s end

--- Wire the copy retriever into the host (called by `main.lua`'s `on_load`).
function M.bind_text(f)
  T = f
end

-- ── Limits ──────────────────────────────────────────────────────────────────
--
-- ⚠️ Each one is **so that this column stays readable**: the right sidebar is only 260px wide, and conversations grow,
-- without limits one screen would be all chat logs from a month ago.
-- (The other two limits are for the drawing panel, in `panel.lua`; the one for files is in `scope.lua`.)

--- Maximum number of conversations kept at once.
---
--- ⚠️ Since 2026-10-04 this number **also governs persistence**: 20 conversations × at most 100 messages each
--- (`store.MSGS_MAX`) is the theoretical cap of that file, and it must stay within a safe bound —
--- See the "drop oldest conversation when out of space" part in `touch`.
local MAX_CHATS = 20

--- Max rounds of history sent to the model (`user`/`assistant` each count as one).
--- Without a cap, long chats resend the entire history on every request.
local HISTORY_MAX = 40

-- ── Presets ──────────────────────────────────────────────────────────────────
--
-- ⚠️ **Order is hardcoded in one array**; do not iterate the table below with `pairs` — `pairs` order
-- is not guaranteed, and the button row would reshuffle on every reopen (silently — just "jumpy buttons").
local PRESET_ORDER = { "polish", "summarize", "continue_writing", "translate_en", "translate_zh" }

-- Each entry is **the sentence the user would say**: it appears in the conversation as a user message,
-- so it must not be written as "a command to the model" (users would see half-sentences like "Please output only the translation:").
local PRESETS = {
  polish = {
    label = "Polish",
    ask = "Polish the current document while preserving its meaning and tone. Put changes in a change block at the end.",
  },
  summarize = {
    label = "Summarize",
    ask = "Summarize the current document in bullet points. Reply only; do not modify the document.",
  },
  continue_writing = {
    label = "Continue writing",
    ask = "Continue writing from the current document and keep the same style. Append new content as a change block containing only `+` lines.",
  },
  translate_en = {
    label = "Translate to English",
    ask = "Translate the entire current document into English. Put the full replacement in a change block at the end.",
  },
  translate_zh = {
    label = "Translate to Chinese",
    ask = "Translate the entire current document into Chinese. Put the full replacement in a change block at the end.",
  },
}

--- Preset **order** (both `panel.lua` and `main.lua` draw/register in this order).
--- ⚠️ This returns the array itself, **do not modify it** — the reason order is hardcoded is in the comment above.
function M.preset_order()
  return PRESET_ORDER
end

--- Get a preset (`nil` = no such id).
function M.preset(id)
  return PRESETS[id]
end

-- ── Change blocks: delegated to host ─────────────────────────────────────
--
-- Parsing and applying "append a diff at the end" **both live in the host's `nota.diff`**
-- (`src-tauri/src/lua/api/diff.rs`); this file only calls it. Why not in the plugin:
--
-- 1. The format **is not AI-specific** — rendering of the `kind = "diff"` block in the UI already lives in
-- the host (`src/ui/panel-nodes.ts` whitelist); keeping the format definition in the host prevents drift;
-- 2. It is the only thing that can **corrupt user documents**, so it must be pinned down by unit tests. One
-- `#[test]` on the Rust side suffices; in Lua you'd have to build a host environment first;
-- 3. This file must stay under the 1000-line limit (`docs/09` §4); moving these 200 lines out is **splitting by responsibility**
-- — plugin handles conversation, host handles format — not padding line counts.
--
-- ⚠️ Contract (change one, change three): the fence and rules are in `lua/api/diff.rs`
-- + the system prompt in `prompt.lua` and `docs/13-lua-api.md` section 11.

--- Split a reply: returns `{ text = 正文, hunks = {...}, bad = 坏行数 }`.
--- When there are no change blocks, `hunks` is an empty table (**not `nil`**: callers need no special case).
function M.parse(nota, text)
  return nota.diff.parse(text)
end

--- Apply changes: new full text on success, `nil, 原因` on failure (**on failure the document must not change at all**).
function M.apply(nota, doc, hunks)
  return nota.diff.apply(doc, hunks)
end
-- ── Conversations ──────────────────────────────────────────────────────────────────

--- All conversations.
local chats = {}

--- Current index (1-based). ⚠️ May point to a **closed** conversation; `M.current()` skips away on its own.
local cur = 1

--- Next conversation number. Use **number** not index as identity: deleting a conversation shifts all indices,
--- and the "switch to this conversation" button stores the number (`args.id`). After saving, numbers
--- must keep increasing, so `M.load` bumps `next_id` to "max loaded number + 1".
local next_id = 1

--- What a new conversation looks like (shared by all three "new" paths, so no field is missed).
--- ⚠️ `scope` starts as an **empty table** (no files attached), not `nil` — if the `scope.has` sites
--- each had to call `or {}`, one would eventually be missed.
local function fresh(id)
  return { id = id, open = true, title = "New chat", msgs = {}, patch = nil, scope = {}, expanded = {} }
end

--- Start with one empty conversation (otherwise the panel opens with "no conversations" and the user must click first to talk).
local function reset_chat()
  chats = { fresh(next_id) }
  next_id = next_id + 1
  cur = 1
end

reset_chat()

--- Number of conversations (used by `panel.lua` to draw the list).
function M.count()
  return #chats
end

--- The Nth conversation (used by `panel.lua` to draw the list; out of range returns `nil`).
function M.at(i)
  return chats[i]
end

--- Current index (used by `panel.lua` to draw the list).
function M.cur_index()
  return cur
end

--- The current conversation. **Only returns one that is `open`**; returns `nil` when none is open.
---
--- ⚠️ This invariant is the **entire criterion** for item 61 (b) "closing a conversation auto-releases context":
--- message assembly only recognizes `M.current()`, so closed conversations can never enter context.
function M.current()
  if cur >= 1 and cur <= #chats and chats[cur].open then
    return chats[cur]
  end
  -- `cur` points wrong (just closed/deleted it, or after hot reload): find the first open one.
  for i, c in ipairs(chats) do
    if c.open then
      cur = i
      return c
    end
  end
  return nil
end

--- How many are open (used by the "no open conversations" message in the panel).
function M.open_count()
  local n = 0
  for _, c in ipairs(chats) do
    if c.open then
      n = n + 1
    end
  end
  return n
end

--- Find conversation index by number. Returns `nil` if not found.
local function find_chat(id)
  for i, c in ipairs(chats) do
    if c.id == id then
      return i
    end
  end
  return nil
end

--- Whether anything has been said in this conversation. **Call before push** — decides whether to use the first message as title.
local function chat_is_fresh(chat)
  for _, m in ipairs(chat.msgs) do
    if m.role == "user" then
      return false
    end
  end
  return true
end

--- Use a message as title: truncate, strip newlines (title is only drawn in a button).
---
--- ⚠️ **Do not** use `util.cut()` here. It appends an ellipsis after truncation, but the real reason is
--- length: the title is only drawn in a button, a dozen characters suffice; "what was actually said" belongs in the body.
--- The title adds its own ellipsis, and the title **does not count toward any budget**.
local function title_from(text)
  local one = (string.gsub(text, "%s+", " "))
  local n = utf8.len(one)
  if n and n > 14 then
    return string.sub(one, 1, utf8.offset(one, 15) - 1) .. "…"
  end
  return one
end
--- Put the "after" version of the change to apply **directly in the body text**.
---
--- ⚠️ This is the **entire target text** requested by `nota.ui.review_diff`, not a patch, not a hunk.
--- How to apply the patch is handled here (`M.apply`); the host and editor only recognize "what the whole thing should look like".
--- This one representation—more representations mean more places that can drift out of alignment (reasoning in
--- `src-tauri/src/lua/api/ui.rs::预览改动表`).
---
--- ⚠️ **Follows the same `M.apply` as `apply_patch`**: what is seen in the preview and what is actually written
--- must be the same. If it is computed separately here, and the two differ, the user will see "the preview looks one way,
--- but after applying it looks another way"—and that is the hardest kind of bad to explain among all preview features.
---
--- Returning `nil, 原因` means this patch cannot be produced (same criteria as `apply_patch`).
function M.patched_text(nota)
  local chat = M.current()
  if not chat then
    return nil, T("No chat is open")
  end
  if not chat.patch then
    return nil, T("There are no changes waiting to be applied")
  end
  local doc = nota.document.get_text() or ""
  return M.apply(nota, doc, chat.patch.hunks)
end
-- ── Persistence ──────────────────────────────────────────────────────────────────
--
-- Format, encoding, reading and writing are all in `store.lua`; here only **when to save**.

--- Save once.
---
--- ⚠️ **Save after every state change**; there is no "save everything before exit" step: the app may be `kill`,
--- may crash, and the "save before exit" path runs in neither case. The cost is a few KB write to disk,
--- on a path only taken when the user clicks a button, that is not a problem.
---
--- ⚠️ When it cannot be saved, **drop starting from the oldest conversation** (`store.save` does this), and say so.
--- Otherwise the user will only see "the old conversations mysteriously disappeared".
local function touch(nota)
  local ok, extra = store.save(nota, chats)
  if not ok then
    nota.ui.notify(T("These chats could not be saved: %s", tostring(extra)), "warn")
  elseif extra and extra > 0 then
    -- ⚠️ `store.save` **deletes the oldest ones in place from `chats`** (reasoning there),
    -- so `cur` must shift left by the same amount—otherwise the user will mysteriously switch to another conversation.
    cur = math.max(1, cur - extra)
    M.current()
    nota.ui.notify(T("The saved chat file hit its 1 MiB limit, so %d of the oldest chats were dropped.", extra), "warn")
  end
  nota.ui.refresh()
end

--- Read the saved conversations in (called in `on_load` of `main.lua`, **after `bind_text`**).
---
--- File missing / unreadable → keep the single empty conversation from startup. **Do not report an error**: on first use of this plugin
--- that file does not exist yet, and that is not a failure.
function M.load(nota)
  local saved = store.load(nota)
  if #saved == 0 then
    return
  end
  chats = saved
  for _, c in ipairs(chats) do
    c.patch = nil
    c.scope = c.scope or {}
    c.expanded = {}
    if c.id >= next_id then
      next_id = c.id + 1
    end
  end
  cur = 1
  M.current()
end

--- Assemble the complete message list to send to the model for this turn, plus a string of "what happened to the reference materials" notes.
---
--- The current document enters the system message and is rebuilt every turn.
--- The two roles `error` / `note` are **not sent to the model**: they are narration for the user.
---
--- Return two values: `messages`, `notes` (files that could not be read / were truncated / ran out of budget,
--- turned into a narration line for the user by `M.send`).
local function build_messages(nota, chat)
  local sys = prompt.system(nota)

  -- Reference files (item 61 (c)): this section exists only when attached.
  local refs, _, notes = scope.render(nota, chat)
  sys = prompt.add_references(sys, refs)

  -- This system message is mandatory and independent from user presets.
  local messages = { { role = "system", content = sys } }

  -- Only include the most recent HISTORY_MAX entries: over a long chat, sending everything means resending a month-old record every turn.
  local start_i = math.max(1, #chat.msgs - HISTORY_MAX + 1)
  for i = start_i, #chat.msgs do
    local m = chat.msgs[i]
    if m.role == "user" or m.role == "assistant" then
      messages[#messages + 1] = {
        role = m.role,
        content = prompt.history(m.context) .. m.text,
      }
    end
  end

  return messages, notes
end

--- Say something → wait for the answer → put it into the conversation. **All network paths are collected in this one function**.
--- Send one turn.
---
--- ⚠️ `再问一次` (added 2026-10-10): `true` = **no longer append a user message to the conversation**—
--- that sentence on this path is already in there (this is where "retry" goes after discarding the previous answer).
--- Add it rather than copy one in `retry`: every line of this section is "what should happen after one turn is done"
--- (assemble messages, persist, stream, leave a trace on failure); a second copy will definitely drift somewhere.
function M.send(nota, chat, text, again)
  if not chat then
    return { ok = false, error = T("No chat is open. Press “New chat” first.") }
  end

  local fresh = chat_is_fresh(chat)
  local turn_context = prompt.document(nota)
  if not again then
    chat.msgs[#chat.msgs + 1] = { role = "user", text = text, context = turn_context }
    if fresh then
      chat.title = title_from(text)
    end
  end

  local messages, notes = build_messages(nota, chat)
  -- ⚠️ When the reference materials have a problem (a file cannot be read, is truncated), **leave a narration line in the conversation**:
  -- otherwise, if the model answers wrong, the user will just think "it is dumb", while the real reason is that their file
  -- was never sent at all.
  for _, n in ipairs(notes) do
    chat.msgs[#chat.msgs + 1] = { role = "note", text = n }
  end
  -- ⚠️ Persist before asking too: the answer takes seconds to tens of seconds; if the app crashes in between,
  -- the user can at least still see what they asked.
  touch(nota)

  -- Which route to take is decided by `request.ask` (if streaming is on, use streaming; see the table there).
  --
  -- ⚠️ `pushed` records "**I really pushed text to the panel**": at the end, call `stream("")`
  -- to remove that temporary text, but for turns that did not push (streaming off, or the other side does not support streaming)
  -- there is no need to bother the frontend.
  local pushed = false
  local r = request.ask(nota, messages, function(text)
    pushed = true
    -- ⚠️ What is pushed is "the full text up to this moment", and it **is push, not pull**—while this command runs,
    -- the host holds the `plugins` lock, and `nota.ui.refresh()` cannot return in between. See
    -- the table at the top of `request.lua::stream_request`.
    nota.ui.stream(text)
  end)

  if pushed and not r.ok then
    -- On success, keep the live preview until refreshed panel content replaces
    -- it. Clearing first creates a visible blank frame.
    nota.ui.stream("")
  end

  if not r.ok then
    -- ⚠️ When a streaming answer breaks midway, the half received **stays in the conversation**, plus an error note.
    -- Otherwise, the user just watched the text appear character by character, and then it all disappears—that is more
    -- likely to make them think they broke something than an error at the start.
    if type(r.partial) == "string" and r.partial ~= "" then
      chat.msgs[#chat.msgs + 1] = {
        role = "assistant",
        text = r.partial,
        context = prompt.document(nota),
      }
    end
    -- ⚠️ Failures also **stay in the conversation** (with a separate role): the user can see what they said,
    -- and at which step it failed, rather than "the panel flashed and what I said is gone too".
    chat.msgs[#chat.msgs + 1] = { role = "error", text = r.error }
    touch(nota)
    nota.ui.notify(r.error, "error")
    return { ok = false, error = r.error }
  end

  chat.msgs[#chat.msgs + 1] = {
    role = "assistant",
    text = r.text,
    context = prompt.document(nota),
  }

  local p = M.parse(nota, r.text)
  if #p.hunks > 0 then
    chat.patch = { hunks = p.hunks, bad = p.bad }
    nota.ui.notify(T("The AI's reply contains changes; they are written to the document only after you confirm."), "info")
  else
    -- ⚠️ No change block in the new reply → **the previous one is invalidated**. If kept, after the user chats a few more turns
    -- and clicks "Apply changes", it applies the already-outdated change from several turns ago.
    chat.patch = nil
  end

  touch(nota)
  return { ok = true, text = r.text }
end

--- Run a preset: that is, send the prepared sentence as a user message.
---
--- "Ask again" (`retry_last`, added 2026-10-10): discard the **last answer**, take the previous
--- user message and resend it.
---
--- ⚠️ Same thing as `onRetryMessage` in Markra (in the source the user named as reference,
--- every AI answer has a retry button underneath). Why it is needed: the model occasionally answers wrong, breaks midway,
--- or the user just wants to see a different phrasing—without this button, the user has to type that sentence again,
--- and that also adds another user message (two identical sentences lying in the context).
---
--- ⚠️ The criterion is "**the last one is `assistant`**": no retry when the end is an error note (that error
--- says "not sent", retrying will most likely give the same result; what the user should do is change settings,
--- or rephrase the sentence and send again); also not while the answer is unfinished (the panel greys it out per `busy`).
function M.retry_last(nota)
  local c = M.current()
  if not c then
    return { ok = false, error = T("No chat is open. Press “New chat” first.") }
  end

  local last_user = nil
  for i = #c.msgs, 1, -1 do
    if c.msgs[i].role == "user" then
      last_user = i
      break
    end
  end
  if not last_user then
    return { ok = false, error = T("There is nothing to ask again yet") }
  end

  -- Discard everything **after** that user message (the previous answer, error notes, narration).
  -- ⚠️ The pending change is also invalidated: it most likely came from this answer,
  -- and after retry there will be a new one (same as "invalidate the old one if the new reply has no change block" in `M.send`).
  for i = #c.msgs, last_user + 1, -1 do
    table.remove(c.msgs, i)
  end
  c.patch = nil
  c.expanded = {}

  local text = c.msgs[last_user].text
  return M.send(nota, c, text, true)
end

--- Run a preset: that is, send the prepared sentence as a user message.
function M.run_preset(nota, id)
  local p = PRESETS[id]
  if not p then
    return { ok = false, error = T("Unknown preset: %s", tostring(id)) }
  end
  local r = M.send(nota, M.current(), T(p.ask))
  -- When entering from the menu, the user may not be looking at the right panel; say something to direct them there.
  if r.ok then
    -- ⚠️ The preset name must be **translated at call time**: `PRESETS` is a module-level constant, and at evaluation time `T` has not yet connected to the host.
    nota.ui.notify(T("The answer to “%s” is in the AI panel on the right.", T(p.label)), "success")
  end
  return r
end

--- Open a new conversation and switch to it.
function M.new_chat(nota)
  if #chats >= MAX_CHATS then
    local msg = T("At most %d chats can be kept at once; delete a few first.", MAX_CHATS)
    nota.ui.notify(msg, "warn")
    return { ok = false, error = msg }
  end
  chats[#chats + 1] = fresh(next_id)
  next_id = next_id + 1
  cur = #chats
  touch(nota)
  return { ok = true }
end

--- Switch to a conversation. `args.id` is the number (the one emitted in `panel.lua`).
---
--- ⚠️ Do not switch to a **closed** conversation (that would secretly open it): on the panel, the closed ones
--- show "Open", which goes through `reopen_chat`. Blocking here is to make "open/closed"
--- changeable through only one path.
function M.switch_chat(nota, id)
  local i = id and find_chat(id) or nil
  if not i then
    return { ok = false, error = T("That chat is gone") }
  end
  if not chats[i].open then
    return { ok = false, error = T("That chat is closed. Open it first.") }
  end
  cur = i
  touch(nota)
  return { ok = true }
end

--- **Close** the current conversation: remove it from the context, keep the record, can reopen anytime.
---
--- ⚠️ This is **two different things** from `drop_chat` (item 61 (b)): close is "not chatting about it this time",
--- delete is "this record is not wanted". Previously there was only the latter, and when only one remained it silently degraded to clearing—
--- two meanings sharing one red button.
---
--- ⚠️ **Since 2026-10-10 `args.id` is optional**: after conversations moved into the tabs above, each tab
--- has an X on its right, and that X clicks **that one** (which may or may not be the current one).
--- Without `id` it means "close the current one"—the old usage (menu / the button on the panel) is unchanged.
function M.close_chat(nota, id)
  local i = id and find_chat(id) or nil
  local c = i and chats[i] or M.current()
  if not c then
    return { ok = false, error = T("No chat is open") }
  end
  c.open = false
  -- `cur` may still point to it; `M.current()` will jump to the next open one by itself (nil if none).
  -- ⚠️ This step **must run no matter which one is closed**: the one closed may not be the current one, and "the current one just got closed"
  -- is something only `M.current()` knows how to handle.
  M.current()
  touch(nota)
  nota.ui.notify(T("Closed “%s”. It is out of the context now; open it again whenever you want.", T(c.title)), "info")
  return { ok = true }
end

--- Reopen a closed conversation and switch to it.
function M.reopen_chat(nota, id)
  local i = id and find_chat(id) or nil
  if not i then
    return { ok = false, error = T("That chat is gone") }
  end
  chats[i].open = true
  cur = i
  touch(nota)
  return { ok = true }
end

--- Delete a conversation (if `args.id` is not given, the current one).
---
--- ⚠️ When only one remains, **clear instead of delete**: an interface with no conversations is hard to use (the list is empty,
--- the user has to click "New" first), and in the case of "this is the last record", clearing and deleting
--- are the same thing to the user. ⚠️ When clearing, **reopen it**, otherwise "only one left, and it is closed"
--- becomes an interface with no input box.
function M.drop_chat(nota, id)
  local i = id and find_chat(id) or cur
  if not i or not chats[i] then
    return { ok = false, error = T("That chat is gone") }
  end

  if #chats <= 1 then
    chats[i] = fresh(chats[i].id)
    cur = i
    nota.ui.notify(T("Cleared this chat"), "info")
  else
    table.remove(chats, i)
    if cur > #chats then
      cur = #chats
    end
    M.current()
    nota.ui.notify(T("Deleted this chat"), "info")
  end
  touch(nota)
  return { ok = true }
end

--- Attach / detach an "AI-readable file" (`args.path` is the relative path in the workspace).
function M.toggle_scope(nota, path)
  local c = M.current()
  if not c then
    return { ok = false, error = T("No chat is open") }
  end
  local on, err = scope.toggle(nota, c, path)
  if on == nil then
    nota.ui.notify(err, "warn")
    return { ok = false, error = err }
  end
  touch(nota)
  nota.ui.notify(
    on and T("%s is now readable by the AI in this chat.", path)
      or T("%s is no longer readable by the AI.", path),
    "info"
  )
  return { ok = true }
end

function M.apply_patch(nota)
  local chat = M.current()
  if not chat then
    return { ok = false, error = T("No chat is open") }
  end
  if not chat.patch then
    return { ok = false, error = T("There are no changes waiting to be applied") }
  end

  local doc = nota.document.get_text() or ""
  local new_text, err = M.apply(nota, doc, chat.patch.hunks)
  if not new_text then
    -- **The document is not touched at all** (`apply_patch` does not return a partial result on failure).
    nota.ui.notify(T("The changes could not be applied: %s", err), "error")
    return { ok = false, error = err }
  end

  -- Close the stale overlay before replacing the document. The two events are
  -- ordered, so the editor no longer computes decorations against old text.
  nota.ui.review_diff(nil)
  nota.document.set_text(new_text)
  chat.msgs[#chat.msgs + 1] = { role = "note", text = T("(These changes have been applied.)") }
  chat.patch = nil
  touch(nota)
  nota.ui.notify(T("The changes have been written to the document; Ctrl+Z undoes them"), "success")
  return { ok = true }
end

--- Discard the pending change (**do not touch the document**).
function M.discard_patch(nota)
  local chat = M.current()
  if not chat then
    return { ok = false, error = T("No chat is open") }
  end
  if chat.patch then
    chat.msgs[#chat.msgs + 1] = { role = "note", text = T("(These changes were discarded.)") }
    chat.patch = nil
  end
  -- Same as above: the change is invalidated, and the copy in the editor is put away.
  nota.ui.review_diff(nil)
  touch(nota)
  return { ok = true }
end

--- **Expand / collapse** a message (item 59).
---
--- ⚠️ This is **pure UI state**, so it does not go into `store` (if saved, the next app launch would still have everything expanded,
--- and the message the user expanded at the time has long scrolled off screen). It is also not persisted and not counted in any budget.
function M.toggle_expanded(nota, chat, i)
  if not chat then
    return { ok = false, error = T("No chat is open") }
  end
  local n = tonumber(i)
  if not n or n < 1 or n > #chat.msgs then
    return { ok = false, error = T("That message is gone") }
  end
  chat.expanded = chat.expanded or {}
  if chat.expanded[n] then
    -- On collapse, **delete the key** (`= nil`): leaving a `false` does not affect correctness,
    -- but "which ones were expanded" can never be cleaned up completely.
    chat.expanded[n] = nil
  else
    chat.expanded[n] = true
  end
  nota.ui.refresh()
  return { ok = true }
end

return M
