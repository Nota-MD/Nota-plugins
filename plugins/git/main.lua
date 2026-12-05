-- Git version control plugin.
--
-- Host API: see docs/13-lua-api.md. This plugin is the **living example** for that doc:
-- if you want to know "how exactly is a plugin written", reading this file is enough.
--
-- Design stance (consistent with Folio's git extension): **not a git replacement**.
-- Only the few things most used when writing docs — view changes, compare diffs, commit.
-- Branch management, rebase, interactive staging: users are better off doing these in a terminal than clicking in Nota.
--
-- ── Panel content (landed 2026-09-24) ────────────────────────────────────────────
--
-- `render` is **re-run on every pull** (the host side has a test case pinning this), so inside it
-- just ask git for status directly — **do not** compute it once in `on_load` and store it: that way the UI
-- would keep showing the changes "at the moment the app started", and it would look correct.
--
-- ⚠️ Declarations (`register_panel` / `register_menu`) and content are **two separate paths**:
-- the former runs only once at load and is read by the host on demand; the latter is called fresh on every read. Mixing them is BUG-13.
--
-- ── Diff preview (landed 2026-09-25) ────────────────────────────────────────────
--
-- "Mark red/green, mark which lines were deleted and which added". **Red/green is drawn by the host**
-- (Per-line `.diff-del` in `kind = "diff"`, outer `.panel-diff`, those `<pre>` /
-- `.diff-add`, see `styles/diff.css`),
-- This plugin only translates git output into that shape—the translation itself lives in the host's
-- `nota.diff.parse_unified` (`src-tauri/src/lua/api/unified_diff.rs`).
-- The criteria and pitfalls are in the "Diff Preview" section below.
--
-- ⚠️⚠️ **Variable names must be ASCII; Chinese is allowed only in comments and strings.** Non-ASCII identifiers
-- are **syntax errors** (Lua does not recognize those bytes); the symptom is the entire plugin failing to load, with the panel and menu disappearing together.
-- The rules and that regression case are in `docs/11` §Variable Names.

local M = {}

-- ── Text ──────────────────────────────────────────────────────────────────
--
-- `T("原句")` fetches a UI string: the host looks it up by **application language** in `plugin.toml`'s `langs`
-- and picks a `lang/<tag>.toml` (`nota.i18n`); if the entry is missing, the original text is used. **The key is the original text**,
-- ⚠️ **The original text is English** (as of 2026-09-28); translations go only into `lang/zh-CN.toml`—
-- these rules are in `docs/13` §nota.i18n.
--
-- ⚠️ `T` is **rebound once** in `on_load`: `nota` is not available until then (calling it before that
-- only returns the original text, which is correct—module-level strings should not wait for `nota` anyway).
-- ⚠️ In the translation, `%` must be written as `%%` (`T` uses `string.format`).
local T = function(s) return s end

-- ⚠️ **No git data is cached here on purpose**. There used to be a "last status" cache,
-- which was the source of "the panel shows something from a few minutes ago" — ask git fresh every time something is needed,
-- it is a fast command-line program anyway (see the comment in the `panel_content` section).
-- There are only four module-level variables, **all display state** (`show_diff` / `show_graph` /
-- `picked` / `compared`), not a single byte of git output is stored: diffs and trees are queried fresh every time.
-- The one for `show_diff` is in `diff.lua` (it moved with the whole diff block when the file was split), the other three are below.
--
-- ⚠️⚠️ **These three `local` were only restored on 2026-10-09**: on the day `diff.lua` was split, the four declarations were written in the same block
-- and deleted **as a whole block** (only `show_diff` should have moved with it). An undeclared name is not a syntax error, just a
-- global assignment — one Lua state per plugin, so the name cannot collide with others, and thus this bug **survived for ten days**: when the user opens
-- the commit tree, `picked` was never initialized, and `#nil` threw `attempt to get length of a nil value
-- (global 'picked')`。教训：`local` without erroring, leaving only a global that happens to be nil — so all three
-- are given initial values; the two automated checks are `tools/git-panel-test.lua` and `tools/undeclared-globals.lua`.
local show_graph = false
local picked = {}
local compared = nil

-- ── Utilities ────────────────────────────────────────────────────────────────

-- ⚠️ The parsing of the `git status` format (NUL-separated, renames need an extra read, branch names carry
-- `[ahead 1]`) was **moved into the host** on 2026-09-26: `nota.git.parse_status`
-- (the section in `src-tauri/src/lua/api/git.rs`). Two reasons for moving it: it and
-- `nota.diff.parse_unified` both belong to "formats that must be read accurately before being drawn for the user", so keeping them together makes them easier to change together;
-- and there are test cases over there to hold it down. Call sites always write `nota.git.parse_status(r.raw)`.

--- State → "one line of text for humans" and "tone for the UI". **This is the only place with the criteria**.
---
--- `state` is classified by the host (`nota.git.parse_status`, only these four values, see `docs/13` §nota.git).
--- ⚠️ Both are written in one table: previously "which human-readable sentence" and "what tone" each had their own `if`, and forgetting one when changing the other would
--- produce "the list says staged, but the color is a warning color" — the same thing contradicting itself in the UI.
---
--- ⚠️ `label` **is also data**: `refresh` puts it into `e.describe` and broadcasts it (AI plugins use it
--- as context). Translating it = other plugins also read the translation, and this is **intentional**: that sentence is
--- written for humans in the first place, and a UI should only have one language.
local STATES = {
  untracked = { label = "untracked", tone = "muted" },
  staged = { label = "staged", tone = "success" },
  ["staged-dirty"] = { label = "staged, with further changes", tone = "warn" },
  modified = { label = "modified", tone = "warn" },
}

local function describe(entry)
  return T((STATES[entry.state] or STATES.modified).label)
end

--- How many untracked files there are. **They are not in `git diff HEAD`** (git does not know them yet),
--- so this must be stated separately below; otherwise "there is a new file, but it cannot be found in the diff" looks like a bug.
local function count_untracked(entries)
  local n = 0
  for _, e in ipairs(entries) do
    if e.state == "untracked" then
      n = n + 1
    end
  end
  return n
end

-- ── Commands ──────────────────────────────────────────────────────────────────

--- Fetch the status once and send it to the UI.
--
-- `silent` is used for **the one time at load**: at that point the user hasn't opened any folder yet, so "not a git repository"
-- is expected; popping a warning would just make people think something is broken. Don't stay silent when the user actively clicks refresh.
local function refresh(nota, silent)
  local r = nota.git.status()
  if r.code ~= 0 then
    -- The most common failure is "this directory is not a git repository". **Make that sentence clear**—
    -- showing git's error verbatim ("fatal: not a git repository...") may not be understandable to the user
    -- whether Nota failed to locate the repository, or they forgot to git init.
    if not silent then
      nota.ui.notify(T("This is not a git repository: %s", r.stderr), "warn")
    end
    nota.event.emit("git:status", { is_repo = false, branch = "", entries = {} })
    nota.ui.refresh()
    return
  end

  local parsed = nota.git.parse_status(r.raw)
  for _, e in ipairs(parsed.entries) do
    e.describe = describe(e)
  end
  parsed.is_repo = true

  -- Broadcast to **other plugins** (`docs/11` §How plugins collaborate). This one and the next sentence
  -- `nota.ui.refresh` are two different things: this one is for plugins (e.g. an AI plugin wants to use changes as context),
  -- that one is for the UI. ⚠️ Keep them separate; don't expect the UI to receive this one.
  nota.event.emit("git:status", parsed)

  -- Tell the UI "something changed on my side, re-fetch once". ⚠️ This sentence is **only a hint**, not content:
  -- when the panel isn't open nobody receives it; when the user opens it they'll still fetch the state at that time (see docs/12 §Panel content).
  -- Clicking the "Refresh" button on the panel would re-fetch anyway, but "Refresh changes" in the menu won't—
  -- without this sentence, refreshing from the menu requires manually clicking the panel again to see changes.
  nota.ui.refresh()
end

-- ── Panel content ──────────────────────────────────────────────────────────────
--
-- Returns a list of **content blocks** (docs/13 §Panel DSL). The host only recognizes the following seven `kind`;
-- unrecognized ones are faithfully rendered by the frontend as "unknown content block"—so don't write names not in the docs.

--- What tone a change should use. ⚠️ The criteria are in the `STATES` table, **don't rewrite them here**:
--- previously this was its own `if`, judged separately from `describe`, so changing one place produced a self-contradictory UI.
local function tone_of(e)
  return (STATES[e.state] or STATES.modified).tone
end

-- ── Diff preview (landed 2026-09-25)────────────────────────────────────────────
--
-- ⚠️ **The whole implementation moved on 2026-09-29 to `diff.lua`** (`require`, the third
-- consumer of the plugin's multi-file; the reason for the split and where the seam is are written in that file's header)—`main.lua` was 997 lines at the time,
-- only three lines from 1000. The following line is a **forwarding**: not a single name changed, so dozens of call sites need no changes.
--
-- The rule in one sentence: "mark red/green, mark which lines were deleted and which were added". **Red/green is drawn by the host**
-- (`kind = "diff"`, per-line `.diff-del` / inside the `<pre>` of the outer `.panel-diff`
-- `.diff-add`, see `styles/diff.css`),
-- this plugin is only responsible for translating git's output into that shape—the translation itself is in the host's
-- `nota.diff.parse_unified` (`src-tauri/src/lua/api/unified_diff.rs`).

local diff = require("diff")

local why_of, run_diff = diff.why_of, diff.run_diff
local get_diff, diff_section = diff.get_diff, diff.diff_section


-- ── Commit tree ────────────────────────────────────────────────────────────────
-- The origin and the two click paths are written in the paragraph above (at `show_graph`); here there's only the implementation.

--- Maximum lines to draw for the commit tree (**including pure connector lines**). 60 = the amount of "recent commits"; more becomes
--- something you have to scroll for a long time. ⚠️ It **only governs the tree**, counted separately from the diff quota (`MAX_TOTAL`).
local MAX_GRAPH = 60

--- The text to the right of a tree line: short hash + branch labels + title.
---
--- ⚠️ Branch labels **cannot be omitted**: without them, "which line is the head of main" can't be seen on the graph, and that's exactly
--- the most useful glance of the commit tree (when it doesn't fit, the title is truncated; hash and branch name stay on the left).
--- (The parentheses and spaces around labels have already been stripped by the host—that's the job of the `%d` section.)
local function row_text(hash, refs, subject)
  if refs == "" then
    return hash .. "  " .. subject
  end
  return hash .. "  " .. refs .. " · " .. subject
end

--- Whether this hash is already selected.
local function is_picked(hash)
  for _, h in ipairs(picked) do
    if h == hash then
      return true
    end
  end
  return false
end

--- The action to attach to the graph line (key) on the left. The root commit (`parent == ""`) **also has** a clickable key,
--- it's just that the key leads to the "empty tree" (goes through `git show` in `compared_blocks`), still give it one.
local function bond_action(hash, parent)
  local title = T("Diff %s against its parent %s", hash, parent)
  if parent == "" then
    title = T("See what the very first commit %s put in (it has no parent to compare against)", hash)
  end
  return { command = "bond_diff", args = { hash = hash, parent = parent }, title = title }
end

--- The commit tree block. **Draw a human-readable sentence even when there are no commits**, not an empty panel.
---
--- ⚠️ "How to split graph lines, which parent a merge commit counts as, how to recognize connector lines" **is all the host's business**
--- (`nota.git.log_graph`: format string and parsing in the same place, with test cases guarding it there). Here only two things are done:
--- what sentence this line should say, and which command clicking runs.
local function graph_blocks(nota)
  local r = nota.git.log_graph(MAX_GRAPH)
  if not r.ok then
    -- When there's no first commit yet, `git log` also fails, but that's a **normal state**, not an error.
    -- Use the exit code of `rev-parse --verify HEAD` as the criterion, **don't recognize git's English sentence**—that sentence
    -- changes with version and language; recognizing it amounts to treating a translation as a protocol.
    if nota.git.run({ "rev-parse", "--verify", "-q", "HEAD" }).code ~= 0 then
      return {
        { kind = "text", tone = "muted", text = T("There is no first commit yet. Once you commit, the tree will grow here.") },
      }
    end
    return { { kind = "text", tone = "warn", text = T("Could not read the commit tree: %s", why_of(r, "git log")) } }
  end

  local rows, last = {}, nil
  for _, row in ipairs(r.rows) do
    if row.hash then
      local parent = row.parent or ""
      last = { hash = row.hash, parent = parent }
      rows[#rows + 1] = {
        art = row.art,
        text = row_text(row.hash, row.refs or "", row.subject or ""),
        tone = "normal",
        picked = is_picked(row.hash),
        bond = bond_action(row.hash, parent),
        pick = {
          command = "pick_commit",
          args = { hash = row.hash },
          title = T("Select %s (pick one more to compare them)", row.hash),
        },
      }
    else
      -- Pure connector line: **belongs to the commit above it** (the paragraph at the top wrote the boundary of this reading).
      rows[#rows + 1] = {
        art = row.art,
        text = "",
        tone = "muted",
        bond = last and bond_action(last.hash, last.parent) or nil,
      }
    end
  end

  if #rows == 0 then
    return { { kind = "text", tone = "muted", text = T("The commit tree is empty.") } }
  end
  return { { kind = "graph", items = rows } }
end

--- Display state changed: make **both** UIs re-fetch once.
--
-- ⚠️ Relying on the frontend to re-fetch by itself isn't enough: the button in the right column only re-fetches its own page after running
-- (`PluginDock.tsx::跑`), the copy laid out in the editor area doesn't receive it—the symptom is "after switching
-- a pair of commits in the panel, the editor area still draws the previous pair". This sentence is a broadcast (`id = nil` = "this plugin's
-- panels all count as changed"), both places will re-fetch.
local function redraw(nota)
  nota.ui.refresh()
end

--- Decide the pair of commits to view, and **get the direction right** (the earlier one in `a`).
---
--- ⚠️ This isn't fussiness: the sign of `git diff 新 旧` is reversed, and the UI says "red = deleted"—
--- if the direction isn't right, that sentence is false half the time. The criterion is `merge-base --is-ancestor`
--- (exit code 0 = the former is an ancestor of the latter = earlier). Two commits **not on the same line** (e.g. the tips of two
--- branches) neither is an ancestor of the other, so go by click order—the title writes the command actually run,
--- so it's still accurate in that case.
local function set_compared(nota, a, b)
  if a ~= "" and nota.git.run({ "merge-base", "--is-ancestor", b, a }).code == 0 then
    a, b = b, a
  end
  compared = { a = a, b = b }
end

--- The blocks for "the pair currently being viewed" (after clicking a key on the tree, or selecting two commits).
--- ⚠️ Shared by both views (right panel and editor area) — the same pair of commits must look identical in both.
local function compared_blocks(nota)
  if not compared then
    return {}
  end
  local a, b = compared.a, compared.b
  local cmd, title, text, why

  if a == "" then
    -- Root commit has no parent to compare against: `git show` draws exactly "compare against empty tree" — all files count as
    -- newly added, which is exactly what we want to see.
    cmd = "git show " .. b
    title = T("The first commit %s (everything counts as newly added)", b)
    text, why = run_diff(nota, { "show", "--format=", b })
  else
    cmd = "git diff " .. a .. " " .. b
    title = T("Between %s → %s", a, b)
    text, why = run_diff(nota, { "diff", a, b })
  end

  local blocks = diff_section(nota, title, text, why, cmd, 0)
  blocks[#blocks + 1] = {
    kind = "buttons",
    items = { { label = T("Clear selection"), command = "clear_pick" } },
  }
  return blocks
end

--- The "not a git repository" screen. **Shared by right panel and editor area.**
---
--- ⚠️ Previously this said "go run `git init` in a terminal" — that cut the feature in half (user
--- on 2026-09-26 explicitly asked "the UI must allow git init"). That button runs in the **document's directory**.
local function not_repo_blocks()
  return {
    { kind = "heading", text = T("This is not a git repository") },
    { kind = "text", tone = "muted", text = T("Create a repository in the document's directory and you can look at changes, compare diffs and commit right here.") },
    {
      kind = "buttons",
      items = {
        { label = T("Create a repository"), command = "init_repo", style = "primary" },
        -- "Try again" stays: the repo may have been created **elsewhere** (user ran init in a terminal,
        -- or switched to another document directory), and this path must be able to rediscover it.
        { label = T("Try again"), command = "refresh" },
      },
    },
  }
end

--- Whether a Git identity can be resolved for this repo (`user.name` / `user.email`) — if not, commit is impossible.
---
--- ⚠️ The criterion is the **exit code** of `git var GIT_AUTHOR_IDENT`, not matching git's message: git's
--- errors are **localized** (Chinese git says "author identity unknown"), so matching them means treating a translation as a protocol.
--- (Identity configured globally or in this repo makes no difference — the question here is "can it be resolved now".)
local function has_identity(nota)
  return nota.git.run({ "var", "GIT_AUTHOR_IDENT" }).code == 0
end

--- The editor-area copy: **draws the diff only**.
--
-- User 2026-09-25: "allow previewing directly in the Markdown editing area." Reason: in the right side's
-- 260px, neither end of a diff line is fully visible, and **a diff is meant to be read horizontally**.
-- ⚠️ Since 2026-09-26 neither view **wraps** (the `white-space: pre` line in `diff.css`
-- + horizontal scroll), so "can't see it all" changed from "wrapped into a mess" to "must scroll horizontally" — this
-- "view in editor" button is still useful (a wide area fits a whole line), but for a different reason.
--
-- ⚠️ It draws **the same `diff_blocks` as the panel** (the "view diff" section of `panel_content`
-- uses it too): the same change must look identical in both places, or users will think they're two different things.
local function review_blocks(nota)
  local r = nota.git.status()
  if r.code ~= 0 then
    -- When not a repo, **say so plainly**: in that large editor area, showing "not a git repository"
    -- beats showing a blank (blank looks broken). This screen is **shared** with the right panel
    -- (`not_repo_blocks`) — writing it twice means remembering to add a button in two places.
    return not_repo_blocks()
  end

  local untracked = count_untracked(nota.git.parse_status(r.raw).entries)

  -- ⚠️ After the user clicks a key in the tree, the editor area shows **the diff of the current pair**, not the working-tree
  -- one (user 2026-09-25 wanted "preview directly in the editor", so it must be what's being viewed right now;
  -- and "what's being viewed" is decided by `compared`, unrelated to `show_diff` below).
  -- To return to the working-tree diff = click "clear selection" (that's the other half of that button's purpose).
  if compared then
    return compared_blocks(nota)
  end

  local text, why = get_diff(nota)
  return diff_section(nota, T("Diff"), text, why, "git diff HEAD", untracked)
end

--- What the panel should show right now. **Recomputed on every read** (see file header).
local function panel_content(nota)
  local r = nota.git.status()

  -- Not a repo: **say so honestly, and offer a way out right there** (the "init repository" button on that screen).
  -- If left blank, the user sees an empty panel with no clue about the cause (no git init) or the way out.
  if r.code ~= 0 then
    return not_repo_blocks()
  end

  local parsed = nota.git.parse_status(r.raw)
  local blocks = {}
  local untracked = count_untracked(parsed.entries)

  local branch = parsed.branch
  if branch == "" then
    branch = T("(git did not report a branch)")
  end
  blocks[#blocks + 1] = { kind = "heading", text = branch }

  if #parsed.entries == 0 then
    -- **Empty is not an error**: a clean working tree is a normal state; drawing an empty list would look like a read failure.
    blocks[#blocks + 1] = { kind = "empty", text = T("No uncommitted changes.") }
  else
    local items = {}
    for _, e in ipairs(parsed.entries) do
      items[#items + 1] = {
        title = e.path,
        badge = describe(e),
        -- The original name of a rename/copy goes in the subtitle: the new name alone doesn't show where it came from.
        subtitle = e.orig and T("formerly %s", e.orig) or "",
        tone = tone_of(e),
      }
    end
    blocks[#blocks + 1] = { kind = "list", items = items }
  end

  -- If Git identity isn't configured, **say so now**: git will reject the commit, and its own error is long and translated.
  -- ⚠️ Don't wait until the commit fails — that's the one place a user's first commit on this machine gets stuck,
  -- and by then they're already wondering "is this feature broken".
  if not has_identity(nota) then
    blocks[#blocks + 1] = {
      kind = "text",
      tone = "warn",
      text = T("This repository has no Git identity (name and email) yet; git will refuse to commit."),
    }
    blocks[#blocks + 1] = {
      kind = "buttons",
      items = {
        {
          label = T("Set identity…"),
          command = "set_identity",
          style = "primary",
          -- Two fields (`secondArg`) — same criterion as the "commit…" button, `prompt`;
          -- the extra field is described in `docs/13` §prompt.
          prompt = {
            arg = "name",
            label = T("Git identity"),
            placeholder = T("Name, for example: Jane Doe"),
            hint = T("git uses this to sign every commit"),
            secondArg = "email",
            secondLabel = T("Email"),
            secondPlaceholder = T("you@example.com"),
          },
        },
      },
    }
  end

  blocks[#blocks + 1] = {
    kind = "buttons",
    items = {
      { label = T("Refresh"), command = "refresh" },
      {
        label = T("Commit…"),
        command = "commit",
        style = "primary",
        -- ⚠️ `prompt` = pop the host's input box to ask first (`docs/13` §prompt).
        -- **Do not** change to "commit first, let the user edit the message after": the message is part of the commit,
        -- fixing it later needs amend, which is no longer "the few things you do most while writing docs".
        prompt = {
          arg = "message",
          label = T("Commit message"),
          placeholder = T("One line saying what changed"),
          hint = T("Stages every change with `add`, then commits them together"),
        },
      },
      -- ⚠️ The button is **above** the diff: the diff can be long (up to 200 lines), and if placed after the button,
      -- users would have to scroll past a whole screen of red/green every time to reach "commit…".
      {
        label = diff.show() and T("Hide diff") or T("Show diff"),
        command = "toggle_diff",
      },
      -- ⚠️ "View diff" shows it **in this column** (narrow, long lines scroll horizontally); "view in editor"
      -- switches to the full body width. The two buttons aren't duplicates: for the same diff, how much fits
      -- on one screen differs greatly, and a diff is meant to be read horizontally.
      --
      -- ⚠️ "View in editor" is **only this one button**, showing "whatever is being viewed now" (the editor side
      -- decides via `compared` whether to draw the working-tree diff or the historical pair). **Do not**
      -- add another button with the same name next to the historical diff below: two buttons for the same thing on one page
      -- make users think they open different things.
      { label = T("View in editor"), command = "review_diff" },
      -- The commit tree is **collapsed by default**: expanded it's dozens of lines, and this panel's first job is
      -- "is there anything to commit". Those who want the tree will find this button.
      { label = show_graph and T("Hide the commit tree") or T("Commit tree"), command = "toggle_graph" },
    },
  }

  -- ── Commit tree (collapsed by default, controlled by the `show_graph` toggle) ───────────────────────
  if show_graph then
    blocks[#blocks + 1] = { kind = "separator" }
    blocks[#blocks + 1] = { kind = "heading", text = T("Commit tree") }
    blocks[#blocks + 1] = {
      kind = "text",
      tone = "muted",
      text = T("Click the graph on the left for what this commit changed; click the text on the right to select it (select two to compare them)."),
    }
    if #picked > 0 then
      -- The two selected commits must be **spelled out**: in a long tree, scrolling back to see which two rows were clicked is tedious,
      -- and if "which two am I comparing" is wrong, the diff below is wasted.
      blocks[#blocks + 1] = {
        kind = "text",
        tone = "success",
        text = T("Selected: %s", table.concat(picked, "、")),
      }
    end
    for _, b in ipairs(graph_blocks(nota)) do
      blocks[#blocks + 1] = b
    end
  end

  -- ── The pair being viewed (clicked a key in the tree, or selected two commits) ─────────────────────
  if compared then
    blocks[#blocks + 1] = { kind = "separator" }
    for _, b in ipairs(compared_blocks(nota)) do
      blocks[#blocks + 1] = b
    end
  end

  if diff.show() then
    blocks[#blocks + 1] = { kind = "separator" }
    local text, why = get_diff(nota)
    for _, b in ipairs(diff_section(nota, T("Diff"), text, why, "git diff HEAD", untracked)) do
      blocks[#blocks + 1] = b
    end
  end

  return blocks
end

--- Commit all changes.
function M.commit(nota, message)
  if not message or message == "" then
    return { ok = false, error = T("The commit message cannot be empty") }
  end

  -- add -A first. **Committing only tracked-file changes** is more conservative, but doc writers'
  -- more common intent is "save all changes from this round", so add everything by default.
  local added = nota.git.run({ "add", "-A" })
  if added.code ~= 0 then
    return { ok = false, error = T("git add failed: %s", added.stderr) }
  end

  -- If identity isn't configured, stop here — **don't run the commit that's bound to fail**.
  -- ⚠️ Placed **after** `add`: if `add` fails, this isn't a repo at all (or something else is wrong),
  -- and saying "configure identity first" then answers the wrong question.
  if not has_identity(nota) then
    return { ok = false, error = T("Set the Git identity (name and email) first — git will not commit without it.") }
  end

  local committed = nota.git.run({ "commit", "-m", message })
  if committed.code ~= 0 then
    -- "nothing to commit" is not an error, it means no changes to commit — say them separately,
    -- or users will think they did something wrong.
    local nothing = string.find(committed.stdout .. committed.stderr, "nothing to commit")
    if nothing then
      return { ok = false, error = T("There is nothing to commit") }
    end
    return { ok = false, error = T("git commit failed: %s", committed.stderr) }
  end

  return { ok = true, output = committed.stdout }
end

-- ── Lifecycle ─────────────────────────────────────────────────────────────

function M.on_load(nota)
  -- ⚠️ **First thing**: wire the text accessor to the table the host provides (the `local T` block above).
  -- ⚠️ Local names are all ASCII: **Lua identifiers must not contain non-ASCII characters** (see file header).
  T = function(fmt, ...)
    local s = nota.i18n and nota.i18n.text(fmt) or nil
    s = s or fmt
    if select("#", ...) > 0 then
      return string.format(s, ...)
    end
    return s
  end

  -- ⚠️ The half moved to `diff.lua` **must also get this**: it's a separate module whose own `T`
  -- is still a "return as-is" stub. Without this line, the English originals in the diff sections won't be translated in the Chinese UI
  -- — and it **won't error**, those few strings just stay English forever.
  diff.bind_text(T)

  -- Refresh status.
  nota.command.register("refresh", function()
    refresh(nota)
    return { ok = true }
  end)

  -- Create repo. **First step of "do it all in the UI"**: without it, users must open a terminal first.
  --
  -- ⚠️ Runs in the **active document's directory** (cwd set by host, see `lua/api/git.rs` file header).
  -- ⚠️ Branch name is **not hardcoded**: `git init` itself honors `init.defaultBranch`, which is the user's config.
  nota.command.register("init_repo", function()
    local r = nota.git.run({ "init" })
    if r.code ~= 0 then
      local why = why_of(r, "git init")
      nota.ui.notify(T("git init failed: %s", why), "error")
      return { ok = false, error = why }
    end
    nota.ui.notify(T("The repository is ready"), "success")
    refresh(nota)
    return { ok = true, output = r.stdout }
  end)

  -- Set Git identity (`user.name` / `user.email`).
  --
  -- ⚠️ Write to **this repo's** `.git/config` (`git config` **without `--global`**), don't touch
  -- `~/.gitconfig`: global config is shared resource on the user's machine; an editor plugin shouldn't change it for them
  -- (`docs/11`'s capability table records "can modify global config" as an unavoidable known boundary — we deliberately don't cross it).
  -- The cost is re-entering it for every new repo.
  nota.command.register("set_identity", function(args)
    local name = args and args.name or ""
    local email = args and args.email or ""
    -- Both are needed: setting only one means `git var` still can't resolve, and the user thinks they've filled it in.
    if name == "" or email == "" then
      return { ok = false, error = T("Both the name and the email are required") }
    end
    for _, kv in ipairs({ { "user.name", name }, { "user.email", email } }) do
      local r = nota.git.run({ "config", kv[1], kv[2] })
      if r.code ~= 0 then
        local why = why_of(r, "git config")
        nota.ui.notify(T("Could not save the identity: %s", why), "error")
        return { ok = false, error = why }
      end
    end
    nota.ui.notify(T("The Git identity is saved in this repository"), "success")
    refresh(nota)
    return { ok = true }
  end)

  -- Get diff text (for UI display and as AI plugin context).
  nota.command.register("diff", function(args)
    local staged = args and args.staged or false
    local r = nota.git.diff(staged)
    return { ok = r.code == 0, text = r.text, error = r.stderr }
  end)

  -- Collapse / expand diff. **Display only, doesn't touch git** (no add, no file changes).
  nota.command.register("toggle_diff", function()
    diff.toggle()
    refresh(nota)
    return { ok = true }
  end)

  -- Collapse / expand commit tree. Same nature as `toggle_diff`: **display only, doesn't touch git**.
  nota.command.register("toggle_graph", function()
    show_graph = not show_graph
    redraw(nota)
    return { ok = true }
  end)

  -- Click the right part of a tree row: select / deselect / evict the oldest.
  --
  -- ⚠️ Clicking a third after two are full = **evict the oldest** (not "start over"): to compare the 1st
  -- and 3rd, click the 3rd then the 1st. Chosen because **every click has the same effect**
  -- (add self, drop oldest), with no "this time it clears" exception.
  nota.command.register("pick_commit", function(args)
    local hash = args and args.hash or ""
    if hash == "" then
      return { ok = false, error = T("This line has no commit, so it cannot be selected.") }
    end

    for i, h in ipairs(picked) do
      if h == hash then
        table.remove(picked, i)
        -- After deselecting one, it's no longer a pair: also drop the pair being viewed, otherwise the UI shows
        -- the contradictory "only one selected, yet a pair drawn below".
        compared = nil
        redraw(nota)
        return { ok = true }
      end
    end

    picked[#picked + 1] = hash
    if #picked > 2 then
      table.remove(picked, 1)
    end
    if #picked == 2 then
      set_compared(nota, picked[1], picked[2])
    else
      compared = nil
    end
    redraw(nota)
    return { ok = true }
  end)

  -- Click the left part of a tree row (the key): view the diff between this commit and its parent.
  nota.command.register("bond_diff", function(args)
    local hash = args and args.hash or ""
    if hash == "" then
      return { ok = false, error = T("This line has no commit, so there is nothing to open.") }
    end
    set_compared(nota, args.parent or "", hash)
    redraw(nota)
    return { ok = true }
  end)

  -- Clear selection: back to "working tree vs last commit".
  nota.command.register("clear_pick", function()
    picked = {}
    compared = nil
    redraw(nota)
    return { ok = true }
  end)

  -- Commit.
  nota.command.register("commit", function(args)
    local message = args and args.message or ""
    local result = M.commit(nota, message)
    if result.ok then
      nota.ui.notify(T("Committed"), "success")
      -- After committing the diff is empty; the editor-area copy is meaningless then (and makes users wonder "why is nothing left").
      nota.ui.review(nil)
      refresh(nota)
    else
      nota.ui.notify(result.error, "error")
    end
    return result
  end)

  -- Show the diff in the editor area (the "view in editor" button on the panel).
  --
  -- ⚠️ Clicking "back to body" **doesn't go through here**: collapsing is done directly by the frontend
  -- (`bridge/ipc.ts::reviewClose`) — it must be escapable even while a git subprocess is running.
  nota.command.register("review_diff", function()
    nota.ui.review("review")
    return { ok = true }
  end)

  -- Repo root directory.
  nota.command.register("repo_root", function()
    return { path = nota.git.repo_root() }
  end)

  -- ── UI contribution ───────────────────────────────────────────────────────
  -- `location = "right"` = right plugin sidebar (also the default; written out so it's obvious).
  -- It used to be `"sidebar"`, when the plugin lived on the third page of the left sidebar; that page moved on 2026-09-22.
  nota.ui.register_panel({
    id = "git",
    title = "Git",
    location = "right",
    -- ⚠️ `render` **re-runs on every pull**, so it must reflect "how it is now",
    -- not "how it was at load time". Capturing a snapshot in a closure is the worst kind of bug
    -- (the UI looks right, just always a few minutes stale).
    render = function()
      return panel_content(nota)
    end,
  })

  -- The editor-area copy (`location = "main"`).
  --
  -- ⚠️ `location` declares "where this block belongs", **not** "open it now": opening is the result of
  -- the `review_diff` command above calling `nota.ui.review("review")`. So it won't take an extra page
  -- in the right sidebar (that column only takes `location = "right"`), but is listed in the "plugins" page's
  -- list — where you can see it belongs to the editor area.
  nota.ui.register_panel({
    id = "review",
    title = T("Diff"),
    location = "main",
    render = function()
      return review_blocks(nota)
    end,
  })

  nota.ui.register_menu({
    label = T("Commit…"),
    command = "commit",
    menu = "plugins",
    -- Same `prompt` as the panel's "commit…" button: both paths must ask the same way,
    -- or the same feature behaves differently in the menu vs the panel.
    prompt = {
      arg = "message",
      label = T("Commit message"),
      placeholder = T("One line saying what changed"),
      hint = T("Stages every change with `add`, then commits them together"),
    },
  })

  nota.ui.register_menu({
    label = T("Refresh changes"),
    command = "refresh",
    menu = "plugins",
  })

  -- Refresh once when opening the panel, so users don't have to click refresh manually.
  --
  -- ⚠️ **The pcall wrapper is deliberate, not defensive-programming superstition**: this line is at the end of `on_load`,
  -- and if it throws, the whole plugin load is judged failed (users see "this plugin is broken"),
  -- while the real cause may just be "no workspace open yet". The host already folds such environment issues into
  -- `code ~= 0`'s result table (see src-tauri/src/lua/api/git.rs file header);
  -- this extra layer ensures **any future environment failure the host adds** won't become another misjudgment.
  local ok, err = pcall(refresh, nota, true)
  if not ok then
    nota.log.warn("首次刷新改动失败：" .. tostring(err))
  end
end

function M.on_unload()
  -- No state to persist: the change list is fetched fresh from git every time.
end

return M
