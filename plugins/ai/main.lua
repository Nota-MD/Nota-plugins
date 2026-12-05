-- AI assistant plugin: **a chat dialog** in the right-hand column.
--
-- Goes through **any OpenAI-compatible endpoint** (`POST {base_url}/chat/completions`): the official API,
-- relay services, and Ollama / LM Studio running locally all take the same path.
-- The key and URL are filled in by the user and stored in `~/.config/nota/plugin-settings/nota.ai.toml`
-- (plaintext, see `docs/12` §Why plugin settings are not encrypted).
--
-- ⚠️ Local services usually **need no key**, but the `authorization` header is still sent
-- (Ollama ignores it). That's why the panel says "just put anything in" — if left empty, the plugin can't tell
-- "not configured yet" apart from "this service needs no key".
--
-- # What one conversation looks like (decided by the user 2026-09-24)
--
-- > You want the AI to generate a diff... there should be a dialog, and the AI can give a plain-text reply.
-- > At the end, write the diff with a special marker.
--
-- So every round of reply has **two parts**:
--
-- 1. **Plain text** (the part you can read directly) — rendered as one message in the conversation;
-- 2. When the document needs changing, a change block is appended **at the very end**: wrapped in a ````nota-diff` fence,
-- lines starting with `-` are "the lines in the original to be replaced", lines starting with `+` are "the new text to put in".
--
-- In the UI it's drawn as a `kind = "diff"` content block (the host only draws it; it doesn't know the concept of a "change block").
-- **Parsing and applying go through the host's `nota.diff`** (`src-tauri/src/lua/api/diff.rs`):
-- that format isn't AI-specific, and it's the only place that can corrupt the document, so it must be pinned down with Rust unit tests.
-- The contract is in `docs/13-lua-api.md` §"AI change block" — the global one.
--
-- # ⚠️ One design principle: **AI output must never land in the document directly**
--
-- Unchanged since v1, and now stricter: changes are **first parsed into a pending list**, drawn on the panel
-- as a diff, and only applied via `set_text` when the user clicks "Apply changes". The reason is practical — models make mistakes,
-- and "the document was silently changed and the user only finds out after pressing Ctrl+Z" is the worst kind of error.
--
-- Equally important: **changes are applied by "finding those lines verbatim"** (`nota.diff.apply`),
-- not by "overwriting the whole document from the top". So when applying fails, the document **is not touched at all** — it just reports "not found".
-- That's far better than "half applied".
--
-- # Multiple conversations (revised 2026-10-04 per items 57 / 61)
--
-- **At the top** of the panel is a switcher: open a new one, switch back, **close** (remove from context,
-- can be reopened), **delete** (discard the record — two things, two buttons). Each conversation has its own
-- message history, pending changes, and its own "files the AI can read" scope.
--
-- ⚠️ **Conversations are now persisted** (item 57): stored in the plugin's own corner at `nota.data`,
-- `chats.txt` (a custom line format, see the `store.lua` file header). They survive closing and reopening the app.
-- ⚠️ **Pending changes are not persisted** — they're temporary state awaiting approval, and their `-` lines must match
-- the current document verbatim (reason in the `store.lua` file header).
--
-- ⚠️ Calling these commands **occupies a background thread** (HTTP is blocking, see
-- the `src-tauri/src/lua/api/http.rs` file header). The UI won't freeze, but one generation takes seconds to
-- tens of seconds. **No streaming** — that's a separate matter, noted in `docs/07`.
--
-- ⚠️⚠️ **Variable names must be ASCII; Chinese is only allowed in comments and strings.**
-- This isn't a style issue: Lua identifiers only accept `[A-Za-z_][A-Za-z0-9_]*`
-- (`lislalpha` uses C's `isalpha`; those UTF-8 bytes in `local 键 = 1` are not letters under any
-- locale), so writing `local 键_密钥 = …` is a **syntax error**,
-- the whole plugin fails to load, and the panel and menu disappear together.
-- And Lua reports `<name> expected near '<\233>'` — seeing that, it's hard to think the name is the problem.
-- `src-tauri/src/lua/mod.rs::内置插件都能被_lua_编译` pins this down.
--
-- # ⚠️ Since 2026-09-29, split into several files by feature
--
-- This file was 997 lines then, only three lines from the hard 1000-line limit in `docs/09` §4 — not a single character more could
-- fit. The user's new rule this round was "don't make every code file 1000 lines, 998 lines like that, be more lenient
-- some. e.g. 300, 500, 800. Split by feature", so we split by **responsibility**:
--
-- | File | Responsibility |
-- |---|---|
-- | `util.lua` | Shared vocabulary: setting keys and defaults + `read_setting` / `join_url` / `cut` / `len` / `trim` / `clean_error` / `now_ms` |
-- | `request.lua` | **Send one request** (added 2026-10-04, item 58): both whole-response and streaming paths, response parsing |
-- | `chat.lua` | The conversation half: state (`chats` / `cur` / `next_id`) + message assembly + change blocks + several state-changing command bodies |
-- | `store.lua` | Conversation persistence (added 2026-10-04, item 57): a custom line format in `nota.data` |
-- | `scope.lua` | "Files the AI can read" (added 2026-10-04, item 61 (c)) |
-- | `panel.lua` | Renders the above as content blocks in the right-hand column (**read-only**, doesn't change a single byte) |
-- | **This file** | Plugin shell: `on_load` / `nota.command.register` / menu and panel declarations |
--
-- ⚠️ The split line is "**who is read-only, who mutates**", "**who touches the network**", "**who touches HTTP**",
-- not a cut down the middle by line count. ⚠️ Dependency direction is **always one-way**:
-- `chat` → `request` → `util`, `panel` → `util`; no reverse edges.
--
-- ⚠️⚠️ **Each module has its own `T`**, and each must be wired up by the `on_load` lines below
-- via `bind_text(T)` (a general rule on the `require` path, written in `docs/12` §5.9).
-- Missing any one line **raises no error**; the English in that block just isn't translated in the Chinese UI — the diff blocks
-- already hit the same pitfall on `plugins/git/diff.lua`. **Adding a module means adding a line**,
-- this is the easiest thing to miss in this family.

local M = {}

-- ── Wiring ──────────────────────────────────────────────────────────────────
--
-- ⚠️ The three `require` below use the host's **multi-file plugin** mechanism (`docs/12` §5.9):
-- can only require `.lua` in this plugin's directory; module names carry no `.lua` and no path.
-- ⚠️ `require`'s result **only needs to be fetched once**: the module is evaluated once, later fetches get the same table
-- (the "evaluated only once" rule in `docs/12` §5.9).

local util = require("util")
local request = require("request")
local chat = require("chat")
local store = require("store")
local scope = require("scope")
local panel = require("panel")
local personas = require("personas")

-- ── Text ──────────────────────────────────────────────────────────────────
-- `T("原句")` fetches translations (**the key is the source text**, table in `lang/`). ⚠️ **Source text is English**
-- (since 2026-09-28), translations go into `lang/zh-CN.toml`; rules in `docs/13` §nota.i18n.
-- ⚠️ `T` is rebound once in `on_load` (`nota` only arrives by then); `%` in translations is written as `%%`.
-- ⚠️ (There used to be a line here saying "this file is near the 1000-line limit, so comments are shorter than the other two plugins" —
-- that no longer holds after the 2026-09-29 split into four files, see the file header. The other three each have their own `T`.)
local T = function(s) return s end

-- ── Lifecycle ──────────────────────────────────────────────────────────────

-- ⚠️ **There used to be a `save_setting` here** (wrote `api_key` / `base_url` / `model` /
-- `scope_chars`, and showed "%s saved"). On 2026-10-10 those five settings moved wholesale to
-- "Settings → Extensions" — the **host** writes the values (`nota_plugin_setting_set`), and the plugin side
-- is read-only, so this function and its five commands are gone (see the top of `panel.lua`).
-- The plugin can still write its own settings (`nota.settings`), it's just unused today.

function M.on_load(nota)
  -- ⚠️ **First thing**: wire up the text with the table the host provides (see the `local T` section above).
  T = function(fmt, ...)
    local s = nota.i18n and nota.i18n.text(fmt) or nil
    s = s or fmt
    if select("#", ...) > 0 then
      return string.format(s, ...)
    end
    return s
  end

  -- ⚠️ **Second thing**: hand this `T` to the other modules (each has its own `T`).
  -- The symptom of a missing line is in the file header: no error, just untranslated English in those blocks.
  util.bind_text(T)
  request.bind_text(T)
  chat.bind_text(T)
  store.bind_text(T)
  scope.bind_text(T)
  panel.bind_text(T)
  personas.bind_text(T)
  personas.migrate(nota)

  -- ⚠️ **Third thing**: read back the conversations from last time (item 57).
  -- Order matters: **must be after `bind_text` and before `register_panel`** — the record must already be in hand
  -- when the panel first pulls content, otherwise the user sees an empty column flash and then fill in.
  -- ⚠️ Failing to read / parse **raises no error** (on first use of this plugin the file doesn't exist,
  -- that's not a fault), keep the single empty conversation from startup, see `chat.load`.
  chat.load(nota)

  -- One command per preset. Use a loop instead of copying five times — a copied-five-times version will surely have one name
  -- or prompt wrong, and that kind of error is only found after clicking.
  for _, id in ipairs(chat.preset_order()) do
    -- ⚠️ The loop variable must be **captured on the spot** into `local`: Lua's numeric for changes value each round,
    -- but the closure captures the same name — without `local` a copy, all five commands point to
    -- the last preset. This kind of error raises no error, just "clicking polish gives you translation".
    local captured = id
    nota.command.register(captured, function()
      return chat.run_preset(nota, captured)
    end)
  end

  --- A sentence the user types in the panel. `args.text` is the content of the input box.
  nota.command.register("send", function(args)
    local text = args and args.text
    if type(text) ~= "string" or util.trim(text) == "" then
      return { ok = false, error = T("Nothing to send") }
    end
    -- ⚠️ Having no open conversation is a **legal state** (the user can close them all),
    -- then `chat.current()` returns `nil` — `chat.send` says something itself.
    return chat.send(nota, chat.current(), util.trim(text))
  end)

  nota.command.register("select_persona", function(args)
    local id = type(args) == "table" and args.persona or ""
    local ok, err = personas.select_from_settings(nota, id)
    if not ok then error(err or T("Unknown persona")) end
    nota.ui.refresh("ai")
  end)

  nota.command.register("list_personas", function()
    return personas.options(nota)
  end)

  nota.command.register("persona_selected", function(args)
    local id = type(args) == "table" and args.value or ""
    local ok, err = personas.select_from_settings(nota, id)
    if not ok then error(err or T("Unknown persona")) end
    nota.ui.refresh("ai")
  end)

  nota.command.register("create_persona", function(args)
    local label = type(args) == "table" and args.label or ""
    local result, err = personas.create_named(nota, label)
    if not result then error(err or T("Could not create persona")) end
    nota.ui.refresh("ai")
    return result
  end)

  nota.command.register("rename_persona", function(args)
    local id = type(args) == "table" and args.id or ""
    local label = type(args) == "table" and args.label or ""
    local ok, err = personas.rename(nota, id, label)
    if not ok then error(err or T("Could not rename persona")) end
    nota.ui.refresh("ai")
  end)

  nota.command.register("import_persona", function(args)
    local file = type(args) == "table" and args.file or nil
    local result, err = personas.import(nota, file)
    if not result then error(err or T("Could not import persona")) end
    nota.ui.notify(T("Imported %d persona preset(s).", result.count), "success")
    nota.ui.refresh("ai")
  end)

  nota.command.register("delete_persona", function(args)
    local id = type(args) == "table" and args.id or personas.active_id(nota)
    if id == "" then return end
    local ok, err = personas.remove(nota, id)
    if not ok then error(err or T("Could not delete persona")) end
    nota.ui.refresh("ai")
  end)

  nota.command.register("save_persona_label", function(args)
    local label = type(args) == "table" and args.label or ""
    local ok, err = personas.update_label(nota, label)
    if not ok then error(err or T("Could not save persona")) end
    nota.ui.refresh("ai")
  end)

  nota.command.register("save_persona_prompt", function(args)
    local text = type(args) == "table" and args.text or ""
    local ok, err = personas.update_prompt(nota, text)
    if not ok then error(err or T("Could not save persona")) end
    nota.ui.refresh("ai")
  end)

  --- Open a new conversation and switch to it.
  --- ⚠️ The real implementation is in `chat.lua` (it manages the three ledgers `chats` / `cur` / `next_id`).
  nota.command.register("new_chat", function()
    return chat.new_chat(nota)
  end)

  --- Switch to a conversation. `args.id` is the id (the one emitted in `panel.lua`'s conversation list).
  nota.command.register("switch_chat", function(args)
    return chat.switch_chat(nota, args and args.id)
  end)

  --- **Close** a conversation: remove from context, keep the record, can reopen anytime (item 61 (b)).
  ---
  --- ⚠️ `args.id` is **optional** (since 2026-10-10): the small × to the right of each tab above
  --- is **that one** (may or may not be the current one). Omitted means "close the current one" —
  --- the menu path never passes it.
  nota.command.register("close_chat", function(args)
    return chat.close_chat(nota, args and args.id)
  end)

  --- Reopen a closed conversation. `args.id` same as above.
  nota.command.register("reopen_chat", function(args)
    return chat.reopen_chat(nota, args and args.id)
  end)

  --- Delete a conversation (`args.id` omitted means the current one).
  --- ⚠️ When only one is left, **clear instead of delete**: a UI with no conversations is hard to use (empty list,
  --- the user has to click "New" first), and in the "this is the last record" case, clearing and deleting
  --- are the same thing to the user. That criterion is in `chat.lua`.
  nota.command.register("del_chat", function(args)
    return chat.drop_chat(nota, args and args.id)
  end)

  --- Expand / collapse a message (item 59). `args.i` is the message's **index** in the conversation.
  nota.command.register("expand_msg", function(args)
    return chat.toggle_expanded(nota, chat.current(), args and args.i)
  end)

  --- Attach / detach "files the AI can read" (item 61 (c)). `args.path` is the relative path in the workspace.
  nota.command.register("toggle_scope", function(args)
    return chat.toggle_scope(nota, args and args.path)
  end)

  --- Discard the last reply and re-ask with the previous user message (added 2026-10-10).
  ---
  --- ⚠️ The "Retry" button on the panel sits under the **last AI reply** (`panel.lua`),
  --- the criterion and reasoning are in the `chat.lua::retry_last` section.
  nota.command.register("retry_last", function()
    return chat.retry_last(nota)
  end)

  --- Expand / collapse the "files the AI can read" block (**display only, doesn't change a single character**).
  --- ⚠️ State is in `panel.lua` (those two blocks are drawn by it), here we just forward —
  --- same approach as the git plugin's `toggle_graph` (`docs/12` §5.9).
  nota.command.register("toggle_scope_view", function()
    panel.toggle_scope_open()
    nota.ui.refresh()
    return { ok = true }
  end)

  --- Expand / collapse the "closed conversations" block. Same as above.
  nota.command.register("toggle_closed_view", function()
    panel.toggle_closed_open()
    nota.ui.refresh()
    return { ok = true }
  end)

  --- Write the pending changes into the document.
  ---
  --- ⚠️ **This command should only be triggered by the user clicking confirm.** Calling it from elsewhere (e.g. "call it after generation")
  --- bypasses that confirmation. So it has only one caller: the two buttons in `panel.lua`
  --- (`kind = "buttons"`), plus "Apply changes" on the preview in the editor.
  nota.command.register("apply_patch", function()
    local result = chat.apply_patch(nota)
    if not result.ok then
      error(result.error or T("Could not apply the changes"))
    end
    return result
  end)

  --- Discard the pending changes (**doesn't touch the document**).
  nota.command.register("discard_patch", function()
    return chat.discard_patch(nota)
  end)

  --- Show the changes **in place on the body text** ("View in editor" on the right-hand column).
  ---
  --- The user asked on 2026-09-25 for "preview directly in the editor area", and on 2026-09-26 restated
  --- it firmly: "my idea is to embed the content directly in the editor area... act directly on the editor area,
  --- not open a separate UI". So this goes through `nota.ui.review_diff`: the body text **is not changed
  --- at all**, deleted parts are struck through, added parts are inserted in place with a green box; the toggle at the top switches
  --- between "change comparison" and "result after change" (switches the rendering, doesn't recompute).
  ---
  --- ⚠️ The user pressing Esc / clicking "Collapse preview" **doesn't go through here**: collapsing is done directly by the frontend
  --- (`bridge/ipc.ts::reviewClose`) — the plugin might be stuck in a slow call.
  nota.command.register("review_patch", function()
    local text, err = chat.patched_text(nota)
    if not text then
      -- Changes gone / can't render: **say so explicitly**, don't show a blank block (the user clicked in looking at a
      -- "change" block; nothing happening makes them think it's broken).
      nota.ui.notify(err, "warn")
      return { ok = false, error = err }
    end
    nota.ui.review_diff({
      title = T("Change preview"),
      text = text,
      -- **Same two commands** as the two buttons on the right-hand column: accept is `apply_patch` (one edit,
      -- Ctrl+Z can undo it), discard is `discard_patch`. Same commands in both places, so
      -- "accept here does something different from accept there" can't happen.
      accept = { label = T("Apply changes"), command = "apply_patch" },
      reject = { label = T("Discard changes"), command = "discard_patch" },
    })
    return { ok = true }
  end)

  -- ⚠️ **There used to be five commands here**: `set_key` / `set_base` / `set_model` /
  -- `set_scope` / `toggle_stream`. After those five settings moved into "Settings → Extensions" on 2026-10-10,
  -- the host's command writes the values (`nota_plugin_setting_set`), and the plugin side is **read-only**.
  -- Deleting them isn't "a few callable commands fewer", it's **consolidating the write entry point for settings into one**
  -- — with two writers coexisting, "the value shown in the UI" and "the value the plugin reads" will eventually drift apart.

  -- ── UI contribution ────────────────────────────────────────────────────────────
  -- `location` can now be omitted (defaults to `right`), written out so it's visible at a glance.
  -- The old value was `"sidebar"`, when the plugin was on the third page of the left sidebar; that page moved to the right on 2026-09-22.
  --
  -- ⚠️ Since 2026-09-24 the right sidebar is **one tab per plugin** (the user required "two extensions can't occupy it at the same time"),
  -- so this page is exclusive when open — see `docs/04` §Right sidebar.
  nota.ui.register_panel({
    id = "ai",
    title = "AI",
    location = "right",
    render = function()
      return panel.content(nota)
    end,
  })

  -- ⚠️ Since 2026-09-26 this **no longer registers the "editor-area" panel** (`location = "main"`).
  --
  -- The change preview in the editor used to be "spread the whole `review` panel over", with the body text yielding — the user
  -- rejected that form ("act directly on the editor area, not open a separate UI"). Now it goes through
  -- the `review_patch` → `nota.ui.review_diff` above: drawn on the body text itself, no panel needed.
  --
  -- Losing a panel isn't a loss: the only reason the `register_panel` panel existed was to be spread open,
  -- and spreading open is now done directly by the host (that's exactly what "no separate UI" means).
  -- The `nota.ui.review(面板)` API still exists (the git diff still uses it,
  -- see `plugins/git/main.lua`).

  -- All presets go into the menu. ⚠️ **Menu and panel buttons must match**: putting only two in the panel
  -- and three in the menu makes the user remember "which feature is where", and nobody wants to spend that memory.
  for _, id in ipairs(chat.preset_order()) do
    nota.ui.register_menu({ label = T(chat.preset(id).label), command = id, menu = "plugins" })
  end
  nota.ui.register_menu({ label = T("New chat"), command = "new_chat", menu = "plugins" })
end

function M.on_unload()
  -- ⚠️ **Key and URL stay in the settings file** (`nota.settings` persists on every `set`),
  -- not cleared here. Uninstalling a plugin shouldn't throw away what the user filled in — that's "have to re-enter after reinstalling".
  -- ⚠️ Same for conversations (persisted since 2026-10-04, see `store.lua`): **do nothing here**.
  -- Uninstalling a plugin shouldn't casually delete the user's chat history; that record is in
  -- `~/.local/share/nota/plugin-data/nota.ai/chats.txt`, the user can delete it themselves if they want.
end

return M
