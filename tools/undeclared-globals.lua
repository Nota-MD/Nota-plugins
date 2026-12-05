-- No undeclared-assignment names allowed in plugins (check each `.lua` file separately).
--
-- Usage (from repo root):
--
-- ```sh
-- podman exec -u 1000 -w "$PWD" tauri-dev lua tools/undeclared-globals.lua plugins/git/main.lua
-- ```
--
-- Exit code: 0 = clean; 1 = this file has undeclared-assignment names (with line numbers listed).
--
-- # Why this exists
--
-- 2026-10-09 user screenshot (`attempt to get length of a nil value (global 'picked')`):
-- 2026-09-29 when splitting `diff.lua`, `show_diff` / `show_graph` / `picked` / `compared`
-- four module-level `local` declarations in the same block were deleted wholesale. **Undeclared names are not syntax errors**
-- — it's just a global assignment, and one plugin has one Lua state, so names can't collide with others; reads and writes all work.
-- So this bug **survived ten days**, surfacing when the user opened the commit tree and `#nil` threw immediately.
--
-- The runtime half is covered by `tools/git-panel-test.lua` (it actually runs `on_load` and panel rendering);
-- this one covers the **static half**: whether the name has a `local` in the source.
--
-- # Criteria (state its boundaries clearly; don't treat it as a full Lua analyzer)
--
-- Scan lines like `^%s*名字 =` (not followed by `=`, excluding `==`), with three filters:
--
-- 1. **Not inside `{}`**. In Lua, `{` can only be a table constructor (code blocks use `do…end`),
-- so lines with depth > 0 are fields, not statements—whole swaths of fields like `kind = "text"`
-- are filtered out this way.
-- 2. The name is `local`'d in the **same file** (`local a, 名字` / `local 名字 = …` /
-- `local function 名字`) **or** is a function parameter—then it passes; **no scope checking**.
-- 3. Not a Lua keyword (the `for` / `if` / `return` faces).
--
-- ⚠️ So it's **loose**: a name `local`'d in another function won't be reported when written as a global here.
-- Loose is intentional—better to miss than to write a Lua lexer just to catch one case. It's
-- **sufficient** for the 2026-10-09 "whole declaration block gone" bug (in that case all three `local` are absent from the whole file).
-- ⚠️ It does not check **reads** of undeclared globals (that requires runtime; see the `git-panel-test.lua` line above).

local path = arg and arg[1]
if not path or path == "" then
  io.stderr:write("用法：lua tools/undeclared-globals.lua <某个 .lua 文件>\n")
  os.exit(2)
end

local fh = io.open(path, "r")
if not fh then
  io.stderr:write("读不到 " .. path .. "\n")
  os.exit(2)
end

--- Lua keywords (`local if = …` is itself invalid syntax, but don't let it into the "declared" table).
local KEYWORDS = {
  ["and"] = true, ["break"] = true, ["do"] = true, ["else"] = true,
  ["elseif"] = true, ["end"] = true, ["false"] = true, ["for"] = true,
  ["function"] = true, ["goto"] = true, ["if"] = true, ["in"] = true,
  ["local"] = true, ["nil"] = true, ["not"] = true, ["or"] = true,
  ["repeat"] = true, ["return"] = true, ["then"] = true, ["true"] = true,
  ["until"] = true, ["while"] = true,
}

local declared = {}
local assigns = {} -- { line = 行号, name = 名字 }
local depth = 0    -- 当前在几层 `{}` 里

local function note_declared(snippet)
  for name in snippet:gmatch("([A-Za-z_][A-Za-z0-9_]*)") do
    declared[name] = true
  end
end

--- Reduce this line to "code only": strip strings and comments (table fields and assignments hide behind
--- those two things; only after stripping can the remaining parentheses be counted correctly).
--- ⚠️ Strings here **cannot span lines** (only long strings in Lua can, and plugins in this repo never write
--- `{}` into long strings)—so per-line processing is sufficient.
local function strip(code)
  return (code:gsub('"[^"]*"', '""'):gsub("'[^']*'", "''"):gsub("%-%-.*$", ""))
end

local line_no = 0
for line in fh:lines() do
  line_no = line_no + 1
  local code = strip(line)

  -- Declarations: `local function 名字` / `local 名字 [, 名字…] [= …]`, plus parameter lists.
  local fname = code:match("^%s*local%s+function%s+([A-Za-z_][A-Za-z0-9_]*)")
  if fname then
    note_declared(fname)
  else
    local names = code:match("^%s*local%s+(.-)=") or code:match("^%s*local%s+(.+)$")
    if names then
      note_declared(names)
    end
  end
  for params in code:gmatch("function%s*[%w_.:]*%s*%((.-)%)") do
    note_declared(params)
  end

  -- Assignments: `名字 =`, not followed by `=` (that can only be `==`). `名字.字段 =` and
  -- `名字[键] =` don't match (the name isn't immediately followed by an equals sign).
  local target, rest = code:match("^%s*([A-Za-z_][A-Za-z0-9_]*)%s*=(.*)$")
  if depth == 0 and target and rest:sub(1, 1) ~= "=" and not KEYWORDS[target] then
    assigns[#assigns + 1] = { line = line_no, name = target }
  end

  for _ in code:gmatch("{") do
    depth = depth + 1
  end
  for _ in code:gmatch("}") do
    depth = depth - 1
  end
end
fh:close()

local bad = {}
for _, a in ipairs(assigns) do
  if not declared[a.name] then
    bad[#bad + 1] = a
  end
end

if #bad == 0 then
  print("ok   " .. path)
  os.exit(0)
end

print("FAIL " .. path .. " —— 这些名字没声明就赋值（成了全局）")
for _, a in ipairs(bad) do
  print(("       第 %d 行：`%s = …`"):format(a.line, a.name))
end
print("       改成 `local " .. bad[1].name .. "` 再赋（模块级状态要写在文件顶上）")
os.exit(1)
