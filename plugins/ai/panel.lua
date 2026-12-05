-- **Render** the AI assistant column: the conversation tabs at the top, messages, pending changes, the input card,
-- the two secondary toggles, and the "where are the settings" line.
--
-- 2026-09-29: split out of `main.lua` by function (that file was 997 lines at the time). The split line is
-- "**who only reads, who mutates**": **no function in this file mutates state** — from start to finish it does one thing:
-- translate the two ledgers in `chat.lua` / `scope.lua` into a column of content blocks (`kind = "fields"` /
-- `"buttons"` / `"message"` / `"diff"` / `"input"` … see `docs/13` §panel content blocks).
--
-- ⚠️ The only exception: `M.content` can read **the current conversation**, and "which one is current" is
-- `chat.lua`'s ledger. So it only calls the **accessor** functions `chat.current()` / `chat.count()`,
-- and the tables it gets are read-only — the mutating ones (new / switch / close / delete / apply / expand) all live in `chat.lua`.
--
-- | File | Responsibility |
-- |---|---|
-- | `util.lua` | Shared vocabulary: setting keys, the small helpers `read_setting` / `cut` / `len` |
-- | `chat.lua` | Conversations (state + requests + change blocks) |
-- | `store.lua` | Conversation persistence |
-- | `scope.lua` | "Files the AI can read" |
-- | **This file** `panel.lua` | Renders the above as the right sidebar's column of content blocks (**read-only**) |
-- | `main.lua` | Plugin shell: `on_load` / command registration / menu and panel declarations |
--
-- # ⚠️ 2026-10-10: the whole layout was rearranged per the user's "make it more modern"
--
-- The user's words were "**Modify the AI plugin. … make it more modern, like this**" (with a DeepSeek
-- chat screenshot) + "**put API and other settings in a dedicated window**" + "**manage conversations with tabs, at the top**".
-- So this column went from "a column of buttons and lists" to a chat box, ordered (top to bottom):
--
-- 1. **Tabs** (`kind = "tabs"`, one per open conversation, with a trailing "+");
-- 2. Messages (the `kind = "hero"` greeting line when nothing has been said) + pending changes;
-- 3. **Input card** (`kind = "input"`: multiline box + a row of preset buttons + send button);
-- 4. Two **secondary toggles** ("readable files", "closed") — the expanded sections follow them;
-- 5. A final gray line: **"API and model are in Settings"**.
--
-- ⚠️ **The five settings fields moved wholesale to the "Settings → Extensions" window** (2026-10-10):
-- URL / model / key / readable limit / stream while generating are now rendered by the host
-- (`[[settings]]` in the manifest, see the section under `plugin.toml`). They used to be crammed at the bottom of the panel,
-- taking up half the screen, and "fill once, never look again" things shouldn't live permanently in a chat window — which is exactly what the user
-- meant. ⇒ That section (`settings_blocks`) was **deleted entirely** from this file.
--
-- ⚠️ `T` also needs `bind_text` (the line in `main.lua`'s `on_load`); rationale in the `util.lua` file header.
-- ⚠️ Variable names are always ASCII (rationale in the `main.lua` file header).

-- ── This column's own two display toggles ─────────────────────────────────────────────
--
-- The "readable files" and "closed conversations" sections are **collapsed** by default: both are "use once in a while" things,
-- and when expanded each takes half the screen (up to 5 file buttons, possibly more closed conversations), while the chat's
-- main focus should only be "messages + input box".
--
-- ⚠️ **State lives in this module**; `main.lua` only goes through `M.scope_open()` / `M.toggle_scope_open()`
-- for those two read/write pairs — same rule as `diff.lua`'s `show_diff` (`docs/12` §5.9):
-- whoever owns it holds it; don't let "two copies stored" become "press the button, panel doesn't change".
local show_scope = false
local show_closed = false

local util = require("util")
local chat = require("chat")
local scope = require("scope")

local M = {}

-- ── Text ──────────────────────────────────────────────────────────────────
-- Each module has its own `T`, all wired up by `main.lua`'s `on_load` (see the `util.lua` file header).
local T = function(s) return s end

--- Wire the text lookup into the host (called by `main.lua`'s `on_load`).
function M.bind_text(f)
  T = f
end

-- ── Limits ──────────────────────────────────────────────────────────────────
--
-- ⚠️ Every one of these is **so this column stays readable**: the right sidebar is only 260px wide, and conversations grow,
-- so without limits a screen would be nothing but month-old chat logs.
-- (The other two limits follow the conversation, in `chat.lua`; the file one is in `scope.lua`.)

--- Maximum number of recent messages to render in the panel.
local SHOW_MSGS = 8

--- Maximum lines to render per change block. **Render only** — applying uses the full version.
local SHOW_DIFF_LINES = 120

--- Maximum characters to render per message **when collapsed** (item 59).
---
--- ⚠️ These two used to be 15000 / 1000, i.e. "barely folds at all". In a 260px-wide column,
--- 15000 characters is hundreds of lines; one message would push everything else off screen — and what the user actually wants
--- is "glance at what this says". To read closely, click the "expand full text" button right below it.
local PREVIEW_AI = 1500
local PREVIEW_USER = 300

--- Maximum characters of **a single text block** the host renders at once.
---
--- ⚠️ Duplicating this in the plugin is **unavoidable**: both the host and the frontend cap a text at 20000 characters
--- (`lua/api/ui.rs::面板文本上限` / `ui/panel-nodes.ts::消息上限`), and when they
--- exceed it they **silently truncate**, leaving only a `…`. Staying under them means the user sees our own
--- "only rendered up to here" line — which is exactly what item 59 wants: **don't let "can't see it" be silent**.
--- If the host changes the number, change it here too (noted in `docs/07` item 59).
local HOST_TEXT_MAX = 20000

--- The two markers on the "files the AI can read" button row: attached / not attached.
---
--- ⚠️ Written as constants rather than **inline in `label = "✓ " .. p`**: `tools/i18n-check.sh`
--- treats `label = "…"` as a **text key** (that rule is for the `PRESETS` style of
--- "store raw text in the table, `T(...)` only at use time", see its §③). These two markers are symbols,
--- not in the translation table; as literals it would report "two untranslated" every time.
local ON = "✓ "
local OFF = "○ "

-- ── Conversations: tabs at the top ────────────────────────────────────────────────────

--- The closed conversations (index + conversation itself). **Used in two places** (the counts on the two small toggles,
--- and the list when expanded), so count only once.
local function closed_chats()
  local out = {}
  for i = 1, chat.count() do
    local c = chat.at(i)
    if not c.open then
      out[#out + 1] = { c = c, i = i }
    end
  end
  return out
end

--- The tab row at the top: **one tab per open conversation** (item 61 (a), reshaped 2026-10-10).
---
--- ⚠️ The title stores the **raw text** (`chat.lua::fresh`'s "New conversation" is evaluated at module level,
--- when `T` is still a placeholder), so fetch the translation again here.
---
--- ⚠️ A tab is **two actions**: click the label to switch (`switch_chat`), click the small × on the right to close
--- (`close_chat`; since 2026-10-10 it takes `id`, so the one closed isn't necessarily the current one).
--- Closing is **not deleting** (item 61 (b)): a closed one just stops entering context and can be reopened anytime —
--- so the × **isn't drawn red**, and being on every tab it can't cause accidents (the red one only appears
--- after "closed" is expanded).
local function tabs_block()
  local items = {}
  for i = 1, chat.count() do
    local c = chat.at(i)
    if c.open then
      local title = T(c.title)
      items[#items + 1] = {
        label = title,
        active = (i == chat.cur_index()),
        pick = {
          command = "switch_chat",
          args = { id = c.id },
          title = T("Switch to “%s”", title),
        },
        close = {
          command = "close_chat",
          args = { id = c.id },
          title = T("Close “%s” — it leaves the context, and you can open it again", title),
        },
      }
    end
  end
  return {
    kind = "tabs",
    items = items,
    new = { command = "new_chat", title = T("New chat") },
  }
end

--- The closed ones: the list rendered **when that section is expanded** (collapsed by default, see the two toggles above).
local function closed_blocks()
  local closed = closed_chats()
  if #closed == 0 then
    return {}
  end
  local blocks = {
    {
      kind = "text",
      tone = "muted",
      text = T("Closed chats (%d). They are out of the context; open one to talk to it again.", #closed),
    },
  }
  local closed_items = {}
  for _, e in ipairs(closed) do
    local title = T(e.c.title)
    -- ⚠️ The marker goes through the `OFF` constant (rationale above it): a literal like `label = "○ " .. x`
    -- would be treated by `tools/i18n-check.sh` §③ as a **text key**, but it's a symbol and not in the translation table.
    closed_items[#closed_items + 1] = {
      label = OFF .. title,
      command = "reopen_chat",
      args = { id = e.c.id },
    }
  end
  blocks[#blocks + 1] = { kind = "buttons", items = closed_items }

  -- ⚠️ Closed ones must also be **deletable**: open-then-delete is one path, but what the user wants to clear is "I don't want to see it again",
  -- and forcing them to open it first is backwards. So give a separate red row, one per item.
  local drop_items = {}
  for _, e in ipairs(closed) do
    drop_items[#drop_items + 1] = {
      label = T("Delete “%s”", T(e.c.title)),
      command = "del_chat",
      args = { id = e.c.id },
      style = "danger",
    }
  end
  blocks[#blocks + 1] = { kind = "buttons", items = drop_items }
  return blocks
end

-- ── Messages ──────────────────────────────────────────────────────────────────

--- One message + (when long enough) an "expand full text" button.
---
--- Returns a list of blocks: **main block first, button after** — the button grows under this message rather than floating
--- to the end of the column.
local function one_message(nota, c, i, m, is_last)
  local blocks = {}
  local full = m.text
  local is_ai = (m.role == "assistant")

  if is_ai then
    -- ⚠️ Displays the **body with change blocks stripped out**: change blocks are rendered separately as a diff below,
    -- and drawing both would sandwich what the user needs to read.
    local p = chat.parse(nota, full)
    full = p.text
    if full == "" then
      full = T("(This round had only a change block and nothing else.)")
    end
  end

  local chars = util.len(full)
  local shown = (c.expanded or {})[i]

  if m.role == "assistant" then
    local limit = shown and HOST_TEXT_MAX or PREVIEW_AI
    -- ⚠️ `copy = true` (2026-10-10): the host draws a "copy" button under each message.
    -- The plugin has no clipboard API, so this is a **request**, not a command
    -- (see `docs/13`'s `kind = "message"`).
    blocks[#blocks + 1] = { kind = "message", from = "ai", text = util.cut(full, limit), copy = true }
  elseif m.role == "user" then
    local limit = shown and HOST_TEXT_MAX or PREVIEW_USER
    blocks[#blocks + 1] = { kind = "message", from = "user", text = util.cut(full, limit), copy = true }
  elseif m.role == "error" then
    -- A failed round. **Rendered with danger**: it's something the user must act on (bad key,
    -- can't connect), not chat content.
    blocks[#blocks + 1] = { kind = "text", tone = "danger", text = full }
  else
    -- `note` etc.: narration, gray.
    blocks[#blocks + 1] = { kind = "text", tone = "muted", text = full }
  end

  -- Only messages that were actually truncated get the button. ⚠️ **`user` too**: long paragraphs the user typed
  -- get folded just the same, so why shouldn't they expand.
  local preview = is_ai and PREVIEW_AI or PREVIEW_USER
  if is_ai or m.role == "user" then
    if chars > preview then
      blocks[#blocks + 1] = {
        kind = "buttons",
        items = {
          {
            label = shown and T("Collapse") or T("Show all (%d characters)", chars),
            command = "expand_msg",
            args = { i = i },
          },
        },
      }
    end
  end

  -- ⚠️ If it **still doesn't fit** after expanding, say so explicitly. Item 59's "just raising the limit isn't a fix"
  -- means this: no matter how high the limit, it can be insufficient; **being able to see "still not enough"** is the fix.
  if shown and chars > HOST_TEXT_MAX then
    blocks[#blocks + 1] = {
      kind = "text",
      tone = "warn",
      text = T("(This message has %d characters; the panel can draw at most %d of them.)", chars, HOST_TEXT_MAX),
    }
  end

  -- ⚠️ **When the last message is an AI reply**, attach a "retry" button below (added 2026-10-10).
  -- Criteria and rationale in the `chat.lua::retry_last` section: not shown when the end is an error explanation
  -- (retrying gives the same result); while still generating the host grays out the button (`busy`).
  if is_last and m.role == "assistant" then
    blocks[#blocks + 1] = {
      kind = "buttons",
      items = { { label = T("Ask again"), command = "retry_last" } },
    }
  end

  return blocks
end

--- The conversation itself: the most recent messages.
local function messages_blocks(nota, c)
  local blocks = {}
  local msgs = c.msgs

  if #msgs == 0 then
    -- ⚠️ The empty-conversation screen changed 2026-10-10 from `empty` (a small gray line) to `hero`
    -- (a large line + a small line): that's what modern chat boxes draw when nothing has been said,
    -- and that first-glance difference is exactly what the user's "make it more modern" asked for.
    blocks[#blocks + 1] = {
      kind = "hero",
      title = T("Hello — let's chat"),
      subtitle = T("Nothing said yet. Type below, or press a preset."),
    }
    return blocks
  end

  local start_i = math.max(1, #msgs - SHOW_MSGS + 1)
  if start_i > 1 then
    blocks[#blocks + 1] = {
      kind = "text",
      tone = "muted",
      text = T("(Only the latest %d are shown; this chat has %d in total.)", SHOW_MSGS, #msgs),
    }
  end

  for i = start_i, #msgs do
    for _, b in ipairs(one_message(nota, c, i, msgs[i], i == #msgs)) do
      blocks[#blocks + 1] = b
    end
  end

  return blocks
end

-- ── Pending changes ──────────────────────────────────────────────────────────

--- The pending change block. **Rendered only in the right sidebar copy**.
---
--- ⚠️ The "view in editor" button is the only place it's drawn here, so there's no "should we draw it" parameter anymore:
--- the editor-area copy (`review_blocks`) was removed 2026-09-26 — it now draws directly on the body,
--- no need to place a "go to editor" button and click it first.
local function patch_blocks(c)
  local blocks = {}
  local patch = c.patch
  if not patch then
    return blocks
  end

  blocks[#blocks + 1] = { kind = "separator" }
  blocks[#blocks + 1] = { kind = "heading", text = T("Changes waiting to be applied (not yet written to the document)") }

  if patch.bad and patch.bad > 0 then
    blocks[#blocks + 1] = {
      kind = "text",
      tone = "warn",
      text = T("%d lines in the change block are neither - nor +; they were ignored.", patch.bad),
    }
  end

  local many = #patch.hunks > 1
  local drawn, total = 0, 0
  for i, h in ipairs(patch.hunks) do
    if many then
      blocks[#blocks + 1] = { kind = "text", tone = "muted", text = T("Change %d", i) }
    end
    local items = {}
    for _, line in ipairs(h.del) do
      total = total + 1
      if drawn < SHOW_DIFF_LINES then
        items[#items + 1] = { op = "del", text = line }
        drawn = drawn + 1
      end
    end
    for _, line in ipairs(h.add) do
      total = total + 1
      if drawn < SHOW_DIFF_LINES then
        items[#items + 1] = { op = "add", text = line }
        drawn = drawn + 1
      end
    end
    blocks[#blocks + 1] = { kind = "diff", items = items }
  end

  if total > drawn then
    blocks[#blocks + 1] = {
      kind = "text",
      tone = "muted",
      text = T("(%d lines in total; only the first %d are drawn here — “Apply changes” writes the complete set.)",
        total,
        drawn
      ),
    }
  end

  local items = {
    { label = T("Apply changes"), command = "apply_patch", style = "primary" },
    { label = T("Discard changes"), command = "discard_patch" },
    -- ⚠️ In the 260px on the right, such a diff can only squeeze in the changed lines, while "is this change right"
    -- depends precisely on context. So provide a path to **view it at full body width** — it now draws the change
    -- in place on the body (`review_patch`), without touching a single character of the body.
    { label = T("View in editor"), command = "review_patch" },
  }
  blocks[#blocks + 1] = { kind = "buttons", items = items }

  return blocks
end

-- ── Readable files (item 61 (c)) ─────────────────────────────────────────────

--- The "files the AI can read" section: toggle + budget.
---
--- ⚠️ **Does not read file contents**: this section runs on every refresh, and 5 `.md` could total several MB.
--- Only names are listed here (`nota.fs.list` once per `read_dir`); sizes are left to `scope.render` —
--- which runs only **when actually sending a request**, and "which file got truncated" lands as a narration line
--- in the conversation for the user to see (`chat.lua::M.send`).
local function scope_blocks(nota, c)
  local blocks = {}
  local picked = c.scope or {}

  blocks[#blocks + 1] = { kind = "heading", text = T("Files the AI may read in this chat") }
  blocks[#blocks + 1] = {
    kind = "text",
    tone = "muted",
    text = T("At most %d files, %d characters counted together. This belongs to this chat only.",
      scope.MAX_FILES,
      scope.budget(nota)
    ),
  }

  local files, err = scope.available(nota)
  if not files then
    blocks[#blocks + 1] = { kind = "text", tone = "warn", text = err }
    return blocks
  end

  local items = {}
  -- Selected ones are drawn first (**including those that no longer exist**): otherwise the user can't detach them,
  -- and every round it gets read, fails, and leaves a line in the conversation.
  for _, p in ipairs(picked) do
    items[#items + 1] = {
      label = ON .. p,
      command = "toggle_scope",
      args = { path = p },
      style = "primary",
    }
  end
  for _, p in ipairs(files) do
    if not scope.has(c, p) then
      items[#items + 1] = { label = OFF .. p, command = "toggle_scope", args = { path = p } }
    end
  end

  if #items == 0 then
    blocks[#blocks + 1] = {
      kind = "text",
      tone = "muted",
      text = T("There is no .md file in the workspace root (only the top level is listed)."),
    }
    return blocks
  end

  blocks[#blocks + 1] = { kind = "buttons", items = items }
  return blocks
end

-- ── Settings (moved to the bottom) ───────────────────────────────────────────────────
--
-- ⚠️ **2026-10-10: this used to be the longest section in this file** (five status lines + five prompt-bearing
-- buttons: change key / change URL / change model / change readable limit / stream while generating). After the user's "put API and
-- other settings in a dedicated window", the five fields **moved wholesale to "Settings → Extensions"** — the host renders them per
-- the five `[[settings]]` sections under `plugin.toml` (`docs/11` §2.5). All that's left in this column is
-- **one pointer line**, since it no longer reads anything beyond "what the user configured" that needs managing.

--- The final gray line: where the settings are.
---
--- ⚠️ **Pointer only, no button**: the plugin has no "open settings window" API (`docs/13` §8),
--- and a dead button in the panel is worse than none (see `buttons`'s "no command → drawn gray"
--- — that's a reminder for **authors**, not UI for users).
local function settings_hint()
  return {
    kind = "text",
    tone = "muted",
    text = T("API key, endpoint, model and AI persona are in Settings → Extensions."),
  }
end

-- ── The two secondary toggles (readable files / closed) ──────────────────────────────────

--- Two small toggles. **Only shown when that section actually has content** (no closed conversations → no second toggle):
--- a toggle that does nothing when clicked is more confusing than no toggle.
local function more_blocks(nota, c)
  local items = {
    {
      label = T("Files the AI may read (%d)", #(c.scope or {})),
      command = "toggle_scope_view",
      style = show_scope and "primary" or "normal",
    },
  }
  local closed = closed_chats()
  if #closed > 0 then
    items[#items + 1] = {
      label = T("Closed chats (%d)", #closed),
      command = "toggle_closed_view",
      style = show_closed and "primary" or "normal",
    }
  end
  return { { kind = "buttons", items = items } }
end

-- ── Whole column ──────────────────────────────────────────────────────────────────

--- What the panel should show right now. **Recomputed on every pull** (see `docs/13` §render).
---
--- ⚠️ The local variable is named `c`, not `chat`: `chat` is **that module** in this file
--- (`local chat = require("chat")` at the top); a name clash won't error, it'll just silently call the wrong thing.
function M.content(nota)
  local c = chat.current()
  local key = util.read_setting(nota, util.KEY_API, "")
  local blocks = {}

  -- ① Tabs at the very top (item 61 (a), reshaped 2026-10-10).
  blocks[#blocks + 1] = tabs_block()

  -- ⚠️ Below the tabs is a **small gray line**: which model is in use.
  -- This field used to live in the five "status" fields at the bottom of the panel; after the wholesale move, "which model am I talking to"
  -- should stay visible while chatting — modern chat boxes draw it under the title (the Markra source the user
  -- referenced also puts it there), while **URL and key** are not here: those are settings,
  -- not something that should take up space while chatting.
  blocks[#blocks + 1] = {
    kind = "text",
    tone = "muted",
    text = T("Model: %s", util.read_setting(nota, util.KEY_MODEL, util.DEFAULT_MODEL)),
  }

  -- ② No open conversation (all closed) → only the pointer line.
  -- ⚠️ This screen **doesn't draw the hero + input box**: with no conversation there's nowhere for the message to go,
  -- and drawing it would mean the user types, hits send, and gets "no open conversation".
  if not c then
    blocks[#blocks + 1] = {
      kind = "text",
      tone = "warn",
      text = T("No chat is open. Press “＋”, or open one of the closed chats below."),
    }
    for _, b in ipairs(closed_blocks()) do
      blocks[#blocks + 1] = b
    end
    blocks[#blocks + 1] = settings_hint()
    return blocks
  end

  -- ③ Messages (`hero` when empty) + pending changes.
  for _, b in ipairs(messages_blocks(nota, c)) do
    blocks[#blocks + 1] = b
  end
  for _, b in ipairs(patch_blocks(c)) do
    blocks[#blocks + 1] = b
  end

  -- ④ Input card: multiline box + a row of presets + send button (`kind = "input"`; since 2026-10-10
  -- it also takes `chips`).
  if key == "" then
    -- ⚠️ With no key, **don't even draw the input box**: otherwise the user types, hits send, waits a few seconds,
    -- and gets "no key set yet". Better to say it upfront — and now we can tell them where to fill it in.
    blocks[#blocks + 1] = {
      kind = "text",
      tone = "warn",
      text = T("No API key yet. Fill it in under Settings → Extensions; the input box appears once that is done."),
    }
  else
    local chips = {}
    for _, id in ipairs(chat.preset_order()) do
      -- ⚠️ Preset names are **fetched fresh** (the `PRESETS` in `chat.lua` is a module-level constant; at evaluation time `T` isn't wired to the host yet).
      chips[#chips + 1] = { label = T(chat.preset(id).label), command = id }
    end
    blocks[#blocks + 1] = {
      kind = "input",
      arg = "text",
      submit = "send",
      submit_label = T("Send"),
      placeholder = T("Ask something, or have it edit the document…"),
      -- In the multiline box, Enter is a newline and Ctrl+Enter sends (rule set by the frontend `PanelBody.tsx`).
      hint = T("Ctrl+Enter to send · Enter for a new line"),
      multiline = true,
      chips = chips,
    }
  end

  for _, b in ipairs(more_blocks(nota, c)) do
    blocks[#blocks + 1] = b
  end
  if show_scope then
    for _, b in ipairs(scope_blocks(nota, c)) do
      blocks[#blocks + 1] = b
    end
  end
  if show_closed then
    for _, b in ipairs(closed_blocks()) do
      blocks[#blocks + 1] = b
    end
  end

  -- ⑥ Where the settings are (one line, at the bottom).
  blocks[#blocks + 1] = { kind = "separator" }
  blocks[#blocks + 1] = settings_hint()

  return blocks
end

-- ── Read/write for the two secondary toggles (called by the two commands registered in `main.lua`) ────────────────
--
-- ⚠️ Same pattern as `diff.lua`'s `M.show()` / `M.toggle()`: **state in this module**,
-- the command layer just forwards. With two copies stored, the symptom is "clicked the button, panel didn't change".

--- Whether the "files the AI can read" section is expanded.
function M.scope_open()
  return show_scope
end

--- Toggle the "files the AI can read" section; returns the new value.
function M.toggle_scope_open()
  show_scope = not show_scope
  return show_scope
end

--- Whether the "closed conversations" section is expanded.
function M.closed_open()
  return show_closed
end

--- Toggle the "closed conversations" section; returns the new value.
function M.toggle_closed_open()
  show_closed = not show_closed
  return show_closed
end

return M
