-- The **diff-preview half** of the Git plugin (split out of `main.lua` on 2026-09-29).
--
-- The only reason for splitting: `main.lua` reached 997 lines, leaving just three lines below this repo's hard limit
-- of 1000 (`docs/09` §4), and per the user's new rule from 2026-09-29
-- ("don't make every code file 1000 lines, 998 lines like that... e.g. 300, 500, 800, split by function")
-- it should have been split anyway. **Not a single byte of content changed**, it just moved.
--
-- # Where the seam is
--
-- "**Translate git output into something the panel can draw**" is a self-contained block: it only takes
-- `nota` and a diff text, returns a list of content blocks, and touches no selection state. What stays in `main.lua`
-- is the other half — **commit tree, change list, commands, lifecycle** — which reads/writes `picked` /
-- `compared` / `show_graph`, the "where the user clicked" state.
--
-- ⚠️ `why_of` / `run_diff` / `diff_section` are **also used by the commit-tree half**
-- (in `bond_action` / `review_blocks`), so after moving them here they must be taken from `M`
-- — `main.lua` has an alias at the top that maps the original names back, so no call site changed.
--
-- ⚠️ Same approach as `plugins/stats/*.lua` (`require`, multi-file plugin,
-- `docs/12` §5.9): **variable names are all ASCII**, Chinese only in comments and strings.
--
-- ⚠️ This file **does not know `nota`'s globals**: `nota` is always passed in as a parameter, `T` goes through `bind_text`
-- (module-level strings shouldn't wait for `nota` anyway, same as the block at the top of `main.lua`).

local M = {}

--- Text getter. Returns input as-is by default — module-level strings shouldn't wait for `nota`.
local T = function(s) return s end

--- Wire in the real getter. `main.lua` is called in `on_load` (that's when `nota` becomes available).
function M.bind_text(f)
  T = f
end

-- ── Diff preview (added 2026-09-25, context completed 2026-09-26) ─────────────────────
--
-- The user wanted "**red/green text to mark deletions vs additions**" (2026-09-25),
-- and on 2026-09-26 specified "**follow the shape of Folio's Git extension**" — color each line by category
-- (added / removed / `@@` hunk header / file info), context lines uncolored
-- (`extensions/git/fo-git-panel-diff.c`). So we take the **full** unified diff:
-- file headers, `@@`, context, additions/removals — reads like the terminal output in one screen.
--
-- Red/green is drawn by the host (`kind = "diff"` + `op` on lines), translation is in `nota.diff.parse_unified`
-- (host) — that side wrestles with "which line is a file header, which is removed content" (a real diff can
-- contain body lines like `--- 分隔线` that look like file headers); covered by test cases, see `docs/13` §8.5.
--
-- ⚠️ `show_diff` is a **module-level** display toggle, not data: the rule above "deliberately cache no git
-- data" means don't store git output (storing it would show changes from minutes ago), whereas "whether to draw the diff"
-- persisting across panel close/reopen is exactly what the user expects.

--- Max lines to draw per diff (per file / total).
--
-- Three reasons: the panel is only 260px wide (too much is a wall of red/green, user still has to scroll), the host caps
-- content blocks at 200 items (`ui.rs::面板节点上限`), and **context lines also count** —
-- git includes 3 lines of context around each change by default (we explicitly pass `-U3`), so a small change is a dozen lines;
-- the budget must be counted in **drawn lines**, not "red/green lines". Splitting one block per file
-- also guarantees we never hit the host's cap.
local MAX_PER_FILE = 80
local MAX_TOTAL = 200

--- "Whether to draw the diff". ⚠️ It's a **display toggle, not data** — the rule at the top of `main.lua`
--- "deliberately cache no git data" means don't store git output (storing it would show changes from minutes ago),
--- whereas "whether to draw the diff" persisting across panel close/reopen is exactly what the user expects.
---
--- ⚠️ State lives in **this module**; `main.lua` only reads/writes it via `M.show()` / `M.toggle()` —
--- two copies would cause "button says Hide but panel draws nothing".
local show_diff = true

--- Whether the diff is currently drawn.
function M.show()
  return show_diff
end

--- Toggle and return the new value (used by the `toggle_diff` command).
function M.toggle()
  show_diff = not show_diff
  return show_diff
end

--- The message to show when a git call fails. `what` is the command name ("git diff").
--
-- ⚠️ Don't write `r.stderr ~= "" and r.stderr or "…"`: in Lua an empty string is **truthy**,
-- so that form returns an empty string when stderr is empty, swallowing the reason. (Hit this once,
-- Leave this comment here; don't move it.)
local function why_of(r, what)
  if r.stderr == nil or r.stderr == "" then
    return T("%s exited with a non-zero status", what)
  end
  return r.stderr
end

--- Run a git command (the shared part of the diff path): return text on success, `(nil, 原因)` on failure.
--
-- ⚠️ `--no-color` and `-U3` are **required for every diff command**, so they're written here directly:
-- `-U3` is git's default context line count; it's spelled out because **what's shown in the UI depends on it**
-- (which changed lines are adjacent to which), and the default can be overridden by config such as `diff.context`
-- —then "how many context lines the panel shows" becomes "depends on the user's git config",
-- and two people opening the same repo see different things.
--
-- ⚠️ Path escaping (`core.quotePath`) is already handled uniformly by the host in `run_git`,
-- so no need to handle it here—otherwise Chinese filenames appear as a string of `\344\270\255` in the diff.
local function run_diff(nota, argv)
  local full = { argv[1], "--no-color", "-U3" }
  for i = 2, #argv do
    full[#full + 1] = argv[i]
  end
  local r = nota.git.run(full)
  if r.ok then
    return r.stdout
  end
  return nil, why_of(r, "git diff")
end

--- Fetch the diff of "working tree vs last commit" once. Returns `(文本, 错因)`.
--
-- ⚠️ Use `HEAD`, not bare `diff`: bare `git diff` is "working tree vs index", whereas this
-- panel's "Commit…" button runs `add -A` first—once staged, bare diff is empty,
-- and the user sees "the change list clearly has entries, but the diff shows nothing".
-- `HEAD` includes both staged and unstaged changes.
-- When the repo has no first commit yet, `HEAD` doesn't exist (git reports "ambiguous argument 'HEAD'"),
-- so fall back to bare diff—at that point the index can't have anything either, so the two are equivalent.
--
-- ⚠️ **Do not** rewrite as `nota.git.diff(false)`: that helper's argv is hardcoded in
-- `lua/api/git.rs` (only `--no-color` and optional `--cached`), and can't take `HEAD`.
local function get_diff(nota)
  local text = run_diff(nota, { "diff", "HEAD" })
  if text then
    return text
  end
  return run_diff(nota, { "diff" })
end

--- The diff blocks: one heading per file + one unified diff block (including context and file headers).
--
-- `text` is the **already-fetched** diff text (the fetching step is on the `get_diff` / `run_diff`
-- side; here we only translate it into content blocks).
-- `cmd` = "which command to run in the terminal to see everything". It feeds the two truncation hints below—
-- ⚠️ Since 2026-09-26 it's a **parameter** rather than hardcoded `git diff HEAD`: the pair clicked from the commit tree
-- must say `git diff 甲 乙`, otherwise following the hint yields something different.
-- `untracked` = number of untracked files in the change list. **They are not in `git diff HEAD`**
-- (git doesn't know them yet); without a note, "there's a new file in the list but it's missing from the diff"
-- looks like a bug. Historical diffs don't have this problem (pass 0).
local function diff_blocks(nota, text, cmd, untracked)
  local files = nota.diff.parse_unified(text)
  local blocks = {}

  -- Count the total lines first: counting after an early break is incomplete, and "how many lines total" is exactly
  -- the user's basis for deciding "should I go look in the terminal".
  local total = 0
  for _, f in ipairs(files) do
    total = total + #f.lines
  end

  local drawn, skipped = 0, 0
  for i, f in ipairs(files) do
    -- ⚠️ Once the global quota is used up, **stop opening more**. Originally it was "keep opening, just don't draw lines",
    -- but then in a repo with many changes (Nota itself), the next forty files all became
    -- a title + one line "N more lines not drawn" — that block of stubs is longer than a single sentence and useless.
    if drawn >= MAX_TOTAL then
      skipped = #files - i + 1
      break
    end

    local title = f.path
    if f.added then
      title = title .. T("(new file)")
    elseif f.deleted then
      title = title .. T("(deleted)")
    end
    blocks[#blocks + 1] = { kind = "heading", text = title }

    -- ⚠️ As of 2026-09-26 there is **no more "no lines to draw" tier**. Previously binary files and files with only
    -- mode changes drew a line "no lines to draw" here; now they also have three lines to show
    -- (`diff --git` / `index` / `Binary files … differ`), and "this can't be compared line by line"
    -- is exactly what git's own message says — it's more accurate than us writing another Chinese sentence, and no translation needed.
    local items, per = {}, 0
    for _, line in ipairs(f.lines) do
      if drawn < MAX_TOTAL and per < MAX_PER_FILE then
        items[#items + 1] = { op = line.op, text = line.text }
        drawn, per = drawn + 1, per + 1
      end
    end
    if #items > 0 then
      blocks[#blocks + 1] = { kind = "diff", items = items }
    end
    if per < #f.lines then
      blocks[#blocks + 1] = {
        kind = "text",
        tone = "muted",
        text = T("(%d more lines from this file are not drawn)", #f.lines - per),
      }
    end
  end

  if #files == 0 then
    blocks[#blocks + 1] = { kind = "text", tone = "muted", text = T("There is no diff to show.") }
  elseif skipped > 0 then
    blocks[#blocks + 1] = {
      kind = "text",
      tone = "muted",
      text = T("(The diff is too long: %d lines in total, the first %d are drawn here, and %d files are not drawn. Run `%s` in a terminal to see all of it.)",
        total,
        drawn,
        skipped,
        cmd
      ),
    }
  elseif total > drawn then
    blocks[#blocks + 1] = {
      kind = "text",
      tone = "muted",
      text = T("(%d diff lines in total; the first %d are drawn here. Run `%s` in a terminal to see all of them.)",
        total,
        drawn,
        cmd
      ),
    }
  end

  if untracked > 0 then
    blocks[#blocks + 1] = {
      kind = "text",
      tone = "muted",
      text = T("%d more untracked files are not in the diff — git's diff only covers tracked files; once they are committed they will show up here.",
        untracked
      ),
    }
  end

  return blocks
end

--- A "titled diff": title + color legend + that one diff.
---
--- Three places draw the same layout (the working-tree one, the historical pair, the editor one), so write it
--- once. ⚠️ That color legend **must be stated every time**: after switching to another pair of commits you still see the same red/green/blue
--- gray, and nowhere else in the UI explains them.
---
--- ⚠️ **Must come after `diff_blocks`**: that one is `local function`; if written before it, the
--- `diff_blocks(...)` here gets compiled as a **global** lookup — loading still succeeds, but drawing a diff reports
--- "attempt to call a nil value". Hit on 2026-09-26 when running real code with a fake host.
local function diff_section(nota, title, text, why, cmd, untracked)
  local out = {
    { kind = "heading", text = title },
    { kind = "text", tone = "muted", text = T("(red = removed, green = added, blue = where, grey = file info)") },
  }
  if not text then
    out[#out + 1] = { kind = "text", tone = "warn", text = T("Could not get the diff: %s", why) }
  else
    for _, b in ipairs(diff_blocks(nota, text, cmd, untracked)) do
      out[#out + 1] = b
    end
  end
  return out
end

-- ── Exports ──────────────────────────────────────────────────────────────────
--
-- ⚠️ These four lines **must be last**: the `local function` above are written in "who calls whom" order
-- (`diff_section` calls `diff_blocks`; if written before it, it gets compiled as a **global** lookup — loading still succeeds,
-- but drawing a diff reports "attempt to call a nil value", hit on 2026-09-26).
-- Putting the exports at the end of the file leaves that order untouched.

M.why_of = why_of
M.run_diff = run_diff
M.get_diff = get_diff
M.diff_blocks = diff_blocks
M.diff_section = diff_section

return M
