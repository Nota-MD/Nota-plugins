-- The request-sending half of the AI assistant plugin: full-response, streaming, and deciding which path this turn takes.
--
-- 2026-10-04: split out of `chat.lua` by function (that file was 977 lines at the time, only 23 lines
-- short of the hard 1000-line limit — the batch of code from item 58 of `docs/07` pushed it over).
--
-- The split criterion is "does it send HTTP":
--
-- | File | Responsibility |
-- |---|---|
-- | `util.lua` | Shared vocabulary: setting keys, `read_setting` / `clean_error` / `now_ms` |
-- | **This file** `request.lua` | Send one request: build spec, two guards, full/streaming paths, parse response |
-- | `chat.lua` | Conversation state (`chats` / `cur` / `next_id`), `M.send`, edit-block parsing and application, state-changing commands |
-- | `store.lua` | Conversation persistence (`nota.data`) |
-- | `scope.lua` | "Files the AI can read" |
-- | `panel.lua` | Render the conversation as content blocks in the right sidebar (**read-only**) |
-- | `main.lua` | Plugin shell: `on_load` / command registration / menu and panel declarations |
--
-- ⚠️ **Dependencies remain one-way**: `chat` → `request` → `util`. `request` **knows nothing about conversations**
-- — it takes a "message table to send to the model" and a list of `messages` to splice in, and returns a
-- reply. Who is talking to whom and where the result is stored is `chat.lua`'s concern.
--
-- ⚠️ Why split: the 300–800 line rule in `docs/09` §4. The split point is not an arbitrary halving;
-- **this file stands on its own** ("how to talk to an OpenAI-compatible endpoint"),
-- and the remaining half of `chat.lua` also stands on its own ("what a conversation contains and how it is stored").
--
-- ⚠️ `T` also needs `bind_text` (the line in `on_load` of `main.lua`); rationale in the `util.lua` file header.
-- ⚠️ Variable names are always ASCII (rationale in the `main.lua` file header): Chinese identifiers are a Lua syntax error.

local util = require("util")

local M = {}

-- ── Strings ──────────────────────────────────────────────────────────────────
-- Each module has its own `T`, all wired up by `on_load` in `main.lua` (see the `util.lua` file header).
local T = function(s) return s end

--- Wire the string lookup into the host (called by `on_load` in `main.lua`).
function M.bind_text(f)
  T = f
end

-- ── Limits ──────────────────────────────────────────────────────────────────

--- On the streaming path, the **minimum** interval in milliseconds between pushes to the panel (item 58 of `docs/07`).
---
--- ⚠️ Why this is **required**: the model emits one character at a time; a 2000-character answer produces
--- thousands of `delta`. Pushing once per `delta` means thousands of cross-process events — the panel stalls,
--- and stalls inexplicably (the user sees "Nota got slow", not "the AI plugin is flooding events").
--- 80 ms is about 12 times per second, which looks like "text appearing line by line".
---
--- Keep the preview close to the display refresh rate. Reasoning-only
--- providers often finish their final answer in a short burst; a larger
--- interval makes that burst look like one final replace.
local STREAM_PUSH_MS = 32

-- ── Requests ──────────────────────────────────────────────────────────────────
--
-- # ⚠️ Two paths: one full-response, one streaming (added 2026-10-04, item 58 of `docs/07`)
--
-- | Path | How | When |
-- |---|---|---|
-- | **Full** (`request`) | One POST, wait for the entire response | Streaming is off, or the streaming path **failed outright** |
-- | **Streaming** (`stream_request`) | `nota.http.stream`, push text to the panel as it arrives | Enabled by the user in settings (on by default) |
--
-- ⚠️ **Both paths produce identical output shapes** (`{ok, text}` / `{ok=false, error}`),
-- so `chat.lua::M.send` does not need to know which path was taken — the decision is made once, in `M.ask`.
--
-- ⚠️ Why **fall back** to full-response automatically (the three lines in `M.ask`): `stream = true` is a **request**
-- written into the request body, not a guarantee. Self-hosted services, gateways, and older APIs may ignore it
-- and return a plain full-response JSON. In that case the user should see "no live typing", **not**
-- an error they cannot act on — so if not a single character was received, request the full response once.
-- Conversely, **do not fall back once characters have been received**: that means "the answer was cut off midway", and re-sending would request
-- the same text twice (real money on metered services), while the partial content is closer to the truth.

--- The request body to POST this turn (shared by both paths).
---
--- ⚠️ The table body is **sent as JSON**; `content-type: application/json` is added by the host
--- (writing it again would be treated as "already set"; see `写了_content_type` in http.rs).
--- ⚠️ `messages` is an **array**: in Lua, a table with consecutive integer keys 1..n; the host checks for this.
local function build_spec(url, key, model, messages, stream)
  return {
    url = url,
    method = "POST",
    -- ⚠️ Models are slow. The default 30 seconds is not enough for long generations; use the host's limit (180 seconds).
    --
    -- ⚠️ **It measures "each step", not "the whole operation"** (host semantics changed 2026-10-10): DNS resolution,
    -- connection setup, waiting for response headers, and **between two data chunks while reading the body** — each step may be silent for at most this long.
    -- So a long answer that streams for five minutes **will not be cut off** (as long as data keeps flowing).
    -- The flip side: if **the other side goes completely silent**, this turn fails after 180 seconds with a clear "no new data for X" message.
    timeout_ms = 180000,
    headers = {
      authorization = "Bearer " .. key,
    },
    body = {
      model = model,
      messages = messages,
      -- ⚠️ Only the streaming path sets this key: on the full-response path, some services switch to
      -- returning an SSE body, and that path **has no line-by-line parser**; parsing the whole thing as JSON
      -- only yields "not JSON". One fewer key means one fewer place for either side to go wrong.
      stream = stream or nil,
    },
  }
end

--- The two checks before starting a request: is the key present, does the URL look valid.
---
--- ⚠️ Returning `nil` means "OK to send"; returning a table means "skip this turn" — both paths
--- must go through this, extracted so the two messages are not duplicated (missing one copy shows up as
--- "on the streaming path, a URL missing https crashes with a stack trace shown to the user").
local function preflight(nota)
  local key = util.read_setting(nota, util.KEY_API, "")
  if key == "" then
    -- ⚠️ This message changed 2026-10-10: the key field **moved to "Settings → Extensions"**;
    -- the panel no longer has a "Set key…" button. Pointing users to the wrong place means they search the whole panel
    -- and cannot find the button we mentioned, then assume the plugin is broken.
    return { ok = false, error = T("No API key yet: fill it in under Settings → Extensions.") }
  end

  local base = util.read_setting(nota, util.KEY_BASE, util.DEFAULT_BASE)
  -- ⚠️ Check the scheme first: the URL is typed by the user in settings; without `https://`
  -- the host **throws** an error meant for the author ("URL missing scheme"). That message is accurate,
  -- but the user sees "the plugin errored" instead of "I left out a part". Catch it here and say it plainly.
  if not string.match(base, "^https?://") then
    return {
      ok = false,
      error = T("The endpoint URL must start with https:// (or http:// for a service on this machine): %s", base),
    }
  end

  return nil, {
    key = key,
    url = util.join_url(base),
    model = util.read_setting(nota, util.KEY_MODEL, util.DEFAULT_MODEL),
  }
end

--- Extract the reply text from **a complete response**. Both paths use it (the streaming fallback goes through here too).
---
--- ⚠️ 4xx/5xx are **not** host-level errors (the host deliberately disables `http_status_as_error`):
--- messages like quota exhausted or invalid key are in the response body and must be read out for the user.
local function text_part(value)
  if type(value) == "string" then
    return value
  end
  if type(value) ~= "table" then
    return nil
  end
  if type(value.text) == "string" then
    return value.text
  end
  if type(value.content) == "string" then
    return value.content
  end
  if type(value.content) == "table" then
    local parts = {}
    for _, part in ipairs(value.content) do
      local text = text_part(part)
      if text then
        parts[#parts + 1] = text
      end
    end
    if #parts > 0 then
      return table.concat(parts)
    end
  end
  return nil
end

local function reply_content(body2)
  if type(body2) ~= "table" then
    return nil
  end
  local choices = body2.choices
  if type(choices) == "table" and type(choices[1]) == "table" then
    local choice = choices[1]
    if type(choice.message) == "table" then
      local content = text_part(choice.message.content)
      if content then
        return content
      end
    end
    local content = text_part(choice.text or choice.delta)
    if content then
      return content
    end
  end
  if type(body2.output_text) == "string" then
    return body2.output_text
  end
  if type(body2.message) == "table" then
    local content = text_part(body2.message.content)
    if content then
      return content
    end
  end
  if type(body2.response) == "table" and type(body2.response.output_text) == "string" then
    return body2.response.output_text
  end
  return nil
end

local function reply_error(body2)
  if type(body2) ~= "table" then
    return nil
  end
  if type(body2.error) == "table" then
    return tostring(body2.error.message or body2.error.type or "")
  end
  if type(body2.error) == "string" then
    return body2.error
  end
  if body2.type == "error" then
    return tostring(body2.message or body2.detail or "")
  end
  return nil
end

local function read_reply(r)
  if r.code ~= 200 then
    local detail = reply_error(r.json) or ""
    if detail == "" then
      -- If not JSON (a gateway's HTML error page), show the first 300 characters verbatim: the real cause is in there,
      -- and Nota cannot phrase it more accurately.
      detail = string.sub(r.text or "", 1, 300)
    end
    return { ok = false, error = T("The endpoint returned %d: %s", r.code, detail) }
  end

  if type(r.json) ~= "table" then
    return {
      ok = false,
      error = T("The endpoint did not return JSON (HTTP %s): %s", r.code, string.sub(r.text or "", 1, 300)),
    }
  end

  local content = reply_content(r.json)
  if type(content) ~= "string" or content == "" then
    -- When the shape does not match, **say exactly what does not match**: reporting only "generation failed" leaves the user and
    -- the plugin author guessing whether it is a network problem or a changed API.
    return { ok = false, error = T("The endpoint returned 200 but there is no choices[1].message.content in it.") }
  end

  return { ok = true, text = content }
end

--- Send one conversation request (**full-response** path); returns `{ ok, text }` or `{ ok = false, error }`.
---
--- ⚠️ **Two failure channels**, separated after 2026-10-04 (item 60):
---
--- 1. **Environment** (cannot connect / timeout / read interrupted) — the host folds it into
--- `{ ok = false, error = "…" }` and **returns** it, no throw. Use `r.error` directly here.
--- 2. **Bad parameters** (URL missing scheme, unknown method) — the host **still throws**, because that is
--- meant for the plugin author. Users can also hit category 2 (they typed the API URL),
--- so the outer `pcall` stays as a **safety net**, trimming the stack with `clean_error`.
local function request(nota, messages)
  local bail, env = preflight(nota)
  if bail then
    return bail
  end

  local r
  local ok, err = pcall(function()
    r = nota.http.post(build_spec(env.url, env.key, env.model, messages, false))
  end)

  if not ok then
    -- Safety net (see above). Reaching here means **bad parameters**.
    return { ok = false, error = T("The request was not sent: %s", util.clean_error(err)) }
  end

  -- Category 1: environment failure. The host provides a message that can be displayed directly.
  if r.ok ~= true then
    return { ok = false, error = r.error or T("The request failed for an unknown reason.") }
  end

  return read_reply(r)
end

--- The **payload** of one SSE line (the `{…}` in `data: {…}`); returns `nil` if not a data line.
---
--- ⚠️ Only `data:` is recognized; `event:` / `id:` / comment lines (starting with `:`) are all ignored: in the OpenAI
--- protocol we use none of them, and handling them would add three lines of dead code.
local function sse_body(line)
  return string.match(line, "^data:%s*(.*)$")
end

local function decoded(nota, payload)
  local ok, value = pcall(function()
    return nota.json.decode(payload)
  end)
  if not ok then
    return nil
  end
  return value
end

--- Extract text from OpenAI, Responses, Anthropic, Ollama and compatible frames.
local function delta_of(nota, payload)
  local v = decoded(nota, payload)
  if type(v) ~= "table" then
    return nil
  end
  if type(v.delta) == "string" then
    return v.delta
  end
  if type(v.delta) == "table" then
    local content = text_part(v.delta)
    if content then
      return content
    end
  end
  if type(v.text) == "string" and v.type == "response.output_text.delta" then
    return v.text
  end
  local choices = v.choices
  if type(choices) == "table" and type(choices[1]) == "table" then
    local choice = choices[1]
    local content = text_part(choice.delta)
      or text_part(choice.text)
      or text_part(choice.message)
    if content then
      return content
    end
  end
  if type(v.message) == "table" then
    return text_part(v.message.content)
  end
  return reply_content(v)
end

--- Reasoning-only providers (DeepSeek current models) stream
--- `delta.reasoning_content` before `delta.content`.
local function reasoning_of(nota, payload)
  local v = decoded(nota, payload)
  if type(v) ~= "table" then
    return nil
  end
  if type(v.reasoning_content) == "string" then
    return v.reasoning_content
  end
  if type(v.delta) == "table" and type(v.delta.reasoning) == "string" then
    return v.delta.reasoning
  end
  local choices = v.choices
  if type(choices) == "table" and type(choices[1]) == "table" then
    local choice = choices[1]
    if type(choice.delta) == "table" and type(choice.delta.reasoning_content) == "string" then
      return choice.delta.reasoning_content
    end
    if type(choice.reasoning_content) == "string" then
      return choice.reasoning_content
    end
  end
  return nil
end

--- Send one conversation request (**streaming** path), pushing "text being written" to the panel as it arrives.
---
--- Return shape is identical to `request`, plus a `partial` (the characters received so far,
--- `""` if none) — `M.ask` uses it to decide whether to fall back to the full-response path.
---
--- ⚠️ Pushing to the panel uses `nota.ui.stream` (**push**), not `nota.ui.refresh` (pull):
--- while this command runs, the host holds the lock, so the pull path **cannot return** in between.
--- Background is at the top of `src-tauri/src/lua/api/ui.rs::实时表`.
---
--- ⚠️ **It pushes the full text so far**, not the delta: the host keeps only the last 8000
--- characters, and the frontend displays it as one block. With deltas, both ends would have to accumulate, and once
--- both sides accumulate separately, a single disconnect causes misalignment.
local function stream_request(nota, messages, on_delta)
  local bail, env = preflight(nota)
  if bail then
    return bail
  end

  -- Buffer: chunk boundaries are **neither line boundaries nor guaranteed to fall on character boundaries** (the host
  -- guarantees not to split UTF-8), so a full line is only received once a newline is buffered.
  local buf = ""
  local acc = ""
  local saw_frame = false
  local saw_sse = false
  local saw_reasoning = false
  local thinking_sent = false
  local done = false
  local stream_error = nil
  local last_sent = ""
  -- Timestamp of the last push. `-STREAM_PUSH_MS` ensures the **first chunk** is pushed immediately.
  local last_push = -STREAM_PUSH_MS

  local function consume_line(line)
    line = string.gsub(line, "\r$", "")
    local payload = sse_body(line)
    if payload then
      saw_sse = true
    elseif string.match(line, "^%s*{") then
      payload = line
    else
      return
    end

    payload = string.gsub(payload, "^%s+", "")
    payload = string.gsub(payload, "%s+$", "")
    if payload == "" then
      return
    end
    if payload == "[DONE]" then
      done = true
      return
    end

    saw_frame = true
    local value = decoded(nota, payload)
    local failure = reply_error(value)
    if failure and failure ~= "" then
      stream_error = failure
      return
    end

    local reasoning = reasoning_of(nota, payload)
    if reasoning and reasoning ~= "" then
      saw_reasoning = true
      if not thinking_sent then
        thinking_sent = true
        last_push = util.now_ms(nota)
        last_sent = T("Thinking…")
        on_delta(last_sent)
      end
    end

    local piece = delta_of(nota, payload)
    if piece and piece ~= "" then
      local first_content = acc == ""
      acc = acc .. piece
      local now = util.now_ms(nota)
      if first_content or now - last_push >= STREAM_PUSH_MS then
        last_push = now
        last_sent = acc
        on_delta(acc)
      end
    end
  end

  local spec = build_spec(env.url, env.key, env.model, messages, true)
  local r
  local ok, err = pcall(function()
    r = nota.http.stream(spec, function(chunk)
      buf = buf .. chunk
      while true do
        local nl = string.find(buf, "\n", 1, true)
        if not nl then
          break
        end
        local line = string.sub(buf, 1, nl - 1)
        buf = string.sub(buf, nl + 1)
        if not done then
          consume_line(line)
        end
      end
      return true
    end)
  end)

  if not ok then
    return { ok = false, error = T("The request was not sent: %s", util.clean_error(err)), partial = acc }
  end

  if r.ok ~= true then
    return {
      ok = false,
      error = r.error or T("The request failed for an unknown reason."),
      -- ⚠️ Return partial text too: when the connection drops mid-answer, these few hundred characters are often still useful.
      partial = acc,
    }
  end

  if not done and buf ~= "" and (saw_sse or saw_frame) then
    consume_line(buf)
  end

  if stream_error then
    return {
      ok = false,
      error = T("The endpoint returned a streaming error: %s", stream_error),
      partial = acc,
      stream_failed = true,
    }
  end

  if not saw_frame then
    -- No `data:` lines at all ⇒ the other side **does not support streaming**; this is a full-response payload.
    -- Parse it once via the full-response path (`ask` uses `ok` directly if present).
    return read_reply(r)
  end

  if acc == "" then
    -- ⚠️ `data:` lines present but no characters: this is a **genuinely empty answer** (the model only emitted
    -- frames without content in `delta`). Report it as-is; do not fall back and request again —
    -- that wastes money and will likely still be empty.
    return {
      ok = false,
      error = saw_reasoning
        and T("The model finished reasoning without returning final text.")
        or T("The endpoint streamed a reply but it had no text in it."),
      partial = "",
      stream_seen = true,
    }
  end

  if acc ~= last_sent then
    on_delta(acc)
  end
  return { ok = true, text = acc, partial = acc }
end

--- Which path this turn takes. **The decision is made only here** (`chat.lua::M.send` neither knows nor should know).
---
--- ⚠️ The fallback-to-full criterion is `partial == ""`; rationale in the table at the top of this section.
function M.ask(nota, messages, on_delta)
  if not (on_delta and util.stream_on(nota)) then
    return request(nota, messages)
  end

  local r = stream_request(nota, messages, on_delta)
  if r.ok or (r.partial or "") ~= "" or r.stream_seen then
    return r
  end
  return request(nota, messages)
end

-- ⚠️ **This line must not be omitted**: when a Lua `require` returns nothing from the module block, it records
-- `package.loaded["request"]` as `true`, so `require("request")` gets back
-- a boolean — the `request.ask(...)` at the call site reports
-- `attempt to index a boolean value (upvalue 'request')`，
-- and **the error location is in another file**, making it look like `chat.lua` is broken.
return M
