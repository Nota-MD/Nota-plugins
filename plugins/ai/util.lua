-- **Shared vocabulary** for the AI assistant plugin: setting keys, a few small utilities, and the text getter.
--
-- 2026-09-29 split out of `main.lua` by function (that file was 997 lines then, three lines short of the hard 1000-line limit).
-- 2026-10-04 grew two more files (persistence, readable scope); see the table below.
--
-- | File | Responsibility |
-- |---|---|
-- | **This file** `util.lua` | Setting keys and defaults · `read_setting` / `join_url` / `clip` / `cut` / `len` / `trim` / `clean_error` / `now_ms` |
-- | `request.lua` | **Send one request** (added 2026-10-04): whole/streaming paths, response parsing |
-- | `chat.lua` | Conversation (state + message assembly + change blocks + state-changing commands) — **the half that touches network and documents** |
-- | `store.lua` | Conversation **persistence**: custom line format + encode/decode (`nota.data`) |
-- | `scope.lua` | "AI-readable files": list `.md` in the workspace, toggle, inject into system message |
-- | `panel.lua` | Render the conversation as the right-sidebar content blocks (**read-only**, modifies nothing) |
-- | `main.lua` | Plugin shell: `on_load` / command registration / menu and panel declarations |
--
-- ⚠️ Why a separate file instead of folding into `chat.lua`: `panel.lua` also reads settings (the top three lines of the panel),
-- and `panel` fetching something called `read_setting` from `require("chat")`
-- makes no sense — that's settings, not conversation. **Dependency direction is one-way**: `request` / `chat` / `scope`
-- / `store` / `panel` → `util`; `chat` → `request` / `scope` / `store`; **no reverse edges**
-- (`store` knows nothing above the level of what a conversation looks like; it only moves strings. `request` doesn't know "conversation" either,
-- it takes a message table).
-- ⚠️ `T` (text getter) has **one copy per module**, each wired up via `bind_text` from `main.lua`'s
-- `on_load` (rationale in `docs/12` §5.9): `nota` isn't available at module evaluation time.
-- Without that line there's **no error**, just English in these blocks not translated on the Chinese UI.

local M = {}

-- ── Text ──────────────────────────────────────────────────────────────────
-- `T("原句")` looks up translations (**key is the source text**, table in `lang/`). ⚠️ **Source text is English**
-- (since 2026-09-28), translations go into `lang/zh-CN.toml`; rules in `docs/13` §nota.i18n.
-- ⚠️ `T` is rebound once in `on_load` (`nota` only available then); `%` in translations is written as `%%`.
local T = function(s) return s end

--- Wire the text getter to the host (called by `on_load` in `main.lua`).
function M.bind_text(f)
  T = f
end

-- ── Settings ──────────────────────────────────────────────────────────────
--
-- Key names use only ASCII letters and underscores: the host's `nota.settings` rejects keys with dots
-- (`a.b` is a nested table in TOML, so the shape changes when read back); see settings.rs for the rationale.

M.KEY_API = "api_key"
M.KEY_BASE = "base_url"
M.KEY_MODEL = "model"

--- Total **characters** allowed for "AI-readable files" (`docs/07` item 61 (c)).
---
--- ⚠️ The unit is **characters**, not tokens (see `docs/07` item 61 (c2)): counting tokens
--- requires the model's own tokenizer table, which is another few hundred KB of data that must track model generations.
--- Character count is a **rough but universally computable** measure; the panel text is worded accordingly.
M.KEY_SCOPE = "scope_chars"

--- Whether "show while generating" (streaming) is on (`docs/07` item 58, 2026-10-04).
---
--- ⚠️ Stored as a **string** `"1"` / `"0"`, not a boolean: the `nota.settings` cell
--- only holds strings (TOML does have booleans, but that table's convention is "one text value per line";
--- see settings.rs). Always use `util.stream_on(nota)` for checks; don't compare strings directly.
M.KEY_STREAM = "stream"

M.KEY_PERSONA_LABEL = "persona_label"
M.KEY_PERSONA_PROMPT = "persona_prompt"

M.DEFAULT_BASE = "https://api.openai.com/v1"
M.DEFAULT_MODEL = "gpt-4o-mini"

--- Total characters those reference files may occupy. **Default 20000**—roughly a novella-length document,
--- leaving room for the conversation itself in models with 8k–32k context.
M.DEFAULT_SCOPE = "20000"

--- "Show while generating" is **on by default** (`"1"`).
---
--- ⚠️ It's on by default because it **only matters for long answers**, and users can't know in advance how long an answer will be:
--- if off by default, most people would never turn it on. The cost is that some **local/self-hosted** services
--- don't support `stream = true`—in that case `chat.lua` **automatically falls back** to receiving the whole response (see
--- the "two paths" section at the top of `chat.lua`); users just see "no streaming", not an error.
M.DEFAULT_STREAM = "1"

-- ── Helpers ───────────────────────────────────────────────────────────────

--- Read a setting; **always return a string**. If unset or not usable as text, return the fallback value.
---
--- ⚠️ **Since 2026-10-10, numbers and booleans are also accepted**: after those five settings moved to "Settings → Extensions",
--- the **host** writes the values, and it writes **native types** per the manifest's tiers—the "readable limit" cell
--- is `range`, persisted as a TOML **number** (`20000`, not `"20000"`); "show while generating"
--- is `toggle`, persisted as a **boolean**. The old string-only approach makes these two cells **silently fall back to defaults**
--- (slider dragged in the UI, plugin sends 20000), and that kind of bug leaves no trace on screen.
---
--- ⚠️ Convert to string instead of letting each call site check the type: everything this family reads goes into
--- `tonumber` / concatenation / comparison, so keeping it in one place gives a single criterion. The old files' `"1"` / `"20000"`
--- are still read as-is (that is another way of writing the same value).
function M.read_setting(nota, key, fallback)
  local v = nota.settings.get(key)
  if type(v) == "string" then
    if v ~= "" then
      return v
    end
  elseif type(v) == "number" then
    -- ⚠️ `%d` only handles integers; the slider gives integers (the ranges in the list all use integer steps),
    -- but if the user has manually edited a `20000.5`, it must not become a decimal string like `20000.5`
    -- — `tonumber` accepts it, so converting as-is is safe; this just leaves it alone.
    return tostring(v)
  elseif type(v) == "boolean" then
    -- `"true"` / `"false"`: `stream_on` recognizes both (see its comment).
    return tostring(v)
  end
  return fallback
end

--- Whether "show while generating" (`docs/07` item 58) is currently on or off.
---
--- ⚠️ **Only `"1"` / `"true"` count as on**; any other value is treated as off — including empty string and unreadable
--- (then `read_setting` returns `DEFAULT_STREAM`, i.e. `"1"`). Conversely, writing
--- ("anything not equal to `"0"` counts as on") would mean that when a third value appears in the future it **silently becomes on**,
--- and when the default direction of such a switch changes, the symptom is "I thought I turned it off, but it is still emitting text".
---
--- ⚠️ Both "on" spellings must be recognized (2026-10-10): this cell is now a **switch** drawn by the host,
--- which persists a TOML boolean (`true`); `read_setting` converts it to `"true"`;
--- while old files contain `"1"`, which this cell used to write itself. Recognize both so the user's old setting
--- does not "look like it was reset".
function M.stream_on(nota)
  local v = M.read_setting(nota, M.KEY_STREAM, M.DEFAULT_STREAM)
  return v == "1" or v == "true"
end

--- Build the endpoint URL. Strip the trailing slash — users commonly enter `.../v1/`,
--- and building `.../v1//chat/completions` may be treated as a different path by some servers.
function M.join_url(base)
  return (string.gsub(base, "/+$", "")) .. "/chat/completions"
end

--- Current Unix milliseconds (**wall clock**).
---
--- ⚠️ Used only to **compute intervals** (the streaming path pushes to the panel only every 80 ms); nothing else.
--- A monotonic clock would actually be more suitable for intervals (`nota.document`'s `clock_ms`), but that one requires
--- document capabilities and is unreadable when documents are not enabled; the use here is completely insensitive to "the clock being changed".
---
--- ⚠️ If unreadable, return `0`: the caller degrades to "push every time" — slow, not wrong.
function M.now_ms(nota)
  local ok, t = pcall(function() return nota.time.now() end)
  if not ok or type(t) ~= "table" or type(t.now_ms) ~= "number" then
    return 0
  end
  return t.now_ms
end

--- The **character** count of a piece of text (not byte count). Falls back to byte count when UTF-8 is invalid.
---
--- ⚠️ Fall back to byte count rather than `nil`: `utf8.len` returns `nil` for bad bytes, while callers (panel,
--- The range budget only needs a "how big" number — if given `nil`, each would have to write its own fallback,
--- and missing one spot means one `attempt to perform arithmetic on a nil value`.
function M.len(s)
  return utf8.len(s) or #s
end

--- Truncate to `limit` **characters**, append only a single ellipsis at the end — **no explanation**.
---
--- ⚠️ The trailing "doesn't fit in the panel" line used to be in the body text (`clip`). Item 59 moved the explanation to
--- the button ("Expand full text (N chars total)"): **putting another sentence in the body says the same thing twice**,
--- and it also takes up space — exactly the problem this item is meant to fix.
---
--- ⚠️ Truncate by **character** (not byte): byte truncation splits a CJK character in half,
--- and a half CJK character gets converted to "�" by the host.
function M.cut(s, limit)
  local n = M.len(s)
  if n <= limit then
    return s
  end
  local head = utf8.offset(s, limit + 1)
  if head == nil then
    -- Not valid UTF-8 (theoretically unreachable): fall back to byte truncation; better than not truncating.
    return string.sub(s, 1, limit) .. "…"
  end
  return string.sub(s, 1, head - 1) .. "…"
end

--- Trim leading/trailing whitespace. `gsub` returns two values; the outer parentheses are **required**.
function M.trim(s)
  return (string.gsub(s, "^%s*(.-)%s*$", "%1"))
end

--- Turn the error thrown back by the host into a human-readable sentence (**display only**).
---
--- ⚠️ mlua has an unavoidable behavior: **errors returned from Rust callbacks get wrapped as `CallbackError`**,
--- and a whole `stack traceback:` block is appended after the message (`mlua-0.12.1/src/util/error.rs`
--- does `callback_error` in it). `pcall` captures that string — visually verified 2026-09-24:
--- a single "can't connect" can flood the panel, even pushing the status bar down two lines, when the user just wants "can't connect".
---
--- So here we cut the stack and strip the `runtime error: ` prefix. ⚠️ Newlines inside it are
--- **folded into spaces** on the panel (`text` blocks lay out as normal whitespace), but when cutting, search by the original text, not by what you see.
---
--- # ⚠️ After 2026-10-04 (item 60) this is **no longer the main path**
---
--- `nota.http.*` now folds "can't connect / timeout / read broken" into a **result table** (`{ok = false,
--- error = "…"}`，见 `src-tauri/src/lua/api/http.rs::settle`), so the most common
--- failure **never reaches here** — it's a ready-made Chinese sentence in `r.error`, no cutting needed.
---
--- This one remains to catch **the other half**: **other** APIs in the host still throw (`nota.fs.read` unreadable,
--- `nota.diff.apply` misuse), plus the "author wrote the arguments wrong" errors in `nota.http`
--- (missing protocol in URL, unknown method) — those **intentionally** keep stack info because they're for the author.
--- So the `pcall` at the call site is a **safety net**, not the main path.
function M.clean_error(e)
  local s = tostring(e)
  local cut = string.find(s, "stack traceback:", 1, true)
  if cut then
    s = string.sub(s, 1, cut - 1)
  end
  s = (string.gsub(s, "^runtime error: ", ""))
  return M.trim(s)
end

return M
