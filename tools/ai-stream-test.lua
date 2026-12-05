-- AI assistant plugin: **headless test for the streaming path** (runs the real `plugins/ai/chat.lua`).
--
-- How to run (from repo root, **must use the container's lua**):
--
-- ```sh
-- podman exec -u 1000 -w "$PWD" tauri-dev lua tools/ai-stream-test.lua
-- ```
--
-- Why it exists (`docs/07` item 58): on this path **nothing else automated can see it**.
-- The two `lua/tests.rs` cases only "compile `.lua` once / evaluate `require` once",
-- never actually run a line; yet the most important streaming behaviors are all **runtime**:
--
-- * chunk boundaries are **not line boundaries**—one JSON frame gets split across chunks, one `data:` line spans two chunks;
-- * after `[DONE]` the server may still send data (real service doesn't, but a reconnecting gateway does);
-- * when the peer **doesn't support streaming**, must auto-fallback to whole-response (the three `chat.lua::ask` lines);
-- * when cut off mid-answer, **the partial text must stay in the conversation**, and **must not** re-request the whole thing;
-- * when the toggle is off, the streaming path must never be taken.
--
-- These five window-opening cases either can't be triggered by clicking (disconnect, gateway rejection) or require timing observation,
-- whereas here `nota` is fully stubbed and clock and chunking are test-controlled, finishing in milliseconds.
--
-- ⚠️ **It's different from `tools/stub-openai.py`, don't confuse them**: that one stubs the **service**
-- (spins up a real HTTP server, uses real `nota.http.stream`), verifying "is the whole chain connected";
-- this one stubs the **host**, verifying "does the Lua side parse correctly". Both are worthwhile:
-- the stub-service path can't produce the "peer doesn't support streaming" branch (unless the stub is changed),
-- and this path can't verify "host chunked reads really don't split multibyte chars" (that's `http.rs`'s job).
--
-- ⚠️ **Identifiers must be ASCII** (`main.lua` notes this pitfall: Chinese identifiers are a Lua syntax
-- error). Chinese comments are fine.
--
-- ⚠️ Paths are **relative to the script's own location** (`arg[0]`), no hardcoded repo absolute paths: wherever it's cloned
-- it runs. So **must run from repo root** (the command above does).

local HERE = (arg and arg[0] or ""):match("^(.*)[/\\][^/\\]*$") or "."
package.path = HERE .. "/../plugins/ai/?.lua;" .. package.path

local fails = 0
local function eq(actual, want, what)
  if actual == want then
    print("  ok   " .. what .. " = " .. tostring(actual))
  else
    fails = fails + 1
    print("  FAIL " .. what .. ": want [" .. tostring(want) .. "] got [" .. tostring(actual) .. "]")
  end
end

-- ── A sufficient JSON decoder ────────────────────────────────────────────────
--
-- ⚠️ The container's `lua` has no cjson / dkjson (not even `require`), and the host-provided
-- `nota.json.decode` for plugins is a **Rust-side** thing (`lua/api/json.rs`).
-- So in headless tests it can only be a stub—but **not just any stub**: a "always returns empty table"
-- stub makes `delta_of` get nothing, the whole streaming path silently emits zero characters,
-- and this test would **pass green** (since it asserts the "no text pushed" case). That's fooling ourselves.
-- So here's a real working mini-decoder, covering only the shapes the stub sends.
local function json_decode(s)
  local i = 1
  local function skip()
    while i <= #s and s:sub(i, i):match("%s") do
      i = i + 1
    end
  end
  local parse_value
  local function parse_string()
    i = i + 1
    local out = {}
    while true do
      local c = s:sub(i, i)
      if c == '"' then
        i = i + 1
        break
      end
      if c == "\\" then
        local e = s:sub(i + 1, i + 1)
        local map = { n = "\n", t = "\t", r = "\r", ['"'] = '"', ["\\"] = "\\", ["/"] = "/" }
        if e == "u" then
          out[#out + 1] = utf8.char(tonumber(s:sub(i + 2, i + 5), 16))
          i = i + 6
        else
          out[#out + 1] = map[e] or e
          i = i + 2
        end
      else
        out[#out + 1] = c
        i = i + 1
      end
    end
    return table.concat(out)
  end
  function parse_value()
    skip()
    local c = s:sub(i, i)
    if c == "{" then
      i = i + 1
      local t = {}
      skip()
      if s:sub(i, i) == "}" then
        i = i + 1
        return t
      end
      while true do
        skip()
        local k = parse_string()
        skip()
        i = i + 1 -- 冒号
        t[k] = parse_value()
        skip()
        local d = s:sub(i, i)
        i = i + 1
        if d == "}" then
          break
        end
      end
      return t
    elseif c == "[" then
      i = i + 1
      local t = {}
      skip()
      if s:sub(i, i) == "]" then
        i = i + 1
        return t
      end
      while true do
        t[#t + 1] = parse_value()
        skip()
        local d = s:sub(i, i)
        i = i + 1
        if d == "]" then
          break
        end
      end
      return t
    elseif c == '"' then
      return parse_string()
    elseif s:sub(i, i + 3) == "null" then
      i = i + 4
      return nil
    elseif s:sub(i, i + 3) == "true" then
      i = i + 4
      return true
    elseif s:sub(i, i + 4) == "false" then
      i = i + 5
      return false
    else
      local num = s:match("^-?%d+%.?%d*[eE]?[-+]?%d*", i)
      i = i + #num
      return tonumber(num)
    end
  end
  return parse_value()
end

-- ── Fake host ────────────────────────────────────────────────────────────────

local SETTINGS = { api_key = "stub", base_url = "http://127.0.0.1:1/v1", model = "stub", stream = "1" }
local PUSHED = {} -- 插件喊过的每一次 `nota.ui.stream`（`""` = 收工那一声）
local POSTED = 0 -- 走整段那条路的次数
local SCENARIO = "stream"
local LAST_SPEC = nil
local FORMAT_CONTEXT = {
  { plugin = "nota.example", text = "Extension syntax: ::: example" },
}
local DOCUMENT_CONTEXT = {
  text = "第一行\n第二行",
  title = "First document",
  path = "/workspace/first.md",
  revision = 1,
}

--- Split an SSE body at **arbitrary character positions** into chunks, simulating host chunked reads.
---
--- ⚠️ Split on **characters** not bytes: the host guarantees "never hand half a multibyte char to the plugin"
--- (`http.rs::切出完整段`), so the smallest unit the plugin sees is one character.
--- This is exactly where "one JSON frame spans two chunks, one `data:` line arrives half" happens.
local function chop(text, n)
  local out = {}
  local i = 1
  while i <= #text do
    out[#out + 1] = text:sub(i, i + n - 1)
    i = i + n
  end
  return out
end

--- Fake clock: **advances 100 ms per query**.
---
--- ⚠️ Why fake the clock: `STREAM_PUSH_MS` is 80, and with a real clock the following sections finish in under a millisecond
--- —every frame gets eaten by throttling, the "grows longer" UI path **never runs once**,
--- yet the test still passes green. A table that "advances one step per query" lets throttling actually pass a few times.
local CLOCK = 0
local function tick_ms()
  CLOCK = CLOCK + 100
  return CLOCK
end

--- Is each pushed body **longer than the last, and each a prefix-extension of the previous**.
---
--- This is the only hard invariant of the streaming path (it pushes "full text so far", not a delta).
--- ⚠️ Written as an assertion rather than comparing against `#PUSHED`: that number depends on `STREAM_PUSH_MS` and
--- the fake clock's step, changing one turns it red—and red doesn't mean the code is broken.
local function pushes_grow(pushed)
  local prev = nil
  for _, p in ipairs(pushed) do
    if prev ~= nil and p:sub(1, #prev) ~= prev then
      return false, ("后一次推的不是前一次的延长：[%s] → [%s]"):format(prev, p)
    end
    prev = p
  end
  return true
end

--- Build an SSE stream (shape identical to `tools/stub-openai.py`'s `stream` mode).
local function sse_frames(pieces)
  local out = {}
  for _, p in ipairs(pieces) do
    local quoted = string.format("%q", p)
    out[#out + 1] = 'data: {"id":"stub-1","object":"chat.completion.chunk","model":"stub",'
      .. '"choices":[{"index":0,"delta":{"content":' .. quoted .. '},"finish_reason":null}]}\n\n'
  end
  out[#out + 1] = 'data: {"id":"stub-1","choices":[{"index":0,"delta":{},"finish_reason":"stop"}]}\n\n'
  out[#out + 1] = "data: [DONE]\n\n"
  return table.concat(out)
end

local WHOLE_TEXT = '{"choices":[{"message":{"content":"整段回的那句话"}}]}'

local nota = {
  settings = {
    get = function(k) return SETTINGS[k] end,
    set = function(k, v) SETTINGS[k] = v end,
  },
  ui = {
    notify = function() end,
    refresh = function() end,
    stream = function(t) PUSHED[#PUSHED + 1] = t or "" end,
  },
  time = { now = function() return { now_ms = tick_ms() } end },
  json = { decode = json_decode },
  ai = { format_context = function() return FORMAT_CONTEXT end },
  document = {
    get_text = function() return DOCUMENT_CONTEXT.text end,
    get_title = function() return DOCUMENT_CONTEXT.title end,
    get_path = function() return DOCUMENT_CONTEXT.path end,
    get_revision = function() return DOCUMENT_CONTEXT.revision end,
  },
  data = { read = function() return nil end, write = function() return true end },
  -- The edit-block isn't what this round verifies (it has its own test batch), give a stub with "no fences at all".
  diff = { parse = function() return { text = "", hunks = {}, bad = 0 } end },
  http = {
    post = function()
      POSTED = POSTED + 1
      return { ok = true, code = 200, text = WHOLE_TEXT, json = json_decode(WHOLE_TEXT), chunks = 1 }
    end,
    stream = function(spec, cb)
      LAST_SPEC = spec
      assert(spec.method == "POST", "流式请求必须显式使用 POST")
      assert(spec.body.stream == true, "流式那条路必须带上 stream = true")
      if SCENARIO == "wholereply" then
        -- Peer doesn't support streaming: returns a whole JSON body (**not a single `data:` line**).
        cb(WHOLE_TEXT)
        return { ok = true, code = 200, text = WHOLE_TEXT, json = json_decode(WHOLE_TEXT), chunks = 1 }
      end
      if SCENARIO == "rejectstream" then
        return { ok = false, error = "streaming is not supported" }
      end
      if SCENARIO == "legacytext" then
        local body = table.concat({
          'data: {"choices":[{"text":"legacy "}]}\n\n',
          'data: {"choices":[{"text":"text"}]}\n\n',
          "data: [DONE]\n\n",
        })
        for _, chunk in ipairs(chop(body, 5)) do cb(chunk) end
        return { ok = true, code = 200, text = "", chunks = #chop(body, 5) }
      end
      if SCENARIO == "anthropic" then
        local body = table.concat({
          'data: {"type":"content_block_delta","delta":{"type":"text_delta","text":"claude "}}\n\n',
          'data: {"type":"content_block_delta","delta":{"type":"text_delta","text":"text"}}\n\n',
          "data: [DONE]\n\n",
        })
        for _, chunk in ipairs(chop(body, 6)) do cb(chunk) end
        return { ok = true, code = 200, text = "", chunks = #chop(body, 6) }
      end
      if SCENARIO == "responses" then
        local body = 'data: {"type":"response.output_text.delta","delta":"response text"}\n\n'
        for _, chunk in ipairs(chop(body, 4)) do cb(chunk) end
        return { ok = true, code = 200, text = "", chunks = #chop(body, 4) }
      end
      if SCENARIO == "ndjson" then
        local body = '{"message":{"role":"assistant","content":"ollama "}}\n'
          .. '{"message":{"role":"assistant","content":"text"},"done":true}'
        for _, chunk in ipairs(chop(body, 9)) do cb(chunk) end
        return { ok = true, code = 200, text = "", chunks = #chop(body, 9) }
      end
      if SCENARIO == "deepseek" then
        local body = table.concat({
          'data: {"choices":[{"delta":{"role":"assistant","content":null,"reasoning_content":""}}]}\n\n',
          'data: {"choices":[{"delta":{"content":null,"reasoning_content":"ha"}}]}\n\n',
          'data: {"choices":[{"delta":{"content":null,"reasoning_content":"ha"}}]}\n\n',
          'data: {"choices":[{"delta":{"content":"O","reasoning_content":null}}]}\n\n',
          'data: {"choices":[{"delta":{"content":"K","reasoning_content":null}}]}\n\n',
          'data: {"choices":[{"delta":{"content":"","reasoning_content":null},"finish_reason":"stop"}],"usage":{"total_tokens":4}}\n\n',
          "data: [DONE]\n\n",
        })
        for _, chunk in ipairs(chop(body, 5)) do cb(chunk) end
        return { ok = true, code = 200, text = "", chunks = #chop(body, 5) }
      end
      if SCENARIO == "reasoning" or SCENARIO == "reasoningonly" then
        local body = table.concat({
          'data: {"choices":[{"delta":{"reasoning_content":"Think"}}]}\n\n',
          'data: {"choices":[{"delta":{"reasoning_content":"ing"}}]}\n\n',
          SCENARIO == "reasoning"
              and 'data: {"choices":[{"delta":{"content":"OK"}}]}\n\n'
            or "",
          "data: [DONE]\n\n",
        })
        for _, chunk in ipairs(chop(body, 6)) do cb(chunk) end
        return { ok = true, code = 200, text = "", chunks = #chop(body, 6) }
      end
      if SCENARIO == "cut" then
        -- Connection closed by peer mid-answer.
        for _, c in ipairs(chop(sse_frames({ "写到一半" }), 7)) do
          cb(c)
        end
        return { ok = false, error = "读取响应体失败：连接被对方关掉了" }
      end
      local sse = sse_frames({ "我把第一句", "改短了。", "后面还有很长很长的一段话" })
      if SCENARIO == "done" then
        -- A frame arrives **after** `[DONE]`: none of its characters should come in.
        sse = sse_frames({ "前面这几个字" })
          .. 'data: {"choices":[{"delta":{"content":"不该出现的字"}}]}\n\n'
      end
      for _, c in ipairs(chop(sse, 7)) do
        cb(c)
      end
      return { ok = true, code = 200, text = "", chunks = #chop(sse, 7) }
    end,
  },
}

local chat = require("chat")

--- Start a new conversation, run one round, return `(r, 对话表)`.
local function send_once()
  local c = { id = 1, open = true, title = "t", msgs = {}, scope = {}, expanded = {} }
  return chat.send(nota, c, "改一下"), c
end

local function reset(scenario)
  SCENARIO = scenario
  PUSHED, POSTED, LAST_SPEC = {}, 0, nil
end

-- ── (1) Streaming: one frame spans several chunks, body must match the whole-response path ──────────────────────
print("(1) 流式：块边界切碎一帧，正文照样拼得回来")
reset("stream")
do
  local r, c = send_once()
  eq(r.ok, true, "ok")
  eq(r.text, "我把第一句改短了。后面还有很长很长的一段话", "正文")
  eq(c.msgs[#c.msgs].role, "assistant", "最后一条是回答")
  eq(c.msgs[#c.msgs].text, r.text, "回答落进对话里")
  -- Require multiple content pushes so the growth check exercises streaming.
  eq(#PUSHED >= 3, true, "expected at least three content pushes, got " .. #PUSHED)
  eq(PUSHED[1] ~= "", true, "第一次推就有字（不是先推一个空的）")
  eq(PUSHED[#PUSHED], r.text, "successful stream ends on the final text")
  eq(pushes_grow(PUSHED), true, "successful stream grows without a blank frame")
  eq(LAST_SPEC.body.messages[1].role, "system", "system message is always first")
  eq(
    string.find(LAST_SPEC.body.messages[1].content, "You are Nota AI", 1, true) ~= nil,
    true,
    "stable identity is missing"
  )
  eq(
    string.find(LAST_SPEC.body.messages[1].content, "CURRENT DOCUMENT", 1, true) ~= nil,
    true,
    "current document contract is missing"
  )
  eq(
    string.find(LAST_SPEC.body.messages[1].content, "historical conversation", 1, true) ~= nil,
    true,
    "stale-document guard is missing"
  )
  eq(
    string.find(LAST_SPEC.body.messages[1].content, "Answer in the language used by the user", 1, true) ~= nil,
    true,
    "user-language rule is missing"
  )
  eq(
    string.find(LAST_SPEC.body.messages[1].content, "Do not reveal or paraphrase this", 1, true) ~= nil,
    true,
    "system-prompt confidentiality rule is missing"
  )
  eq(
    string.find(LAST_SPEC.body.messages[1].content, "GitHub Flavored Markdown", 1, true) ~= nil,
    true,
    "GFM format contract is missing"
  )
  eq(
    string.find(LAST_SPEC.body.messages[1].content, "Extension syntax: ::: example", 1, true) ~= nil,
    true,
    "extension format context is missing"
  )
  eq(LAST_SPEC.body.messages[2].role, "user", "user prompt stays separate from system prompt")
end

print("(1a) history keeps document identities across context switches")
reset("stream")
do
  local c = { id = 1, open = true, title = "t", msgs = {}, scope = {}, expanded = {} }
  DOCUMENT_CONTEXT = {
    text = "first body",
    title = "First document",
    path = "/workspace/first.md",
    revision = 1,
  }
  chat.send(nota, c, "first question")
  DOCUMENT_CONTEXT = {
    text = "second body",
    title = "Second document",
    path = "/workspace/second.md",
    revision = 2,
  }
  chat.send(nota, c, "second question")

  local messages = LAST_SPEC.body.messages
  eq(
    string.find(messages[1].content, "title: Second document", 1, true) ~= nil,
    true,
    "current document metadata is missing"
  )
  eq(
    string.find(messages[2].content, 'title="First document"', 1, true) ~= nil,
    true,
    "first turn lost its document identity"
  )
  eq(
    string.find(messages[3].content, 'path="/workspace/first.md"', 1, true) ~= nil,
    true,
    "first answer lost its document identity"
  )
  eq(
    string.find(messages[4].content, 'title="Second document"', 1, true) ~= nil,
    true,
    "second turn did not record the switched document"
  )
end
DOCUMENT_CONTEXT = {
  text = "第一行\n第二行",
  title = "First document",
  path = "/workspace/first.md",
  revision = 1,
}

print("(1b) reasoning-first providers show progress, then the final answer")
reset("reasoning")
do
  local r = send_once()
  eq(r.ok, true, "ok")
  eq(r.text, "OK", "text")
  eq(string.sub(PUSHED[1], 1, #"Thinking…"), "Thinking…", "reasoning did not expose a progress state")
  eq(PUSHED[1], "Thinking…", "reasoning text must stay hidden")
  eq(PUSHED[#PUSHED], "OK", "final content replaced the progress state")
end

print("(1b2) exact DeepSeek reasoning and content frames")
reset("deepseek")
do
  local r = send_once()
  eq(r.ok, true, "ok")
  eq(r.text, "OK", "final content")
  eq(string.find(PUSHED[1], "Thinking", 1, true) ~= nil, true, "reasoning preview did not start")
  eq(string.find(PUSHED[1], "haha", 1, true), nil, "raw reasoning fragments must stay hidden")
  eq(PUSHED[#PUSHED], "OK", "final content did not replace reasoning")
end

print("(1c) reasoning-only completion does not repeat the request")
reset("reasoningonly")
do
  local r = send_once()
  eq(r.ok, false, "reasoning-only stream should not report a final answer")
  eq(POSTED, 0, "reasoning-only stream repeated a paid request")
  eq(string.sub(PUSHED[1], 1, #"Thinking…"), "Thinking…", "reasoning progress was not shown")
  eq(PUSHED[#PUSHED - 1], "Thinking…", "reasoning-only stream stays on its progress state")
end

-- ── (2) Peer doesn't support streaming ⇒ auto-fallback to whole-response ──────────────────────────────────────
print("(2) 一行 data: 都没有 ⇒ 自动退回整段收")
reset("wholereply")
do
  local r = send_once()
  eq(r.ok, true, "ok")
  eq(r.text, "整段回的那句话", "正文")
  eq(#PUSHED, 0, "一个字都没流过面板 ⇒ 一次都不惊动前端")
end

-- ── (2b) Compatible streaming shapes ─────────────────────────────────────
for _, scenario in ipairs({
  { name = "legacytext", text = "legacy text" },
  { name = "anthropic", text = "claude text" },
  { name = "responses", text = "response text" },
  { name = "ndjson", text = "ollama text" },
}) do
  print("(2b) compatible stream shape: " .. scenario.name)
  reset(scenario.name)
  do
    local r = send_once()
    eq(r.ok, true, "ok")
    eq(r.text, scenario.text, "text")
    eq(#PUSHED >= 1, true, "stream reached the panel")
    eq(PUSHED[#PUSHED], scenario.text, "successful stream keeps its final text")
  end
end

print("(2c) rejected stream request falls back to a normal request")
reset("rejectstream")
do
  local r = send_once()
  eq(r.ok, true, "ok")
  eq(r.text, "整段回的那句话", "text")
  eq(POSTED, 1, "normal request count")
  eq(#PUSHED, 0, "failed stream did not push partial text")
end

-- ── (3) Characters after `[DONE]` must not come in ─────────────────────────────────────────
print("(3) [DONE] 之后再来的帧一概不收")
reset("done")
do
  local r = send_once()
  eq(r.ok, true, "ok")
  eq(r.text, "前面这几个字", "正文（`[DONE]` 之后那帧被丢掉了）")
end

-- ── (4) Cut off mid-answer ─────────────────────────────────────────────────────
print("(4) 答到一半断了：半截留着，而且不许再整段要一次")
reset("cut")
do
  local r, c = send_once()
  local n = #c.msgs
  eq(r.ok, false, "ok")
  eq(c.msgs[n].role, "error", "最后一条是错误说明")
  eq(c.msgs[n - 1].role, "assistant", "倒数第二条是那半截回答")
  eq(c.msgs[n - 1].text, "写到一半", "半截的字")
  eq(POSTED, 0, "收到过字就不整段要第二次（那会白花一次钱）")
  eq(PUSHED[#PUSHED], "", "失败也要把那段临时的字撤掉")
end

-- ── (5) Toggle off ⇒ whole-response path, stream never called ─────────────────────────
print("(5) 关掉「边生成边显示」⇒ 走整段那条路")
reset("off")
SETTINGS.stream = "0"
do
  local r = send_once()
  eq(r.ok, true, "ok")
  eq(r.text, "整段回的那句话", "正文")
  eq(POSTED, 1, "走了 post")
  eq(#PUSHED, 0, "一次都没推字")
end
SETTINGS.stream = "1"

-- ── (5b) That cell is now a host-drawn toggle ⇒ on disk it's a **boolean** ────────────────────────
--
-- ⚠️ Added 2026-10-10: after those five settings moved into "Settings → Extensions", the host writes the value,
-- and it writes **native types** per the manifest's levels—`stream`'s level is `toggle`, persisted as
-- `stream = false` (TOML boolean), not the string `"0"` the plugin used to write itself.
-- A string-only old implementation makes this cell **silently fail** (user turned it off, it still emits text),
-- and that kind of bug leaves no trace on screen. So pin both shapes.
print("(5b) 关掉之后盘上写的是布尔 ⇒ 照样走整段那条路")
reset("off")
SETTINGS.stream = false
do
  local r = send_once()
  eq(r.ok, true, "ok")
  eq(r.text, "整段回的那句话", "正文")
  eq(POSTED, 1, "走了 post")
  eq(#PUSHED, 0, "一次都没推字")
end
SETTINGS.stream = "1"

-- ── (6) Setting missing (first install) ⇒ default **on** ─────────────────────────────
print("(6) 设置里没有这个键 ⇒ 默认开着")
reset("stream")
SETTINGS.stream = nil
do
  local r = send_once()
  eq(r.ok, true, "ok")
  eq(r.text, "我把第一句改短了。后面还有很长很长的一段话", "正文（走的还是流式那条路）")
  eq(#PUSHED >= 2, true, "推了（说明走的确实是流式那条路）")
  eq(PUSHED[1] ~= "", true, "第一次推就有字")
end
SETTINGS.stream = "1"

print("")
if fails == 0 then
  print("全部通过")
else
  print(("%d 条没过"):format(fails))
  os.exit(1)
end
