---@module 'replacer.rg.vimgrep'
--- Native Lua search backend of `replacer.rg`: walks the roots itself (no external
--- dependency), used as the automatic fallback when ripgrep is unavailable or when
--- forced via config. `collect` blocks; `collect_async` scans in event-loop chunks.
---
---@see replacer.rg

local notify = require("replacer.util.notify")
local encoding = require("replacer.encoding")
local scan = require("replacer.rg.scan")

local M = {}

---@internal
--- Sniff the first 512 bytes of `path` for a NUL byte (the classic
--- binary-file heuristic used by grep/git/etc).
---@param path string
---@return boolean
local function is_binary_file(path)
  local ok, fh = pcall(io.open, path, "rb")
  if not ok or not fh then
    return false
  end
  local chunk = fh:read(512)
  fh:close()
  return chunk ~= nil and chunk:find("\0", 1, true) ~= nil
end

---@class RP_ExcludeGlob
---@field parts (vim.regex|"**")[]  # one per path component
---@field whole_path boolean        # has a slash inside: may start above the scope
---@field dir_only boolean          # ends in a slash: names a directory

---@type table<string, RP_ExcludeGlob|false>
local exclude_globs = {}

---@internal
--- An exclude glob, split at its slashes, so that a "*" does not reach over one.
---@param glob string
---@return RP_ExcludeGlob|false  # false: not a valid glob
local function parse_exclude(glob)
  local parsed = exclude_globs[glob]
  if parsed == nil then
    local bare = glob:gsub("/+$", "")
    local ok, parts = pcall(function()
      return vim.tbl_map(function(part)
        return part == "**" and part or vim.regex("\\C" .. vim.fn.glob2regpat(part))
      end, vim.split(bare, "/", { plain = true, trimempty = true }))
    end)
    parsed = ok
        and #parts > 0
        and { parts = parts, whole_path = bare:find("/", 1, true) ~= nil, dir_only = bare ~= glob }
      or false
    exclude_globs[glob] = parsed
  end
  return parsed
end

---@internal
--- Whether the glob, from its part `g` on, names the file or a directory above it,
--- starting at component `p` of the path.
---@param glob RP_ExcludeGlob
---@param g integer
---@param names string[]
---@param p integer
---@return boolean
local function names_path(glob, g, names, p)
  local part = glob.parts[g]
  if part == nil then
    return not glob.dir_only or p <= #names
  end
  if p > #names then
    return false
  end
  if part == "**" then
    for from = p, #names do
      if names_path(glob, g + 1, names, from) then
        return true
      end
    end
    return false
  end
  return part:match_str(names[p]) ~= nil and names_path(glob, g + 1, names, p + 1)
end

---@internal
--- Whether the exclude glob `glob` names this file or a directory it lies in, as for
--- ripgrep: one without a slash is held against every name below the scope, one with a
--- slash against the path, wherever it starts there.
---@param path string
---@param rel string  # the part of `path` below the scope
---@param glob string
---@return boolean
local function excluded_by_glob(path, rel, glob)
  local parsed = parse_exclude(glob)
  if not parsed then
    return false
  end
  local text = (parsed.whole_path and path or rel):gsub("\\", "/")
  local names = vim.split(text, "/", { plain = true, trimempty = true })
  for from = 1, #names do
    if names_path(parsed, 1, names, from) then
      return true
    end
  end
  return false
end

local fold = vim.fn.has("win32") == 1 and string.lower or function(s)
  return s
end

---@internal
--- `path` with the directory links of the part that exists resolved (macOS: `/var` is `/private/var`, which is what
--- `getcwd` answers). The name of the file stays as given.
---@param path string
---@return string
local function resolved(path)
  local uv = vim.uv or vim.loop
  local dir, rest = path, ""
  while true do
    local parent = vim.fs.dirname(dir)
    if parent == dir then
      return path
    end
    rest = vim.fs.basename(dir) .. (rest == "" and "" or "/" .. rest)
    dir = parent
    local real = uv.fs_realpath(dir)
    if real then
      return (real:gsub("\\", "/"):gsub("/+$", "")) .. "/" .. rest
    end
  end
end

---@internal
--- The part of a file that is named as the scope which the excludes hold its directories against: below the working
--- directory, else below the root of its git repository, else its name alone.
---@param path string
---@return string
local function below_scope(path)
  local full = vim.fn.fnamemodify(path, ":p"):gsub("\\", "/")
  local real_full
  local function under(base)
    if not base then
      return nil
    end
    base = base:gsub("\\", "/"):gsub("/+$", "") .. "/"
    if fold(full:sub(1, #base)) == fold(base) then
      return full:sub(#base + 1)
    end
    -- the same place under another name: compare with the directory links resolved
    real_full = real_full or resolved(full)
    local real_base = (vim.uv or vim.loop).fs_realpath(base)
    if real_base then
      real_base = real_base:gsub("\\", "/"):gsub("/+$", "") .. "/"
      if fold(real_full:sub(1, #real_base)) == fold(real_base) then
        return real_full:sub(#real_base + 1)
      end
    end
    return nil
  end
  return under(vim.fn.getcwd())
    or under(vim.fs.root and vim.fs.root(full, ".git") or nil)
    or vim.fn.fnamemodify(full, ":t")
end

---@internal
--- Whether an exclude names a file that is given by name, or a directory it lies in, as ripgrep would for a file it
--- finds itself.
---@param path string
---@param exclude string[]
---@return boolean
local function excludes_named(path, exclude)
  local rel = below_scope(path)
  for _, ex in ipairs(exclude or {}) do
    if excluded_by_glob(path, rel, ex) then
      return true
    end
  end
  return false
end

---@internal
--- The filters that need only the name of a file, so they hold for one that is not on the disk yet as well.
---@param path string
---@param cfg RP_RG_Config
---@param rel string|nil  # the part of `path` below the scope; nil: the file is the scope
---@param type_matches (fun(name: string): boolean)|nil  # nil: `file_types` are extensions
---@return boolean
local function passes_name_filters(path, cfg, rel, type_matches)
  local name = vim.fn.fnamemodify(path, ":t")

  if cfg.hidden == false and name:sub(1, 1) == "." then
    return false
  end

  -- file_types are interpreted as extensions in native mode
  local types = cfg.file_types or {}
  if #types > 0 then
    local ok = false
    if type_matches then
      ok = type_matches(name)
    else
      local ext = name:match("%.([%w_]+)$")
      for _, ft in ipairs(types) do
        if ext == ft then
          ok = true
          break
        end
      end
    end
    if not ok then
      return false
    end
  end

  -- include globs (filename must match at least one)
  local globs = cfg.globs or {}
  if #globs > 0 then
    local ok = false
    for _, g in ipairs(globs) do
      if vim.fn.match(name, vim.fn.glob2regpat(g)) >= 0 then
        ok = true
        break
      end
    end
    if not ok then
      return false
    end
  end

  -- excludes: a glob on the name or the path, a plain word anywhere in the path
  local below = rel or below_scope(path)
  for _, ex in ipairs(cfg.exclude or {}) do
    if ex:find("[*/?%[{]") and excluded_by_glob(path, below, ex) or path:find(ex, 1, true) then
      return false
    end
  end

  return true
end

---@internal
--- Decide whether a file path passes the configured filters.
---@param path string
---@param cfg RP_RG_Config
---@param rel string|nil  # the part of `path` below the scope; nil: the file is the scope
---@return boolean
local function passes_filters(path, cfg, rel)
  if cfg.safe_mode then
    if cfg.max_file_size and cfg.max_file_size > 0 then
      local size = vim.fn.getfsize(path)
      if size < 0 or size > cfg.max_file_size then
        return false
      end
    end
    if cfg.skip_binary ~= false and is_binary_file(path) then
      return false
    end
  end

  return passes_name_filters(path, cfg, rel, nil)
end

---@internal
--- Recursively list candidate files under a root directory.
---@param root string
---@param cfg RP_RG_Config
---@param acc string[]
---@return boolean ok  # false when `root` itself could not be opened for listing
local function list_files(root, cfg, acc)
  local ok, iter = pcall(vim.fs.dir, root, { depth = 32 })
  if not ok or not iter then
    return false
  end
  local n = #acc
  for name, typ in iter do
    -- skip the .git subtree, and the .git file of a worktree or submodule
    local in_git_dir = cfg.exclude_git_dir
      and (name:find("%.git[/\\]") ~= nil or ("/" .. name):find("/%.git$") ~= nil)
    -- a file in a hidden directory is hidden, too, as for ripgrep
    local in_hidden_dir = cfg.hidden == false and ("/" .. name):find("/%.[^/]*/") ~= nil
    if typ == "file" and not in_git_dir and not in_hidden_dir then
      local full = root .. "/" .. name
      -- a binary file found in a folder is left out, as ripgrep does, safe_mode or not
      if passes_filters(full, cfg, name) and not is_binary_file(full) then
        n = n + 1
        acc[n] = full
      end
    end
  end
  return true
end

---@internal
--- Scan a single file's lines for occurrences.
---@param old string
---@param path string
---@param cfg RP_RG_Config
---@param id_start integer
---@param acc RP_Match[]
---@return integer next_id, boolean ok  # ok false when `path` could not be opened
local function scan_file(old, path, cfg, id_start, acc)
  local id = id_start
  local ok, fh = pcall(io.open, path, "r")
  if not ok or not fh then
    return id, false
  end
  local lnum = 0
  for line in fh:lines() do
    lnum = lnum + 1
    if lnum == 1 then
      line = encoding.strip_bom(line)
    end
    line = encoding.strip_cr(line)
    local occs = scan.find_all_occurrences(line, old, cfg.literal)
    for _, occ in ipairs(occs) do
      id = id + 1
      -- Invariant: id == #acc, so id is also the next array index.
      acc[id] = {
        id = id,
        path = path,
        lnum = lnum,
        col0 = occ.start0,
        old = occ.text,
        line = line,
      }
    end
  end
  fh:close()
  return id, true
end

---@internal
---@param old string
---@param roots string[]
---@param cfg RP_RG_Config
---@return RP_Match[]
function M.collect(old, roots, cfg)
  ---@type RP_Match[]
  local matches = {}
  local id = 0
  -- ERR-11: an unreadable root/file yields zero matches for that path
  -- indistinguishably from "nothing there matched" -- count skips and warn
  -- once at the end so the caller can tell the difference.
  local unreadable = 0
  for _, root in ipairs(roots) do
    if vim.fn.isdirectory(root) ~= 0 then
      local files = {} ---@type string[]
      if not list_files(root, cfg, files) then
        unreadable = unreadable + 1
      end
      for _, f in ipairs(files) do
        local ok
        id, ok = scan_file(old, f, cfg, id, matches)
        if not ok then
          unreadable = unreadable + 1
        end
      end
    elseif passes_filters(root, cfg) then
      local ok
      id, ok = scan_file(old, root, cfg, id, matches)
      if not ok then
        unreadable = unreadable + 1
      end
    end
  end
  if unreadable > 0 then
    notify.warn(
      string.format("vimgrep scan: %d path(s) could not be read and were skipped", unreadable)
    )
  end
  return matches
end

--- Number of files scanned per `vim.schedule` tick in the async variant.
--- Keeps the native fallback responsive (non-blocking) on large trees.
local VIMGREP_CHUNK_SIZE = 25

---@internal
--- Async, chunked counterpart to `collect`: scans `VIMGREP_CHUNK_SIZE`
--- files per event-loop tick instead of one blocking loop, and reports
--- progress after each chunk. Used only by `M.collect_async`; `M.collect`
--- (sync API, used by tests) keeps calling the blocking `collect`.
---@param old string
---@param roots string[]
---@param cfg RP_RG_Config
---@param on_done fun(items: RP_Match[]|nil, err: RP_Error|nil)
function M.collect_async(old, roots, cfg, on_done)
  ---@type string[]
  local files = {}
  -- ERR-11: same accounting as `collect` -- an unreadable root/file
  -- must not look identical to "nothing there matched".
  local unreadable = 0
  for _, root in ipairs(roots) do
    if vim.fn.isdirectory(root) ~= 0 then
      if not list_files(root, cfg, files) then
        unreadable = unreadable + 1
      end
    elseif passes_filters(root, cfg) then
      files[#files + 1] = root
    end
  end

  local h = scan.new_progress(cfg)
  local total = #files
  local matches, id, i = {}, 0, 0

  local function step()
    if h and h.cancelled then
      on_done(nil, require("replacer.error").search_error("search cancelled"))
      return
    end

    local last = math.min(i + VIMGREP_CHUNK_SIZE, total)
    for j = i + 1, last do
      local ok
      id, ok = scan_file(old, files[j], cfg, id, matches)
      if not ok then
        unreadable = unreadable + 1
      end
    end
    i = last
    if h then
      h:update({ text = "scanning files…", current = i, total = total })
    end

    if i < total then
      vim.schedule(step)
      return
    end

    if h then
      local fileset, n_files = {}, 0
      for _, it in ipairs(matches) do
        if not fileset[it.path] then
          fileset[it.path] = true
          n_files = n_files + 1
        end
      end
      h:finish(string.format("%d match(es) in %d file(s)", #matches, n_files))
    end
    if unreadable > 0 then
      notify.warn(
        string.format("vimgrep scan: %d path(s) could not be read and were skipped", unreadable)
      )
    end
    on_done(matches, nil)
  end

  step()
end

--- Whether a file passes the search filters (for a file that is named, not listed).
M.passes_filters = passes_filters
M.passes_name_filters = passes_name_filters
M.excludes_named = excludes_named

return M
