-- Slidev presentation plugin.
--
-- Host API: see docs/13-lua-api.md; the `nota.devserver` section is the main basis for this file.
--
-- ── This plugin was part of the program itself until 2026-09-25 ──────────────────────────
--
-- The split criterion was the user's line "put features not everyone uses into extensions": it needs Node,
-- needs npm to install hundreds of MB, and most people writing docs don't write slides. After the split, **the mechanism stays in the host**
-- (pick a port, write the entry, spawn the process, kill the process tree, probe whether the port is up — see
-- `src-tauri/src/devserver.rs` file header), **commands and wording belong here**.
-- So this file has not a single line of "how to handle the process", only "what to tell the user" and "which buttons".
--
-- ── Flow of one preview ────────────────────────────────────────────────────────
--
-- ```text
-- Click "Start preview" → probe first (installed or not, is the doc directory a Slidev project, **is the theme package this doc needs present**)
-- └─ if probe fails, say so clearly on the panel, **don't start blindly** (see `describe_probe`)
-- → nota.devserver.start{doc=}   host writes the entry, spawns the process, waits for the port
-- └─ up: embed a `frame` in the panel (address filled by the host, see below)
-- └─ not up: **show the process's own output to the user** (the cause is all in there)
-- Edit the doc → the host rewrites the entry file itself (Slidev hot-reloads), this plugin doesn't need to watch
-- ```
--
-- ⚠️ The third check (theme package) was added 2026-09-26, triggered by a user-reported case of "panel says it can run,
-- process exits after two seconds": just checking "does the project have `@slidev/theme-*`" isn't enough — if what's installed is
-- `theme-seriph` but the doc needs `theme-default`, it still won't start. Rules and trade-offs are in
-- the "Theme" section below.
--
-- ⚠️ **`start` blocks until the port is up** (up to 180 seconds). So:
-- 1. It is initiated by **buttons/menus**, not run in `on_load` (that would stall app startup);
-- 2. While blocking, the whole plugins lock is held, so other plugin commands must queue —
-- including the user clicking "Stop preview". This is a known cost of `nota.devserver` (`docs/13`),
-- same as the AI plugin making a 30-second HTTP request.
--
-- ── State: one queried live, one stored, one owned by the host ──────────────────────────────────
--
-- | State | How to get it | Why |
-- |---|---|---|
-- | Session (alive?, port, address) | **query live each time** `nota.devserver.status()` | the process may have died on its own, "stop" may have been clicked from the menu |
-- | Probe result | let the **host** remember it (take `probe_async` if present, otherwise wait for its background probe) | it runs `npx` (measured 1.3s), can't run on every render |
-- | Last startup-failure message | stored (`last_error`) | notifications flash and vanish, the panel must keep one |
--
-- The session/probe boundary is worth stating: **"does this data belong to someone else"**. Session state is the host's and changes at any time,
-- storing it means "the panel shows something from minutes ago"; the probe result is **the fact of "installed or not" on a machine** —
-- it only changes when the user installs something, and the user knows that, and will come back to this panel after installing,
-- then clicking "Re-check" (or just "Start preview", which also probes live) supersedes it.
--
-- ⚠️ **The probe cache moved to the host on 2026-09-26** (`lua/api/devserver.rs`'s
-- "Probe cache" section): only the host can probe in the background and then tell the frontend to refetch this page,
-- and the panel's `render` is fetched synchronously and **can't afford** those 1.3 seconds (`docs/07` BUG-36).
-- The rule is unchanged word for word: **no expiry, superseded by user action**.
--
-- ⚠️ **Why not give the probe result an expiry time**: every place you could ask for the time is unclean —
-- the Lua sandbox has **no `os` at all** (`lua/mod.rs`'s `必须为空的全局`: `os.execute` /
-- `os.getenv` are all in it, so the whole `os` table is set to nil, and `os.time` is gone with it);
-- the host does have a clock, but using it for "auto-invalidate after N minutes" would require defining "how long is long"
-- and would add another UI state ("conclusion expired, re-probing"). We don't need it here —
-- a stale conclusion **has a way out and it's one step**.
--
-- ⚠️⚠️ **Variable names must be ASCII; Chinese only allowed in comments and strings.**
-- `local 面板 = 1` is a **syntax error**: Lua identifiers only accept `[A-Za-z_][A-Za-z0-9_]*`.
-- The whole plugin fails to load, panel and menu both disappear (`lua/mod.rs` has a test pinning this).

local M = {}

-- ── Text ──────────────────────────────────────────────────────────────────

--- Get a UI string, with formatting. **The key is the original sentence written below.**
---
--- The host picks a table from the manifest's `langs` by "app language" (`lang/<tag>.toml`) for this plugin
--- (`nota.i18n`, see `src-tauri/src/lua/api/i18n.rs`). Not in the table → **use the original**.
--- So: **write the original in English** (direction set by the user from 2026-09-28), only translations go into
--- `lang/zh-CN.toml` (key = the original here; `lang/en.toml` not written — English is the original);
--- table unreadable, key misspelled, plugin language mismatch — all degrade to **seeing the original**, no error.
---
--- ⚠️ `T` is **rebound once** in `on_load`: `nota` only arrives then, and before that
--- module-level statements (the header constants) can still call it — it returns as-is then.
--- ⚠️ To use `%` in a translation, write `%%` (goes through `string.format`).
local T = function(s) return s end

-- ── Constants ──────────────────────────────────────────────────────────────────

--- Max log lines to render. The host keeps the last 30 lines; rendering all is a wall, and the cause is always in the last few.
local LOG_LINES = 12

--- Max length per log line. npm errors sometimes have a single line of hundreds of characters.
local LOG_COL = 200

--- Installed or not — destination of the "See install guide on the website" button.
--
-- ⚠️ **Don't write the address from memory**: on 2026-09-24 it was verified by **checking VitePress's `hashmap.json` page table**
-- (that site is an SPA; a made-up path also returns 200 with the same shell, so status codes can't verify it).
-- The user's exact words about the panel were "if not, navigate to the website's download guide".
local GUIDE_URL = "https://sli.dev/guide/"

-- ── Module-level state (two, both explained in the table above) ────────────────────────────

local last_error = nil

--- Title of the doc last previewed.
--
-- ⚠️ Not caching host state: `nota.devserver.status()` has **no "which one" field**,
-- and "which doc I asked the host to preview" is this plugin's own business (`start`'s argument is exactly that).
-- So this doesn't conflict with "session state queried live" above — it records **my intent**, not the host's current state;
-- when the session is gone (`status()` returns nil) it is never rendered at all.
local preview_title = nil

-- ── Probe ──────────────────────────────────────────────────────────────────
--
-- Two paths, **don't merge** (criterion in host `src-tauri/src/lua/api/devserver.rs`'s
-- "Probe cache" section):
--
-- | Which path | Who uses it | Wait? |
-- |---|---|---|
-- | `probe_now` (`force = true`) | before starting preview, "Re-check", the "Try anyway" button on the panel | **wait**, up to 20s |
-- | `probe_async` | the panel's `render` | **don't wait**: return an existing conclusion, or "checking" |
--
-- ⚠️ Panel rendering **must** use `probe_async`. `render` is fetched synchronously; waiting there for one `npx`
-- (normally 1.3s, worst case 20s) makes that page render **nothing** for those seconds — the user clicks the
-- tab and nothing happens on screen (`docs/07` BUG-36: the old host version probed asynchronously and drew
-- a "checking" first; when split into a plugin on 2026-09-25 that was lost).
--
-- ⚠️ "Probe once and reuse forever" cache **now lives on the host side** (key is plugin id, follows project root):
-- root changes (user switches to a doc in another directory) → re-probe; after the user installs Node, clicking "Re-check"
-- supersedes it too. No longer keep a copy here — two caches only diverge.

-- ── Theme: is the package this doc needs installed ────────────────────────────────────────
--
-- A layer added 2026-09-26. Triggered by the case the user reproduced:
--
-- ```text
-- [nota] $ npx @slidev/cli /home/lqy/.nota-slidev-1.md --port 32791 --no-open
-- The theme "@slidev/theme-default" was not found and cannot prompt for installation
-- ```
--
-- **the probe at the time said "can run"** (the project did have `node_modules/@slidev/theme-`,
-- only what was installed was `theme-seriph`), so the panel let it through, and the process exited by itself two seconds later.
-- The cause was that criterion being too coarse: `project_marker` only answers "is this a Slidev project",
-- not "**is the one package this doc needs** present" — and the latter differs **per doc**
-- (a doc with `theme: seriph` and one without a theme need different packages), so it can't go in the manifest.
--
-- So the host added a generic argument `probe{need = "…"}` (see `devserver.rs`).
-- This file translates "what the doc needs" into that path — **rules follow Slidev's own resolver**,
-- not written from memory (read from the `resolver` of the locally installed `@slidev/cli`).

--- Read the frontmatter `theme:` line from the doc body. Return `nil` if absent.
---
--- ⚠️ Only the **leading** block counts (first line is `---`, up to the closing `---`): a
--- `---` in the body is a separator, not frontmatter.
--- ⚠️ **No closing line means treat as absent** (rather not ask than conclude from half a line); `theme:` followed by
--- nothing also counts as absent (that's a YAML nested map, not a theme name).
local function theme_from_text(text)
  if not text or text == "" then
    return nil
  end
  -- UTF-8 BOM: some editors add it on save, and then the first line isn't `---`.
  local body = (string.gsub(text, "^\239\187\191", ""))

  -- First line must be `---` (surrounding whitespace free, trailing `\r` allowed).
  local rest = string.match(body, "^[ \t]*%-%-%-[ \t]*\r?\n(.*)$")
  if not rest then
    return nil
  end
  -- Leading block: up to the closing `---` line (the last line may be the file's last line, no newline).
  local head = string.match(rest, "^(.-)\r?\n%-%-%-[ \t]*\r?\n")
    or string.match(rest, "^(.-)\r?\n%-%-%-[ \t]*$")
  if not head then
    return nil
  end

  for line in string.gmatch(head, "[^\r\n]+") do
    local value = string.match(line, "^[ \t]*theme[ \t]*:[ \t]*(.-)[ \t]*$")
    if value then
      value = string.gsub(value, "^([\"'])(.-)%1$", "%2") -- 去引号
      value = string.gsub(value, "[ \t]+#.*$", "") -- 去行尾注释
      if value == "" then
        return nil
      end
      return value
    end
  end
  return nil
end

--- Theme name → the **package name** to ask about. `nil` = **don't ask**.
---
--- Rules (per `@slidev/cli`'s `resolver`, read from the local copy on 2026-09-26):
---
--- | Written in doc | Slidev looks for | Ask here? |
--- |---|---|---|
--- | no `theme:` | `@slidev/theme-default` | ask it |
--- | `theme: none` | **no theme at all** (its first line is `name === "none"` and returns immediately) | don't ask |
--- | contains `/` (`@org/xxx`, `./我的主题`, `/abs`) | resolve by **path** | don't ask (not a package name) |
--- | `theme: seriph` | try `@slidev/theme-seriph`, `slidev-theme-seriph`, `seriph` in order | ask the first |
---
--- ⚠️ **Only ask the first**: it's the official theme naming, and the vast majority of docs want it. If installed under the latter two
--- names (third-party `slidev-theme-*`), this will say "not found" — that's an **educated guess**,
--- not proof; the panel always keeps the "Try anyway" path (that sentence in `idle_blocks`).
local function theme_package(name)
  if not name then
    return "@slidev/theme-default"
  end
  if name == "none" then
    return nil
  end
  if string.find(name, "/", 1, true) then
    return nil
  end
  return "@slidev/theme-" .. name
end

--- The package this doc needs to ask about: `nil` = don't ask; otherwise a table
--- `{ need = "node_modules/@slidev/theme-seriph", pkg = "@slidev/theme-seriph",
--- theme_name = "seriph" }`。
---
--- ⚠️ `theme_name` is **whether the doc actually wrote** that line (absent = `nil`, then `pkg` is
--- the default theme package). **Same conclusion (both "not installed"), different way out**: those who wrote it already have the line,
--- just change one word; those who didn't must **add three frontmatter lines first**. So this table must carry it out,
--- to word it accurately (the two branches of `describe_probe`'s `notheme`).
---
--- ⚠️ Reads the **active doc**'s body: the host's `probe`/`start` without `root` also uses
--- the active doc (`lua/api/devserver.rs::活动文档`), both sides look at the same one —
--- no "asked about A, ran B".
--- ⚠️ `need` is a relative path **counted from the project root**; the host looks it up **including parent directories**
--- (Node resolving `node_modules` walks up from the current directory; in the measured case the theme was installed in
--- the doc's parent directory). So this builds `node_modules/<包名>`, not an absolute path.
local function required_theme(nota)
  local text = ""
  if nota.document and nota.document.get_text then
    text = nota.document.get_text() or ""
  end
  local theme_name = theme_from_text(text)
  local pkg = theme_package(theme_name)
  if not pkg then
    return nil
  end
  return { need = "node_modules/" .. pkg, pkg = pkg, theme_name = theme_name }
end

--- Return the optional CLI argument that lets a theme-less document start
--- when Slidev's unrequested default theme is not installed.
---
--- Explicit themes are never replaced. The override is applied only when the
--- document has no `theme:` entry and the probe confirmed that Slidev's default
--- package is absent.
local function theme_argument(p, want)
  if p and p.need_found == false and want and not want.theme_name then
    return "--theme=none"
  end
  return nil
end

--- Probe live, **wait on the spot**. Used when "the user just clicked": the conclusion must be current at that moment.
---
--- Two return values: the host's report + the package this doc needs to ask about (the `required_theme` table).
--- The second is returned too because the "not found" message must **name** which package is missing (see `describe_probe`).
local function probe_now(nota)
  local want = required_theme(nota)
  return nota.devserver.probe({ force = true, need = want and want.need }), want
end

--- Use the probe result, **do not wait**. It may return `state = "checking"` — that is not a conclusion,
--- it means "probing in background" (when done, the host tells the frontend to refetch this page; see the `describe_probe` case).
local function probe_async(nota)
  local want = required_theme(nota)
  return nota.devserver.probe({ need = want and want.need }), want
end

--- Translate the **facts** from the host into one plain sentence + one detail line.
--
-- ⚠️ Writing the sentence on this side is by design, not incidental: the host only knows "did the command succeed, does the project root contain that
-- marker directory", while "what situation is this, what to do" is known only to this plugin (see `devserver.rs::Probe`
-- comment above). So the host-provided `state` has only four words; do not expect finer detail.
--
-- ⚠️ To detect "document has never been saved" use `root == nil`, not `marker_found == false` —
-- the latter is false both when "never saved" and when "saved but directory is not a Slidev project".
-- These two cases give the user completely different next steps (one is "save first", the other is "create a project").
--
-- `want` is the `required_theme` table (the package this document needs); if absent, no need to ask.
-- ⚠️ That case must come **after** "not yet a Slidev project": `need_found` is also `root == nil`
-- when `false` (the host writes `root.is_some_and(…)`), and "this document has never been saved"
-- comes before "missing a package" — save first, then talk about where the project root is.
local function describe_probe(p, want)
  -- `checking`: the background probe has not returned yet (only `probe_async` can produce this case).
  -- ⚠️ **This is not a conclusion**, so do not lean toward "installed or not" in any word — the `unknown`
  -- case comment below states the same principle, and here even more so: at this moment we do not even know whether the query produced a result.
  if p.state == "checking" then
    return {
      state = "checking",
      tone = "muted",
      message = T("Checking whether Slidev is available on this machine… (up to 20 seconds)"),
      detail = T("This page updates itself once the check finishes. If you do not want to wait, press “Check now” below."),
    }
  end

  local ver = p.version and (" " .. p.version) or ""

  if p.state == "ready" then
    if not p.root then
      return {
        state = "missing",
        tone = "warn",
        message = T("Slidev%s is installed, but this document has not been saved to disk yet.", ver),
        detail = T("Slidev takes the entry file's directory as the project root (relative paths such as `![](./img.png)` rely on it), and a brand-new document has no directory yet. Save it first, then try again."),
      }
    end
    if theme_argument(p, want) then
      return {
        state = "notheme",
        tone = "warn",
        message = T("The default theme `%s` is not installed. The preview can start without a theme.", want.pkg),
        detail = T("Nota will pass `--theme=none` to Slidev without changing this document. Install the default theme with `npm i %s` in `%s` for the default appearance, or declare an installed theme in the document.", want.pkg, p.root),
        fallback = true,
      }
    end
    if not p.marker_found then
      return {
        state = "missing",
        tone = "warn",
        message = T("Slidev%s is installed, but `%s` is not a Slidev project yet.", ver, p.root),
        detail = T("Neither that directory nor any of its parents has `node_modules/@slidev/theme-*`. Slidev looks for even the default theme inside the project and exits when it cannot find one — the `npm init slidev@latest` line in the official guide is what creates such a project."),
      }
    end
    -- The **theme package** this document needs is not installed (`need_found == false`).
    -- ⚠️ This case is exactly the 2026-09-26 user-reported scenario: the project has a `@slidev/theme-*`
    -- so it counts as "a project" (the check above passed), but **not the one the document needs** ⇒ Slidev startup
    -- requests its theme, fails, and exits immediately, so "panel says it can run, process dies in two seconds".
    --
    -- ⚠️ **Two branches: document does not specify `theme:` at all (default theme package wanted) vs. specified but not installed.**
    -- Separated for one reason only: **different next steps**. Those who specified it already have that line and just change one
    -- word; those who did not **do not even have that line** and must first add three frontmatter lines — the same sentence
    -- ("change the `theme:` line at the top to an installed one") is **not actionable** for the latter.
    -- The criterion is whether `want.theme_name` is `nil` (produced by `required_theme`).
    if p.need_found == false and want then
      return {
        state = "notheme",
        tone = "warn",
        message = T("The theme `%s` this document asks for is not installed.", want.pkg),
        detail = T("Looked for `%s` (and in every parent directory). Slidev resolves a theme by trying `@slidev/theme-<name>` and then `slidev-theme-<name>`; this is the first of the two. Install one inside `%s`: `npm i %s`; or change the `theme:` line at the top of the document to `none` (no theme) or to the name of a theme that is installed.",
          want.need,
          p.root,
          want.pkg
        ),
      }
    end

    return {
      state = "ready",
      tone = "success",
      message = T("Detected Slidev%s — you can open the preview.", ver),
      detail = "",
    }
  end

  if p.state == "missing" then
    -- ⚠️ The criterion is the phrase "`x` not found" in the host's `detail` — that is **our own** wording
    -- (same branch as `devserver.rs`), not git/npm output, so it matches reliably.
    -- Separated because the next steps differ: one is install Node, the other is install Slidev.
    local msg
    if string.find(p.detail, "没找到", 1, true) then
      msg = T("The command to run was not found on this machine — most likely Node.js is not installed. Slidev is a front-end tool, so node/npx has to be there first.")
    else
      msg = T("`%s` cannot run offline, so Slidev is probably not installed on this machine yet.", p.command)
    end
    return { state = "missing", tone = "warn", message = msg, detail = p.detail }
  end

  -- unknown: the probe itself produced no result. **Not equal to not installed**, so wording must not imply "go install one".
  return {
    state = "unknown",
    tone = "muted",
    message = T("The probe got no answer: `%s` did not reply within 20 seconds. That does not mean it is not installed.", p.command),
    detail = T("A custom start command may not understand `--version`, or it may already be running and have no intention of exiting. If you want to try, press “Try anyway”."),
  }
end

-- ── Log ──────────────────────────────────────────────────────────────────

--- Strip **only one layer** from the error thrown by the host: `pcall` catches `mlua::Error::RuntimeError`
--- and displays it as `runtime error: <真正的话>`.
--
--- ⚠️ **Do not change a single character inside**: that sentence is written by the host (process output, port, timeout seconds are all
--- in it, see `devserver.rs::start`), more accurate than anything this plugin could compose.
--
--- ⚠️ Only the **call stack** must be cut: when mlua throws, a `stack traceback:` section follows —
--- `[C]: in function 'pcall'`、`[string "…/main.lua"]:434: in function <...>:414`。
--- those line numbers are **this file's own**, useless to the user, and push the real cause out of the panel
--- (the screen the user pasted back on 2026-09-26 was exactly this: cause "theme not found" followed by five stack lines).
local function err_text(err)
  -- ⚠️ `gsub` returns **two** values (new string, number of replacements). Wrap in parentheses to take one,
  -- otherwise concatenation appends that number (`"…" .. gsub(...)` = "string2").
  local s = (string.gsub(tostring(err), "^runtime error:%s*", ""))
  local cut = string.find(s, "stack traceback:", 1, true)
  if cut then
    -- Cut the preceding newline too (`\nstack traceback:` is mlua's formatting).
    s = (string.gsub(string.sub(s, 1, cut - 1), "\n+$", ""))
  end
  return s
end

--- Split process output into `text` blocks. **Render only after a failure** (normal preview does not need log reading).
local function log_blocks(nota)
  local raw = nota.devserver.log()
  if not raw or raw == "" then
    return {}
  end

  local lines = {}
  for line in string.gmatch(raw, "[^\n]+") do
    lines[#lines + 1] = line
  end
  if #lines == 0 then
    return {}
  end

  local blocks = {
    { kind = "separator" },
    { kind = "heading", text = T("Process output (last few lines)") },
  }
  local first = #lines - LOG_LINES + 1
  if first < 1 then
    first = 1
  end
  for i = first, #lines do
    local line = lines[i]
    if #line > LOG_COL then
      line = string.sub(line, 1, LOG_COL) .. "…"
    end
    blocks[#blocks + 1] = { kind = "text", tone = "muted", text = line }
  end
  if first > 1 then
    blocks[#blocks + 1] = {
      kind = "text",
      tone = "muted",
      text = T("(%d earlier lines not shown.)", first - 1),
    }
  end
  return blocks
end

-- ── Panel content ──────────────────────────────────────────────────────────────
--
-- ⚠️ `render` **runs fresh on every fetch** (the host side has a test pinning this), so it must not
-- write "what happens at load time". The only stored state here is the probe result (with TTL, see above) and
-- "what the last failure said" (notifications flash and vanish; the panel must keep a record).

--- Session alive: one `frame` block + two buttons.
--
-- ⚠️ In the `frame` block write **only `height`**. The address is filled by the host, and only with **this plugin's own**
-- session address (`lua/api/devserver.rs::填_frame`) — writing a url here is useless,
-- the host wipes it first and fills its own. This is the boundary between "embed own preview" and "embed arbitrary web page".
local function running_blocks(s)
  local title = preview_title
  if not title or title == "" then
    title = T("Current document")
  end

  return {
    { kind = "heading", text = T("Previewing") },
    { kind = "text", tone = "muted", text = T("%s · port %d", title, s.port) },
    { kind = "frame", height = 520 },
    {
      kind = "buttons",
      items = {
        { label = T("Stop preview"), command = "stop" },
        -- The embedded iframe now allows Slidev to request fullscreen itself; dual-screen presenter view is still
        -- handled by the system browser. The address is still the one filled by the host (the plugin cannot supply another).
        { label = T("Present in browser"), command = "open_browser", style = "primary" },
      },
    },
    {
      kind = "text",
      tone = "muted",
      text = T("Edits re-render automatically (Slidev's own hot reload). Use Slidev's full-screen control here, or present in a browser for speaker view."),
    },
  }
end

--- No session: first ask for the probe conclusion (**do not wait**, see `probe_async`), then speak based on it.
local function idle_blocks(nota, s)
  local p, want = probe_async(nota)
  local d = describe_probe(p, want)
  local blocks = {}

  -- Session still exists, but the process has exited (crashed on its own, or killed externally).
  -- ⚠️ This sentence must be distinct from "never started": in the former the user just clicked and is waiting for the screen,
  -- in the latter the panel was just opened. If merged, in the former case the user thinks the button did nothing.
  if s then
    blocks[#blocks + 1] = {
      kind = "text",
      tone = "danger",
      text = T("The preview process has exited (port %s). Below is its last output.", s.port),
    }
  end

  blocks[#blocks + 1] = { kind = "text", tone = d.tone, text = d.message }
  if d.detail ~= "" then
    blocks[#blocks + 1] = { kind = "text", tone = "muted", text = d.detail }
  end

  if last_error then
    blocks[#blocks + 1] = { kind = "text", tone = "danger", text = T("Last start failed: %s", last_error) }
  end

  -- Fact table: users can judge for themselves from these (e.g. "it checked a different directory", "installed but no theme").
  -- When the probe itself crashes, `command` is empty, so do not render this block — an empty table looks worse than none.
  -- ⚠️ Do not render `checking` either: that case has **only command and root** (no version, no theme yet);
  -- showing half a table makes users think "theme: not found" is a conclusion.
  if d.state ~= "checking" and p.command and p.command ~= "" then
    local items = { { label = T("Command"), value = p.command } }
    if p.version then
      items[#items + 1] = { label = T("Version"), value = p.version }
    end
    if p.root then
      items[#items + 1] = { label = T("Project root"), value = p.root }
    end
    -- ⚠️ This cell has **two rulers**; use whichever was queried:
    -- · `need_found ~= nil` ⇒ queried **the specific package this document needs** (fine);
    -- · otherwise ⇒ only queried "is this a Slidev project" (`marker_found`, coarse).
    -- Mixing the two makes users think "found" means their package was found — the 2026-09-26 incident
    -- was glossed over exactly this way (it showed "Subject: found" but ran with missing packages).
    local label, value, tone = T("Theme"), nil, nil
    if p.need_found ~= nil and want then
      label = T("Theme package")
      value = p.need_found and T("found `%s`", want.pkg) or T("no `%s`", want.pkg)
      tone = p.need_found and "success" or "warn"
    else
      value = p.marker_found and T("found") or T("no `@slidev/theme-*`")
      tone = p.marker_found and "success" or "warn"
    end
    items[#items + 1] = { label = label, value = value, tone = tone }
    blocks[#blocks + 1] = { kind = "fields", items = items }
  end

  -- Logs are only surfaced after a failure (users just viewing the preview don't need to read them).
  if last_error or (s ~= nil) then
    for _, b in ipairs(log_blocks(nota)) do
      blocks[#blocks + 1] = b
    end
  end

  -- ⚠️ If the button is **placed after the logs**, users must scroll past a screen of logs to reach it when something goes wrong.
  -- Logs are capped at 12 lines, so it's fine below — but there are only two or three buttons, so putting them on top is smoother.

  -- Still probing: keep only one path — "probe now if you can't wait".
  -- ⚠️ **Do not render "Try anyway" in this tier**: at this point we don't know whether it's installed; showing a "just force it" button
  -- amounts to drawing a conclusion for the user (the comment in the `unknown` tier states the same principle).
  if d.state == "checking" then
    blocks[#blocks + 1] = {
      kind = "buttons",
      items = { { label = T("Check now"), command = "recheck", style = "primary" } },
    }
    return blocks
  end

  local fallback = d.fallback == true
  local force = d.state ~= "ready" and not fallback
  local items = {
    {
      -- When probing fails, offer "Try anyway": **probing is an educated guess, not proof**
      -- (the theme may be installed elsewhere, the command may be outside PATH), so always keep a force-through path.
      label = fallback and T("Start without a theme")
        or (force and T("Try anyway") or T("Start preview")),
      command = "start",
      style = "primary",
      args = { force = force },
    },
    { label = T("Re-check"), command = "recheck" },
  }
  -- On the two "not installed" tiers, provide a link to the official site.
  -- ⚠️ The user's exact words on 2026-09-24 about the panel were "**if not, navigate to the official download guide**",
  -- and when it was split into a plugin this link was dropped along the way (`docs/07` BUG-35).
  -- ⚠️ **Do not show it in the `unknown` tier**: at that point whether it's installed is unknown; a "go install it" button
  -- would treat a guess as a conclusion — the comment in the description tier already fixes this rule.
  if d.state == "missing" then
    items[#items + 1] = { label = T("Open the official install guide"), command = "open_guide" }
  end
  blocks[#blocks + 1] = { kind = "buttons", items = items }

  return blocks
end

local function panel_content(nota)
  -- ⚠️ Query live, **no caching**: the process may have died on its own, or "Stop" may have just been clicked from the menu.
  local s = nota.devserver.status()
  if s and s.alive then
    return running_blocks(s)
  end
  return idle_blocks(nota, s)
end

-- ── Commands ──────────────────────────────────────────────────────────────────

--- Start the preview. In `args.force = true`, ignore the probe result and start anyway.
local function do_start(nota, force)
  -- ⚠️ **Probe fresh on every start** (no cache): the user just clicked the menu, so the conclusion we give
  -- must reflect the machine's current state, not the one from thirty seconds ago. The cost is an extra
  -- one or two seconds — negligible compared to the 180-second startup that follows.
  local p, want = probe_now(nota)
  local d = describe_probe(p, want)
  local theme_arg = theme_argument(p, want)

  if d.state ~= "ready" and not d.fallback and not force then
    -- **Don't start blindly**: first tell the user what's missing. The panel shows the same sentence (`describe_probe`),
    -- both share one source, so the menu and the panel never disagree.
    nota.ui.notify(d.message, "warn")
    nota.ui.refresh("preview")
    return { ok = false, error = d.message }
  end

  preview_title = nota.document.get_title()

  -- ⚠️ **Wrap in pcall**: `start` **throws** on failure (timeout, process won't start, killed),
  -- and "throwing" in a plugin means "this command crashed" — the frontend only sees a failed call,
  -- and the user can't see the cause. The following `notify` is what's meant for humans.
  local opts
  if theme_arg then
    opts = { vars = { theme_arg = theme_arg } }
  end
  local ok, res = pcall(nota.devserver.start, opts)
  if not ok then
    last_error = err_text(res)
    nota.ui.notify(T("The preview did not start: %s", last_error), "error")
    -- ⚠️ This **must come after notify**: the panel must be able to read `last_error` and the logs,
    -- and the frontend pulls once it receives the refresh event.
    nota.ui.refresh("preview")
    return { ok = false, error = last_error }
  end

  last_error = nil
  if theme_arg then
    nota.ui.notify(T("Preview started without a theme (port %d)", res.port), "success")
  else
    nota.ui.notify(T("Preview started (port %d)", res.port), "success")
  end
  nota.ui.refresh("preview")
  -- Present the running deck in the editor-wide panel instead of leaving it
  -- cramped in the dock. The user can still go back to the document.
  nota.ui.review("preview")
  return { ok = true, port = res.port, url = res.url }
end

--- Tear down. **The host kills the whole process tree + deletes the entry file** (this plugin can't touch processes).
local function do_stop(nota, silent)
  local had = nota.devserver.status()
  nota.devserver.stop()
  preview_title = nil
  if had then
    if not silent then
      nota.ui.notify(T("Preview stopped"), "info")
    end
    nota.ui.refresh("preview")
    nota.ui.review(nil)
  elseif not silent then
    nota.ui.notify(T("The preview is not running"), "warn")
  end
end

-- ── Lifecycle ──────────────────────────────────────────────────────────────

function M.on_load(nota)
  -- ⚠️ **First thing**: bind the text accessor to the table provided by the host (the `local T` section above).
  -- Calling `T` before this line only gets the original text — that's correct (`nota` doesn't exist yet).
  -- ⚠️ Local names are always ASCII: **Lua identifiers must not contain non-ASCII characters** (`local 一句`
  -- is a syntax error, not "runs but the compiler is unhappy"). This pitfall is in `plugins/README.md`
  -- recorded once; repeating it here is just from casually writing Chinese names. Put Chinese in comments and strings.
  T = function(fmt, ...)
    local s = nota.i18n and nota.i18n.text(fmt) or nil
    s = s or fmt
    if select("#", ...) > 0 then
      return string.format(s, ...)
    end
    return s
  end

  nota.command.register("start", function(args)
    local force = (args and args.force) == true
    return do_start(nota, force)
  end)

  nota.command.register("stop", function()
    do_stop(nota, false)
    return { ok = true }
  end)

  -- Probe once now (**wait on the spot**, overriding the host's cached result), then redraw the panel.
  -- Both "Re-detect" and "Detect now" go here: the former is "I installed something, take another look",
  -- the latter is "I can't wait for your background pass" — both want a conclusion **right now**.
  nota.command.register("recheck", function()
    local p = probe_now(nota)
    last_error = nil
    nota.ui.refresh("preview")
    return { ok = true, state = p.state }
  end)

  -- Hand this preview session to the system browser.
  -- ⚠️ Goes through `nota.devserver.open_in_browser`, **takes no arguments** — the only thing it can open is
  -- this plugin's own session address. This is not `nota.ui.open_url` (that one only allows https,
  -- while local preview is exactly http; see the host `lua/api/devserver.rs` file header for the criterion).
  -- ⚠️ The "View install guide on official site" button on the two "not installed" tiers is what really goes through `ui.open_url`
  -- — it targets an external site; the two paths each handle one side (the same rule is written in the capability table comment).
  nota.command.register("open_browser", function()
    local ok, err = pcall(nota.devserver.open_in_browser)
    if not ok then
      nota.ui.notify(tostring(err), "warn")
      return { ok = false, error = tostring(err) }
    end
    return { ok = true }
  end)

  -- View install guide on official site. **Only appears in the button group of the two "not installed" tiers** (`idle_blocks`).
  -- ⚠️ The address is the module-level constant `GUIDE_URL`; the reason is written on that line (that site is an SPA).
  -- ⚠️ Goes through `nota.ui.open_url` (`ui.open_url` is requested in the capability table) — that gate only allows
  -- `https://`; `GUIDE_URL` qualifies; switching to http will **error on the spot** (thrown by the host).
  nota.command.register("open_guide", function()
    local ok, err = pcall(nota.ui.open_url, GUIDE_URL)
    if not ok then
      nota.ui.notify(T("Could not open the browser: %s", tostring(err)), "warn")
      return { ok = false, error = tostring(err) }
    end
    return { ok = true }
  end)

  -- ── UI contribution ────────────────────────────────────────────────────────────
  --
  -- ⚠️ `wide = true`: slides are **landscape** (16:9). Embedding a frame in the right column's default width
  -- makes the text too small to read — the wide variant is for panels like "preview" (`docs/13` §panels).
  nota.ui.register_panel({
    id = "preview",
    title = "Slidev",
    location = "right",
    wide = true,
    -- ⚠️ **Runs fresh on every pull**, so this can only describe "how things are now".
    render = function()
      return panel_content(nota)
    end,
  })

  nota.ui.register_menu({
    label = T("Start Slidev preview"),
    command = "start",
    menu = "plugins",
  })

  nota.ui.register_menu({
    label = T("Stop Slidev preview"),
    command = "stop",
    menu = "plugins",
  })

  -- ⚠️ **Do nothing** here, and deliberately do not probe once here:
  -- `on_load` is synchronous; probing runs `npx` (up to 20 seconds),
  -- which would block app startup (the same rule is in the `nota.devserver` file header).
  -- When the panel is first opened, **start one background probe** (`probe_async`): that page first draws
  -- "Checking…", and after the probe the host tells the frontend to re-pull, then it switches to the conclusion.
end

function M.on_unload()
  -- ⚠️ **Cannot clean up** here, and it's not an omission: when the host calls `on_unload` it **does not pass `nota`**
  -- (`lua/mod.rs::unload` is `f.call::<()>(())`), so this function simply cannot get
  -- `nota.devserver`。
  --
  -- Cleanup is the **host's** responsibility: when the plugin is disabled, `plugin/mod.rs::set_enabled` actively
  -- stops the session attached to this plugin id (that process was started by the host, so the host should reap it).
  -- Worth recording: **"plugin disabled" and "plugin cleans up after itself" are not the same thing**;
  -- anything the host holds (processes, ports, shadow files) must be reaped on the host side.
end

return M
