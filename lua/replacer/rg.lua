---@module 'replacer.rg'
--- Match collection with selectable backend (the native one lives in `replacer.rg.vimgrep`, shared helpers in `replacer.rg.scan`).
---
--- Backends:
---   - ripgrep : fast, honors .gitignore / --type / --glob (requires `rg`)
---   - vimgrep : native Lua scanner (no external deps), used as automatic
---               fallback when ripgrep is unavailable or when forced via config.
---
--- Both backends:
---   - emit one RP_Match per occurrence (multiple hits on a line -> multiple
---     selectable entries),
---   - operate on byte offsets (col0) to stay consistent with apply.lua,
---   - honor `cfg.file_types` / `cfg.globs` / `cfg.exclude` filters,
---   - restrict to `cfg._line_range` (a {l1,l2} span) when present.
---
--- A modified, file-backed buffer is scanned from its in-memory content to avoid
--- stale coordinates against the on-disk file.

local notify = require("replacer.util.notify")
local spawn_env = require("lib.nvim.cross.run.env")

local scan = require("replacer.rg.scan")
local vimgrep = require("replacer.rg.vimgrep")

local new_progress = scan.new_progress
local find_all_occurrences = scan.find_all_occurrences

local M = {}

--------------------------------------------------------------------------------
-- Buffer-aware fast path
--------------------------------------------------------------------------------

---@internal
---@param path string
---@return boolean modified, integer|nil bufnr
local function is_buffer_modified(path)
  local bufnr = require("replacer.util.buffer").exact(path)
  if bufnr == -1 then
    return false, nil
  end
  if not vim.api.nvim_buf_is_loaded(bufnr) then
    return false, nil
  end
  return vim.bo[bufnr].modified, bufnr
end

---@internal
---@param old string
---@param bufnr integer
---@param cfg RP_RG_Config
---@return RP_Match[]
local function collect_from_buffer(old, bufnr, cfg)
  local path = vim.api.nvim_buf_get_name(bufnr)
  local lines = vim.api.nvim_buf_get_lines(bufnr, 0, -1, false)
  local matches = {}
  local id = 0

  for lnum, line in ipairs(lines) do
    local occs = find_all_occurrences(line, old, cfg.literal)
    for _, occ in ipairs(occs) do
      id = id + 1
      -- id is the running occurrence count, so it is also the next array index.
      matches[id] = {
        id = id,
        path = path,
        lnum = lnum,
        col0 = occ.start0,
        old = occ.text,
        line = line,
      }
    end
  end
  return matches
end

--------------------------------------------------------------------------------
-- ripgrep backend
--------------------------------------------------------------------------------

---@internal
--- Build the ripgrep argument vector from config + filters.
---@param old string
---@param roots string[]
---@param cfg RP_RG_Config
---@return string[]
local function build_rg_args(old, roots, cfg)
  -- --crlf: the \r of a CRLF file belongs to the line end, as in a buffer
  local args = { "rg", "--json", "-n", "--column", "--hidden", "-o", "--crlf" }

  if cfg.smart_case then
    args[#args + 1] = "-S"
  else
    -- said outright: a "--smart-case" or "-i" in the user's ripgrep config would apply otherwise
    args[#args + 1] = "--case-sensitive"
  end
  if cfg.literal then
    args[#args + 1] = "--fixed-strings"
  end
  if cfg.hidden == false then
    for i = #args, 1, -1 do
      if args[i] == "--hidden" then
        table.remove(args, i)
      end
    end
  end
  if cfg.git_ignore == false then
    args[#args + 1] = "--no-ignore"
  end
  if cfg.safe_mode and cfg.max_file_size and cfg.max_file_size > 0 then
    args[#args + 1] = "--max-filesize"
    -- digits only: `tostring` writes a huge limit as 9.007199254741e+15, which rg refuses
    args[#args + 1] = string.format("%.0f", cfg.max_file_size)
  end

  -- Filters
  for _, ft in ipairs(cfg.file_types or {}) do
    args[#args + 1] = "--type"
    args[#args + 1] = ft
  end
  for _, g in ipairs(cfg.globs or {}) do
    args[#args + 1] = "--glob"
    args[#args + 1] = g
  end
  for _, ex in ipairs(cfg.exclude or {}) do
    -- A bare word excludes a directory subtree anywhere; an explicit glob is used as-is.
    if not ex:find("[*/?%[]") then
      args[#args + 1] = "--glob"
      args[#args + 1] = "!**/" .. ex .. "/**"
      args[#args + 1] = "--glob"
      args[#args + 1] = "!" .. ex
    else
      args[#args + 1] = "--glob"
      args[#args + 1] = "!" .. ex
    end
  end

  -- after every glob of the user: the later one wins in rg, so a glob like "*" would take .git back in
  if cfg.exclude_git_dir then
    args[#args + 1] = "--glob"
    args[#args + 1] = "!.git"
  end

  -- "-e": without it a pattern that starts with "-" (a Lua comment, a flag) is
  -- read as an option of rg.
  args[#args + 1] = "-e"
  args[#args + 1] = old
  for i = 1, #roots do
    args[#args + 1] = roots[i]
  end
  return args
end

---@type table<string, true> Files already named as holding lines that are not UTF-8, per search.
local undecodable = {}

---@internal
--- Parse one line of ripgrep `--json` stdout (a single event, no trailing
--- newline) into the matches it produces, continuing id numbering from
--- `id_start`. Non-match events (begin/end/summary) and malformed JSON
--- produce no matches. Factored out of parse_rg_json so the streaming
--- collector (collect_streaming) can reuse the exact same per-event logic
--- incrementally instead of only at the end of a full stdout blob.
---@param line string
---@param old string
---@param cfg RP_RG_Config
---@param id_start integer
---@return RP_Match[] matches, integer next_id
local function parse_rg_json_line(line, old, cfg, id_start)
  ---@type RP_Match[]
  local matches = {}
  local id = id_start

  local okj, ev = pcall(vim.json.decode, line)
  if okj and ev and ev.type == "match" and ev.data then
    local d = ev.data
    local path = (d.path and d.path.text) or ""
    local lnum = d.line_number or 0
    local text = (d.lines and d.lines.text) or ""
    local submatches = d.submatches

    -- A line that is not UTF-8 comes as `bytes`: its columns are not the buffer's, and there is no
    -- text to check them (or a word boundary) against. Nothing of it is replaced.
    if path ~= "" and d.lines and d.lines.text == nil and d.lines.bytes ~= nil then
      if not undecodable[path] then
        undecodable[path] = true
        vim.schedule(function()
          notify.warn(
            ("%s: matches in lines that are not UTF-8 are left out"):format(
              vim.fn.fnamemodify(path, ":.")
            )
          )
        end)
      end
      return matches, id
    end

    if path ~= "" and lnum > 0 then
      local line_text = tostring(text):gsub("\r?\n$", "")

      if submatches and #submatches > 0 then
        if #submatches == 1 then
          -- Defensive: rg may report one submatch where the line holds several.
          local local_occ = find_all_occurrences(line_text, old, cfg.literal)
          if #local_occ > 1 then
            for _, occ in ipairs(local_occ) do
              id = id + 1
              matches[#matches + 1] = {
                id = id,
                path = path,
                lnum = lnum,
                col0 = occ.start0,
                old = occ.text,
                line = line_text,
              }
            end
          else
            local sm = submatches[1]
            if type(sm.start) == "number" then
              id = id + 1
              matches[#matches + 1] = {
                id = id,
                path = path,
                lnum = lnum,
                col0 = sm.start,
                old = (sm.match and sm.match.text) or old or "",
                line = line_text,
              }
            end
          end
        else
          for _, sm in ipairs(submatches) do
            if type(sm.start) == "number" then
              id = id + 1
              matches[#matches + 1] = {
                id = id,
                path = path,
                lnum = lnum,
                col0 = sm.start,
                old = (sm.match and sm.match.text) or old or "",
                line = line_text,
              }
            end
          end
        end
      else
        for _, occ in ipairs(find_all_occurrences(line_text, old, cfg.literal)) do
          id = id + 1
          matches[#matches + 1] = {
            id = id,
            path = path,
            lnum = lnum,
            col0 = occ.start0,
            old = occ.text,
            line = line_text,
          }
        end
      end
    end
  end

  return matches, id
end

---@internal
--- Parse ripgrep `--json` stdout into a flat list of matches.
---@param stdout string
---@param old string
---@param cfg RP_RG_Config
---@return RP_Match[]
local function parse_rg_json(stdout, old, cfg)
  ---@type RP_Match[]
  local matches = {}
  local id = 0

  for line in string.gmatch((stdout or ""), "([^\n]+)\n?") do
    local line_matches, next_id = parse_rg_json_line(line, old, cfg, id)
    id = next_id
    for _, m in ipairs(line_matches) do
      matches[#matches + 1] = m
    end
  end

  return matches
end

---@internal
--- ripgrep exits 2 as soon as ONE path is unreadable (broken symlink, locked
--- file, ...) even though every other file was searched fine. Treat the run as
--- a partial success when stderr consists solely of per-path I/O errors
--- (`rg: <path>: ... (os error N)`); a bad regex or flag still fails.
---@param code integer
---@param stderr string|nil
---@return boolean
local function is_partial_failure(code, stderr)
  if code ~= 2 or not stderr or not stderr:match("%S") then
    return false
  end
  for line in stderr:gmatch("[^\r\n]+") do
    if not line:match("^rg: .+%(os error %d+%)%s*$") then
      return false
    end
  end
  return true
end

---@internal
--- The exit code of a finished rg. `vim.system` reports a process a signal ended (killed, cancelled) as
--- `code = 0, signal = N`, on Windows as `code = 1, signal = N`, and 1 is rg's "no match"; its output is cut
--- short, so it counts as failed (128 + N, what a shell says).
---@param obj vim.SystemCompleted|nil  nil: it did not end, not even when killed at its time limit
---@return integer
local function exit_code(obj)
  if not obj then
    return 124
  end
  local signal = obj.signal or 0
  return signal ~= 0 and 128 + signal or obj.code
end

---@internal
--- Normalise rg's exit code: a partial failure (see is_partial_failure) is
--- reported to the user as a warning and counts as success (0).
---@param code integer
---@param stderr string|nil
---@return integer
local function tolerate_partial_failure(code, stderr)
  if not is_partial_failure(code, stderr) then
    return code
  end
  local _, n = stderr:gsub("[^\r\n]+", "")
  notify.warn(string.format("%d unreadable path(s) skipped (broken symlink?)", n))
  return 0
end

---@internal
--- Run ripgrep synchronously and parse the result. Errors are returned (not
--- notified here) so the calling layer decides how to surface them — matches
--- the async sibling `collect_ripgrep_async` below.
---@param old string
---@param roots string[]
---@param cfg RP_RG_Config
---@return RP_Match[], RP_Error|nil
local function collect_ripgrep(old, roots, cfg)
  local args = build_rg_args(old, roots, cfg)
  if vim.system then
    local argv = require("replacer.start_argv")(args)
    local obj = require("replacer.start_text").system(argv, spawn_env.apply({ text = true })):wait()
    local code = tolerate_partial_failure(exit_code(obj), obj and obj.stderr)
    if code ~= 0 and code ~= 1 then
      return {}, require("replacer.error").search_error("rg failed", obj and obj.stderr or nil)
    end
    return parse_rg_json(obj and obj.stdout or "", old, cfg), nil
  end
  local ok_run, out = require("lib.nvim.cross.run_argv").run_blocking_captured(args)
  if not ok_run and vim.v.shell_error ~= 1 then
    return {}, require("replacer.error").search_error("rg failed (sync)", out or nil)
  end
  return parse_rg_json(out, old, cfg), nil
end

--- Minimum time between progress redraws while streaming stdout. Prevents
--- flooding a "notify" style that cannot replace in place (no nvim-notify)
--- with one notification per stdout chunk on large searches.
---@return integer
local function progress_throttle_ms()
  local ok, config = pcall(require, "replacer.config")
  if not ok or type(config.get) ~= "function" then
    return 100
  end
  local n = (config.get() or {}).progress_throttle_ms
  return (type(n) == "number" and n >= 0) and n or 100
end

---@internal
--- Run ripgrep asynchronously (non-blocking). Falls back to sync when
--- `vim.system` is unavailable. Errors are passed to `on_done` (not notified
--- here) so the calling layer decides how to surface them.
---@param old string
---@param roots string[]
---@param cfg RP_RG_Config
---@param on_done fun(items: RP_Match[]|nil, err: RP_Error|nil)
local function collect_ripgrep_async(old, roots, cfg, on_done)
  if not vim.system then
    on_done(collect_ripgrep(old, roots, cfg), nil)
    return
  end
  local args = build_rg_args(old, roots, cfg)
  local h = new_progress(cfg)

  local chunks, n_chunks = {}, 0
  local match_count = 0
  -- Leading only: a progress line dropped inside the window is replaced by the next one.
  local progress = require("lib.nvim.patterns.throttle").new(function()
    vim.schedule(function()
      h:update({ text = string.format("%d match(es) found…", match_count) })
    end)
  end, progress_throttle_ms(), { trailing = false })

  local proc = require("replacer.start_text").system(
    require("replacer.start_argv")(args),
    spawn_env.apply({
      text = true,
      stdout = function(_, data)
        if not data then
          return
        end
        n_chunks = n_chunks + 1
        chunks[n_chunks] = data
        if not h then
          return
        end
        for _ in data:gmatch('"type":"match"') do
          match_count = match_count + 1
        end
        progress.call()
      end,
    }),
    function(obj)
      -- on_exit runs off the main loop; re-enter it before any vim.* work.
      vim.schedule(function()
        local code = tolerate_partial_failure(exit_code(obj), obj and obj.stderr)
        if code ~= 0 and code ~= 1 then
          local err = (h and h.cancelled)
              and require("replacer.error").search_error("search cancelled")
            or require("replacer.error").search_error("ripgrep failed", obj and obj.stderr or nil)
          if h then
            h:cancel("search failed")
          end
          on_done(nil, err)
          return
        end
        local items = parse_rg_json(table.concat(chunks), old, cfg)
        if h then
          local files, n_files = {}, 0
          for _, it in ipairs(items) do
            if not files[it.path] then
              files[it.path] = true
              n_files = n_files + 1
            end
          end
          h:finish(string.format("%d match(es) in %d file(s)", #items, n_files))
        end
        on_done(items, nil)
      end)
    end
  )

  if h then
    h:on_cancel(function()
      pcall(function()
        proc:kill(15)
      end)
    end)
  end
end

--------------------------------------------------------------------------------
-- Backend selection
--------------------------------------------------------------------------------

---@internal
--- Resolve the effective search backend, applying the ripgrep->vimgrep fallback.
---@param cfg RP_RG_Config
---@return "ripgrep"|"vimgrep"
local function pick_backend(cfg)
  local want = cfg.search_engine or "auto"
  local has_rg = require("lib.nvim.cross.executable").installed("rg")
  if want == "vimgrep" then
    return "vimgrep"
  end
  if want == "ripgrep" then
    if has_rg then
      return "ripgrep"
    end
    notify.warn("ripgrep not found — falling back to vimgrep")
    return "vimgrep"
  end
  return has_rg and "ripgrep" or "vimgrep"
end

---@internal
--- Restrict items to cfg._line_range (a {l1,l2} span) when present.
---@param items RP_Match[]
---@param cfg RP_RG_Config
---@return RP_Match[]
local function apply_line_range(items, cfg)
  local range = cfg._line_range
  if type(range) ~= "table" then
    return items
  end
  local l1, l2 = range[1], range[2]
  if type(l1) ~= "number" or type(l2) ~= "number" then
    return items
  end
  local out = {}
  local n = 0
  for _, it in ipairs(items) do
    if it.lnum >= l1 and it.lnum <= l2 then
      n = n + 1
      out[n] = it
    end
  end
  return out
end

---@internal
--- True when `char` (one whole character, or nil at the line's end) belongs to a
--- word: a letter, a digit or an underscore, in any script, as for ripgrep's `-w`.
---@param char string|nil
---@return boolean
local function is_word_char(char)
  if char == nil or char == "" then
    return false
  end
  if #char == 1 then
    return char:match("[%w_]") ~= nil
  end
  local class = vim.fn.charclass(char)
  return class >= 2 and class ~= 3 -- 3: emoji
end

---@internal
--- The character that ends right before byte `col0` of `line`, and the one that
--- starts at byte `stop0`. Only the four bytes a character can have are looked at:
--- with the whole line, a long one with many matches took minutes.
---@param line string
---@param col0 integer
---@param stop0 integer
---@return string|nil before, string|nil after
local function neighbours(line, col0, stop0)
  return line:sub(math.max(1, col0 - 3), col0):match("[%z\1-\127\192-\255][\128-\191]*$"),
    line:sub(stop0 + 1, stop0 + 4):match("^[%z\1-\127\192-\255][\128-\191]*")
end

---@internal
--- Restrict items to whole-word matches: the character immediately before the
--- match and the one immediately after it (if any) must NOT belong to a word.
--- A no-op unless cfg.word_boundary is set.
---@param items RP_Match[]
---@param cfg RP_RG_Config
---@return RP_Match[]
local function apply_word_boundary(items, cfg)
  if not cfg.word_boundary then
    return items
  end
  local out, n = {}, 0
  for _, it in ipairs(items) do
    local line = it.line or ""
    local before, after = neighbours(line, it.col0, it.col0 + #(it.old or ""))
    if not is_word_char(before) and not is_word_char(after) then
      n = n + 1
      out[n] = it
    end
  end
  return out
end

---@internal
--- Drop matches that fall inside a string/comment Tree-sitter node
--- (best-effort, fails open — see replacer.tscode). A no-op unless
--- cfg.code_only is set. Reads each affected file once, grouped by path.
---@param items RP_Match[]
---@param cfg RP_RG_Config
---@return RP_Match[]
local function apply_code_only(items, cfg)
  if not cfg.code_only or #items == 0 then
    return items
  end
  local tscode = require("replacer.tscode")

  ---@type table<string, string>
  local content_cache = {}
  local function read(path)
    local cached = content_cache[path]
    if cached ~= nil then
      return cached
    end
    local ok, fh = pcall(io.open, path, "r")
    local content = (ok and fh) and fh:read("*a") or ""
    if ok and fh then
      fh:close()
    end
    content_cache[path] = content
    return content
  end

  local out, n = {}, 0
  for _, it in ipairs(items) do
    local content = read(it.path)
    if
      content == "" or not tscode.is_in_string_or_comment(it.path, content, it.lnum - 1, it.col0)
    then
      n = n + 1
      out[n] = it
    end
  end
  return out
end

---@internal
--- Compose every post-collection, cfg-driven filter (line range, word
--- boundary, code-only) into one call so every backend/scope combination
--- applies them identically.
---@param items RP_Match[]
---@param cfg RP_RG_Config
---@return RP_Match[]
local function post_filter(items, cfg)
  return apply_code_only(apply_word_boundary(apply_line_range(items, cfg), cfg), cfg)
end

--------------------------------------------------------------------------------
-- Public entry
--------------------------------------------------------------------------------

---@class RP_SearchBackend
---@field collect fun(old: string, roots: string[], cfg: RP_RG_Config): RP_Match[], RP_Error|nil
---@field collect_async fun(old: string, roots: string[], cfg: RP_RG_Config, on_done: fun(items: RP_Match[]|nil, err: RP_Error|nil))

-- Time limits of the two blocking rg calls behind `--type`/`--glob`/`--exclude` on named files. Neither searches
-- contents: one prints rg's type table, one lists a single folder. When a limit hits, nothing is searched.
local TYPE_LIST_TIMEOUT_MS = 10000
local LIST_TIMEOUT_MS = 30000

---@internal
--- Why a blocking rg call that did not succeed failed, in words; never empty.
---@param obj vim.SystemCompleted|nil
---@param what string
---@param limit_ms integer
---@return string
local function why_failed(obj, what, limit_ms)
  if not obj or obj.code == 124 then
    return string.format("%s did not finish within %d s", what, limit_ms / 1000)
  end
  if (obj.signal or 0) ~= 0 then
    return string.format("%s was ended by signal %d", what, obj.signal)
  end
  if obj.stderr and obj.stderr:match("%S") then
    return obj.stderr
  end
  return string.format("%s exited with %d", what, obj.code)
end

---@internal
--- A match of a file name against the ripgrep types in `cfg.file_types`, from `rg --type-list`.
---@param cfg RP_RG_Config
---@return (fun(name: string): boolean)|nil matches
---@return string|nil why  # why rg could not say
local function rg_type_matcher(cfg)
  local opts = spawn_env.apply({ text = true, timeout = TYPE_LIST_TIMEOUT_MS })
  local obj = require("replacer.start_text")
    .system(require("replacer.start_argv")({ "rg", "--type-list" }), opts)
    :wait()
  if exit_code(obj) ~= 0 then
    return nil, why_failed(obj, "rg --type-list", TYPE_LIST_TIMEOUT_MS)
  end
  local of_type = {} ---@type table<string, string>
  for line in (obj.stdout or ""):gmatch("[^\r\n]+") do
    local ft, globs = line:match("^([^:]+):%s*(.*)$")
    if ft then
      of_type[ft] = globs
    end
  end
  local patterns = {} ---@type string[]
  for _, ft in ipairs(cfg.file_types) do
    if not of_type[ft] then
      return nil, "unrecognized file type: " .. ft
    end
    for glob in of_type[ft]:gmatch("[^%s]+") do
      patterns[#patterns + 1] = vim.fn.glob2regpat((glob:gsub(",$", "")))
    end
  end
  return function(name)
    for _, pattern in ipairs(patterns) do
      if vim.fn.match(name, pattern) >= 0 then
        return true
      end
    end
    return false
  end
end

---@internal
--- The roots without the named files that `--type`, `--glob` and `--exclude` leave out. ripgrep searches a file it is
--- given whatever these say, so the excludes are matched against the file and its directories here, and `rg --files`
--- is asked, per folder, which of them pass `--type` and `--glob`; the native backend has its own filter. A buffer
--- that was never saved is not listed by rg and is judged by its name. When rg cannot answer, nothing is searched:
--- a file that should be left out must not be replaced.
---@param roots string[]
---@param cfg RP_RG_Config
---@return string[] kept
---@return RP_Error|nil err
local function filtered_roots(roots, cfg)
  if #(cfg.file_types or {}) == 0 and #(cfg.globs or {}) == 0 and #(cfg.exclude or {}) == 0 then
    return roots
  end
  local native = pick_backend(cfg) ~= "ripgrep"
  local listed = {} ---@type table<string, table<string, boolean>|false>
  local fold = vim.fn.has("win32") == 1 and string.lower or function(s)
    return s
  end

  local why = nil ---@type string|nil

  ---@param dir string
  ---@return table<string, boolean>|false
  local function passing(dir)
    -- "--follow": a named symlink counts like the file it points to; without it the link is not listed at all
    local args = { "rg", "--files", "--follow", "--hidden", "--no-ignore", "--max-depth", "1" }
    for _, ft in ipairs(cfg.file_types or {}) do
      vim.list_extend(args, { "--type", ft })
    end
    -- unlike in a search, the user's globs win here: they can take in a file that is named (a ".git" file)
    if cfg.exclude_git_dir then
      vim.list_extend(args, { "--glob", "!.git" })
    end
    local all = build_rg_args("", {}, vim.tbl_extend("force", cfg, { exclude_git_dir = false }))
    for i, arg in ipairs(all) do
      if arg == "--glob" then
        vim.list_extend(args, { arg, all[i + 1] })
      end
    end
    args[#args + 1] = dir
    local opts = spawn_env.apply({ text = true, timeout = LIST_TIMEOUT_MS })
    local obj =
      require("replacer.start_text").system(require("replacer.start_argv")(args), opts):wait()
    local code = exit_code(obj) -- a list cut short (time limit, signal) is a failure, not a shorter list
    -- 1: nothing in this folder passes. 2 with only unreadable paths (a broken link beside the file): the list holds
    local unreadable_only = code == 2
    for line in (obj and obj.stderr or ""):gmatch("[^\r\n]+") do
      unreadable_only = unreadable_only and line:find("(os error ", 1, true) ~= nil
    end
    if code ~= 0 and code ~= 1 and not unreadable_only then
      why = why_failed(obj, "rg --files", LIST_TIMEOUT_MS)
      return false
    end
    local names = {}
    for line in (obj and obj.stdout or ""):gmatch("[^\r\n]+") do
      names[fold(vim.fn.fnamemodify(line, ":t"))] = true
    end
    return names
  end

  local types = nil ---@type (fun(name: string): boolean)|nil

  local kept = {} ---@type string[]
  for _, root in ipairs(roots) do
    local keep = true
    local on_disk = vim.fn.filereadable(root) == 1
    if vim.fn.isdirectory(root) == 0 and (on_disk or is_buffer_modified(root)) then
      if native then
        if on_disk then
          keep = vimgrep.passes_filters(root, cfg)
        else
          keep = vimgrep.passes_name_filters(root, cfg)
        end
      elseif vimgrep.excludes_named(root, cfg.exclude) then
        keep = false
      elseif vim.system and on_disk then
        local dir = vim.fn.fnamemodify(root, ":p:h")
        if listed[dir] == nil then
          listed[dir] = passing(dir)
        end
        keep = listed[dir] ~= false and listed[dir][fold(vim.fn.fnamemodify(root, ":t"))] == true
      elseif vim.system then
        if #(cfg.file_types or {}) > 0 and not types then
          types, why = rg_type_matcher(cfg)
        end
        local rest = vim.tbl_extend("force", cfg, { exclude = {} })
        if not types then
          rest.file_types = {}
        end
        keep = why == nil and vimgrep.passes_name_filters(root, rest, nil, types)
      end
    end
    if why then
      return {},
        require("replacer.error").search_error(
          "ripgrep could not apply --type/--glob/--exclude to the named files; nothing is searched",
          why
        )
    end
    if keep then
      kept[#kept + 1] = root
    end
  end
  return kept, nil
end

---@internal
--- One entry per search backend, keyed by what `pick_backend` returns. A third
--- backend is one more entry here; the public functions below do not branch on
--- backend names.
---@type table<string, RP_SearchBackend>
local BACKENDS = {
  ripgrep = { collect = collect_ripgrep, collect_async = collect_ripgrep_async },
  vimgrep = {
    collect = function(old, roots, cfg)
      return vimgrep.collect(old, roots, cfg), nil
    end,
    collect_async = vimgrep.collect_async,
  },
}

---@internal
--- The in-memory matches when `roots` is one modified, file-backed buffer (the
--- disk would miss the unsaved edits), else nil.
---@param old string
---@param roots string[]
---@param cfg RP_RG_Config
---@return RP_Match[]|nil
local function modified_buffer_matches(old, roots, cfg)
  if #roots ~= 1 then
    return nil
  end
  local modified, bufnr = is_buffer_modified(roots[1])
  if not (modified and bufnr) then
    return nil
  end
  notify.info("scanning modified buffer instead of disk")
  return post_filter(collect_from_buffer(old, bufnr, cfg), cfg)
end

--- Collect matches for `old` under `roots` using the configured backend.
--- Errors from the ripgrep backend are returned (not notified here) so the
--- calling layer decides how to surface them — matches `M.collect_async`.
---@param old string
---@param roots string[]
---@param cfg RP_RG_Config
---@return RP_Match[], RP_Error|nil
function M.collect(old, roots, cfg)
  undecodable = {}
  local filter_err
  roots, filter_err = filtered_roots(roots, cfg)
  if filter_err then
    return {}, filter_err
  end
  if #roots == 0 then
    -- never hand rg no path at all: it would search the working directory
    return {}, nil
  end
  local buffered = modified_buffer_matches(old, roots, cfg)
  if buffered then
    return buffered, nil
  end
  local items, err = BACKENDS[pick_backend(cfg)].collect(old, roots, cfg)
  return post_filter(items, cfg), err
end

--- Collect matches asynchronously, invoking `on_done(items, err)` when ready.
--- Both ripgrep and the native vimgrep backend run non-blocking (no UI freeze
--- on large repos); only the modified-buffer fast path completes synchronously
--- and calls `on_done` immediately. Errors are reported via `err` (the caller
--- notifies).
---@param old string
---@param roots string[]
---@param cfg RP_RG_Config
---@param on_done fun(items: RP_Match[]|nil, err: RP_Error|nil)
---@return nil
function M.collect_async(old, roots, cfg, on_done)
  undecodable = {}
  local filter_err
  roots, filter_err = filtered_roots(roots, cfg)
  if filter_err then
    on_done(nil, filter_err)
    return
  end
  if #roots == 0 then
    on_done({}, nil)
    return
  end
  local buffered = modified_buffer_matches(old, roots, cfg)
  if buffered then
    on_done(buffered, nil)
    return
  end
  BACKENDS[pick_backend(cfg)].collect_async(old, roots, cfg, function(items, err)
    if err then
      on_done(nil, err)
    else
      on_done(post_filter(items or {}, cfg), nil)
    end
  end)
end

--- Collect matches, invoking `on_batch(new_items)` incrementally as
--- complete ripgrep --json lines arrive (already post_filter'd, so a batch
--- is exactly what a caller would show immediately) and `on_done(items,
--- err)` once at the end with everything collected. Backs --stream.
---
--- Only the ripgrep backend streams incrementally; the modified-buffer
--- fast path and the vimgrep backend (no incremental JSON to parse) fall
--- back to a single on_batch call with everything at once, so callers can
--- rely on a consistent on_batch/on_done contract regardless of backend.
---@param old string
---@param roots string[]
---@param cfg RP_RG_Config
---@param on_batch fun(new_items: RP_Match[])
---@param on_done fun(items: RP_Match[]|nil, err: RP_Error|nil)
---@return nil
function M.collect_streaming(old, roots, cfg, on_batch, on_done)
  undecodable = {}
  local filter_err
  roots, filter_err = filtered_roots(roots, cfg)
  if filter_err then
    on_done(nil, filter_err)
    return
  end
  if #roots == 0 then
    on_done({}, nil)
    return
  end
  local buffered = modified_buffer_matches(old, roots, cfg)
  if buffered then
    if #buffered > 0 then
      on_batch(buffered)
    end
    on_done(buffered, nil)
    return
  end

  if pick_backend(cfg) ~= "ripgrep" or not vim.system then
    M.collect_async(old, roots, cfg, function(items, err)
      if items and #items > 0 then
        on_batch(items)
      end
      on_done(items, err)
    end)
    return
  end

  local args = build_rg_args(old, roots, cfg)
  local h = new_progress(cfg)

  ---@type RP_Match[]
  local all_items = {}
  local id, buf_tail = 0, ""

  --- Feed one stdout chunk: extract every complete line (a chunk boundary
  --- can land mid-line), parse+filter them into one batch, and hand that
  --- batch to on_batch. Any trailing partial line is kept for the next call.
  ---@param chunk string
  local function feed(chunk)
    local data = buf_tail .. chunk
    local last_nl = data:match(".*\n()") -- byte index just past the last \n, or nil
    local complete, rest
    if last_nl then
      complete, rest = data:sub(1, last_nl - 1), data:sub(last_nl)
    else
      complete, rest = "", data
    end
    buf_tail = rest
    if complete == "" then
      return
    end

    ---@type RP_Match[]
    local raw_batch = {}
    for line in complete:gmatch("([^\n]+)") do
      local line_matches, next_id = parse_rg_json_line(line, old, cfg, id)
      id = next_id
      for _, m in ipairs(line_matches) do
        raw_batch[#raw_batch + 1] = m
      end
    end
    if #raw_batch == 0 then
      return
    end

    local batch = post_filter(raw_batch, cfg)
    if #batch == 0 then
      return
    end
    for _, m in ipairs(batch) do
      all_items[#all_items + 1] = m
    end
    on_batch(batch)
  end

  local proc = require("replacer.start_text").system(
    require("replacer.start_argv")(args),
    spawn_env.apply({
      text = true,
      stdout = function(_, data)
        if not data then
          return
        end
        vim.schedule(function()
          feed(data)
          if h then
            h:update({ text = string.format("%d match(es) found…", #all_items) })
          end
        end)
      end,
    }),
    function(obj)
      vim.schedule(function()
        if buf_tail ~= "" then
          feed("\n")
        end -- flush a trailing line with no final newline

        local code = tolerate_partial_failure(exit_code(obj), obj and obj.stderr)
        if code ~= 0 and code ~= 1 then
          local err = (h and h.cancelled)
              and require("replacer.error").search_error("search cancelled")
            or require("replacer.error").search_error("ripgrep failed", obj and obj.stderr or nil)
          if h then
            h:cancel("search failed")
          end
          on_done(nil, err)
          return
        end

        if h then
          local files, n_files = {}, 0
          for _, it in ipairs(all_items) do
            if not files[it.path] then
              files[it.path] = true
              n_files = n_files + 1
            end
          end
          h:finish(string.format("%d match(es) in %d file(s)", #all_items, n_files))
        end
        on_done(all_items, nil)
      end)
    end
  )

  if h then
    h:on_cancel(function()
      pcall(function()
        proc:kill(15)
      end)
    end)
  end
end

return M
