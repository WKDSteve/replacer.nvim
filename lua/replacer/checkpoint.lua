---@module 'replacer.checkpoint'
--- Undo checkpoint (--checkpoint): snapshot every file about to be touched
--- by a large ALL-mode apply into stdpath("data")/replacer/checkpoints/<id>/,
--- so :ReplaceUndo can restore them verbatim afterward.
---
--- Deliberately a plain file-snapshot, not git-stash/a temp branch: a stash
--- would also scoop up unrelated uncommitted work-in-progress in the same
--- repository, which is a correctness footgun this plugin has no business
--- introducing. A snapshot only ever touches files this run is about to
--- edit, and restoration is a byte-exact write-back (no newline-injection
--- or other normalization), so undo is exact.

local notify = require("replacer.util.notify")

local bufnr_exact = require("replacer.util.buffer").exact

local M = {}

---@internal
---@return string
local function checkpoints_dir()
  return vim.fn.stdpath("data") .. "/replacer/checkpoints"
end

---@internal
--- Byte-exact write (no newline-injection/normalization) so a checkpoint
--- round-trip never alters file content.
---@param path string
---@param content string
---@return boolean
local function write_exact(path, content)
  local dir = vim.fn.fnamemodify(path, ":h")
  if dir ~= "" then
    pcall(vim.fn.mkdir, dir, "p")
  end
  local ok, fh = pcall(io.open, path, "wb")
  if not ok or not fh then
    return false
  end
  -- a full disk shows up in the write or, for what was buffered, in the close
  local written = fh:write(content)
  local closed = fh:close()
  return written ~= nil and written ~= false and closed == true
end

---@internal
--- What the file would hold if it were written now, byte for byte. The file
--- itself, unless a buffer has unsaved edits: those are included (consistent
--- with dry-run), with the buffer's line endings, BOM and encoding.
---@param path string
---@return string|nil  # nil when there is nothing to snapshot
local function read_current(path)
  local bufnr = bufnr_exact(path)
  if bufnr ~= -1 and vim.api.nvim_buf_is_loaded(bufnr) and vim.bo[bufnr].modified then
    local bo = vim.bo[bufnr]
    local eol = ({ dos = "\r\n", mac = "\r" })[bo.fileformat] or "\n"
    local content = table.concat(vim.api.nvim_buf_get_lines(bufnr, 0, -1, false), eol)
    if bo.endofline or bo.fixendofline then
      content = content .. eol
    end
    if bo.bomb then
      content = "\239\187\191" .. content
    end
    local enc = bo.fileencoding
    if enc ~= "" and enc ~= "utf-8" then
      content = vim.iconv(content, "utf-8", enc) or content
    end
    return content
  end
  local ok, fh = pcall(io.open, path, "rb")
  if not ok or not fh then
    return nil
  end
  local content = fh:read("*a")
  fh:close()
  return content
end

---@internal
--- The checkpoint the running apply belongs to: its folder, the snapshot name of every file, and the matches it
--- was made for. Matching on the match tables keeps a later run without a checkpoint from claiming it.
---@type { dir: string, manifest: table[], snapshots: table<string, string>, matches: table<RP_Match, boolean> }|nil
local pending

---@internal
--- The snapshot of `path` in the checkpoint the running apply belongs to.
---@param path string
---@param matches RP_Match[]
---@return string|nil
local function snapshot_of(path, matches)
  return pending and pending.matches[matches[1]] and pending.snapshots[path] or nil
end

--- The apply has changed `path`, on disk or in its buffer. A file this is not said of was skipped, and :ReplaceUndo
--- has nothing to take back in it.
---@param path string
---@param matches RP_Match[]  # the matches applied to `path`
---@return nil
function M.touched(path, matches)
  local name = snapshot_of(path, matches)
  if name then
    write_exact(pending.dir .. "/" .. name .. ".touched", "")
  end
end

--- Keep what the apply has just written, so that :ReplaceUndo can tell a later change from its own.
---@param path string
---@param matches RP_Match[]  # the matches applied to `path`
---@return nil
function M.wrote(path, matches)
  local name = snapshot_of(path, matches)
  local content = name and read_current(path)
  if content and not write_exact(pending.dir .. "/" .. name .. ".after", content) then
    vim.fn.delete(pending.dir .. "/" .. name .. ".after")
  end
end

--------------------------------------------------------------------------------
-- Create
--------------------------------------------------------------------------------

--- Create a checkpoint of every distinct path in `items`. Returns the
--- checkpoint id (a timestamp-based directory name) on success, nil on
--- failure or when `items` touches no files.
---@param items RP_Match[]
---@param tracked boolean|nil  # the caller says which files it changes (`M.touched`)
---@return string|nil id
function M.create(items, tracked)
  local paths, seen = {}, {}
  for _, it in ipairs(items) do
    if not seen[it.path] then
      seen[it.path] = true
      paths[#paths + 1] = it.path
    end
  end
  if #paths == 0 then
    return nil
  end

  -- down to the microsecond, so that the order of the names is the order in time:
  -- :ReplaceBatch makes one checkpoint per pair, several in a second
  local sec, usec = (vim.uv or vim.loop).gettimeofday()
  local id = os.date("%Y%m%d-%H%M%S", sec) .. ("-%06d"):format(usec)
  local dir = checkpoints_dir() .. "/" .. id
  local ok_mkdir = pcall(vim.fn.mkdir, dir, "p")
  if not ok_mkdir then
    return nil
  end

  local manifest = {}
  for i, path in ipairs(paths) do
    -- Numbered, not named after the path: "foo/bar" and "foo_bar" gave the same
    -- name, and undo then wrote one file's content into the other.
    local snap_name = tostring(i)
    local content = read_current(path)
    if content then
      if not write_exact(dir .. "/" .. snap_name, content) then
        -- half a snapshot would be written over the whole file by :ReplaceUndo
        vim.fn.delete(dir, "rf")
        return nil
      end
      manifest[#manifest + 1] = { path = path, snapshot = snap_name, tracked = tracked }
    end
  end
  -- without a manifest the folder is nothing :ReplaceUndo could restore, but as the most
  -- recent one it would hide the good checkpoint before it
  if #manifest == 0 then
    vim.fn.delete(dir, "rf")
    return nil
  end

  local ok_manifest =
    require("lib.nvim.fs.write.to_file")(dir .. "/manifest.json", vim.json.encode(manifest))
  if not ok_manifest then
    vim.fn.delete(dir, "rf")
    return nil
  end

  local snapshots, matches = {}, {}
  for _, entry in ipairs(manifest) do
    snapshots[entry.path] = entry.snapshot
  end
  for _, it in ipairs(items) do
    matches[it] = true
  end
  pending = { dir = dir, manifest = manifest, snapshots = snapshots, matches = matches }

  return id
end

--- Take more files into the checkpoint the running apply belongs to, before they are changed: those a language server
--- renames in beside the ones the search found. Does nothing when `matches` were applied without a checkpoint.
---@param matches RP_Match[]
---@param files { path: string }[]
---@return boolean ok  # false: a file could not be saved, which is said
function M.add_files(matches, files)
  if not pending or not matches[1] or not pending.matches[matches[1]] then
    return true
  end
  local key_of = require("replacer.util.file_key").of
  local known = {}
  for path, name in pairs(pending.snapshots) do
    known[key_of(path) or path] = name
  end
  local manifest, added = vim.list_extend({}, pending.manifest), {}
  local missing = {}
  for _, file in ipairs(files) do
    local key = key_of(file.path) or file.path
    if not known[key] then
      local name = tostring(#manifest + #missing + 1)
      local content = read_current(file.path)
      if content and write_exact(pending.dir .. "/" .. name, content) then
        manifest[#manifest + 1] =
          { path = file.path, snapshot = name, tracked = pending.manifest[1].tracked }
        known[key] = name
      else
        missing[#missing + 1] = file.path
      end
    end
    added[file.path] = known[key]
  end
  if #manifest > #pending.manifest then
    local ok_manifest = require("lib.nvim.fs.write.to_file")(
      pending.dir .. "/manifest.json",
      vim.json.encode(manifest)
    )
    if ok_manifest then
      pending.manifest = manifest
    else
      missing[#missing + 1] = "manifest.json"
    end
  end
  for path, name in pairs(added) do
    pending.snapshots[path] = name
  end
  if #missing > 0 then
    notify.warn("the checkpoint lacks " .. table.concat(missing, ", ") .. " - proceeding without")
  end
  return #missing == 0
end

--- `matches` stand for some of `chosen` from here on (the rename of a server moved them): they belong to its checkpoint.
---@param chosen RP_Match[]
---@param matches RP_Match[]
---@return nil
function M.same_run(chosen, matches)
  if pending and chosen[1] and pending.matches[chosen[1]] then
    for _, it in ipairs(matches) do
      pending.matches[it] = true
    end
  end
end

--------------------------------------------------------------------------------
-- Limit
--------------------------------------------------------------------------------

--- `os.date` below, then the microseconds: what `M.create` names a checkpoint.
local ID = "^(%d%d%d%d)([01]%d)([0-3]%d)%-([0-2]%d)([0-5]%d)([0-6]%d)%-%d%d%d%d%d%d$"

--- A checkpoint younger than this (seconds) is never deleted: another Neovim may still be writing to it. More than an
--- hour, because the id is local time, which an end of summer time sets back by one.
local MIN_AGE = 2 * 60 * 60

---@internal
--- What `path` itself is; a link is a link, not what it leads to.
---@param path string
---@return string|nil
local function kind_of(path)
  local stat = (vim.uv or vim.loop).fs_lstat(path)
  return stat and stat.type
end

---@internal
--- The ids of the checkpoints made here, oldest first. Whatever else lies in the folder is not among them.
---@return string[]
local function own_ids()
  local dir, ids = checkpoints_dir(), {}
  for _, name in ipairs(M.list()) do
    if
      name:find(ID)
      and kind_of(dir .. "/" .. name) == "directory"
      and kind_of(dir .. "/" .. name .. "/manifest.json") == "file"
    then
      ids[#ids + 1] = name
    end
  end
  table.sort(ids)
  return ids
end

---@internal
--- Whether the checkpoint is old enough to be deleted, by its id. One from the future is not.
---@param id string
---@return boolean
local function is_old(id)
  local year, month, day, hour, min, sec = id:match(ID)
  local ok, made = pcall(os.time, {
    year = tonumber(year) --[[@as integer]],
    month = tonumber(month) --[[@as integer]],
    day = tonumber(day) --[[@as integer]],
    hour = tonumber(hour),
    min = tonumber(min),
    sec = tonumber(sec),
  })
  return ok and type(made) == "number" and os.time() - made > MIN_AGE
end

---@internal
--- Delete one checkpoint, file by file: only what this module writes, never through a link.
---@param id string
---@return boolean|nil gone  # nil: something else lies in it, so it was not touched
local function remove(id)
  local uv = vim.uv or vim.loop
  local dir = checkpoints_dir() .. "/" .. id
  local names = {}
  local scan = uv.fs_scandir(dir) -- `vim.fs.dir` would take `$NAME` in the path for a variable
  if not scan then
    return false
  end
  for name in uv.fs_scandir_next, scan do
    local ours = name:find("^%d+$") or name:find("^%d+%.touched$") or name:find("^%d+%.after$")
    if name ~= "manifest.json" then
      if not ours or kind_of(dir .. "/" .. name) ~= "file" then
        return nil
      end
      names[#names + 1] = name
    end
  end
  -- first, so that a checkpoint that is only half there is none :ReplaceUndo would restore
  uv.fs_unlink(dir .. "/manifest.json")
  if kind_of(dir .. "/manifest.json") then
    return false
  end
  for _, name in ipairs(names) do
    uv.fs_unlink(dir .. "/" .. name)
  end
  uv.fs_rmdir(dir)
  return kind_of(dir) == nil -- another Neovim may have been faster
end

local failure_said = false

---@internal
--- Delete the oldest checkpoints beyond the limit, for good. To be called when a new one is complete.
---@param limit integer
---@return nil
local function prune(limit)
  if limit < 1 then
    return
  end
  local ids = own_ids()
  local excess, removed, failed = #ids - limit, 0, nil
  for _, id in ipairs(ids) do
    if excess <= 0 or not is_old(id) then
      break -- those behind it are younger still
    end
    if not (pending and vim.fs.basename(pending.dir) == id) then
      local ok, gone = pcall(remove, id)
      if ok and gone then
        removed = removed + 1
      elseif not ok or gone == false then
        failed = failed or id
      end
      -- one that failed is not made up for by a younger one, one that is not ours does not count
      excess = excess - 1
    end
  end
  if removed > 1 then -- one for one is what the limit is for
    notify.info(
      ("%d old checkpoints deleted, the limit is %d (checkpoint_max_entries)"):format(
        removed,
        limit
      )
    )
  end
  if failed and not failure_said then
    failure_said = true
    notify.warn("could not delete the old checkpoint '" .. failed .. "'")
  end
end

---@internal
---@param cfg RP_Config|nil  # of the run, else what `setup()` got
---@return integer  # 0: no limit
local function limit_of(cfg)
  local limit = (cfg or require("replacer.config").get()).checkpoint_max_entries
  return type(limit) == "number" and limit or 0
end

--- How many checkpoints there are, and how many are kept.
---@return integer count, integer limit  # 0: no limit
function M.usage()
  return #own_ids(), limit_of()
end

--------------------------------------------------------------------------------
-- List / Undo
--------------------------------------------------------------------------------

--- The snapshot before an apply of many matches at once, when `--checkpoint` or the option asks for one: the `!` form
--- and the picker's apply-all both go through here. A snapshot that fails is said, and the apply goes on.
--- With `--lsp` the pickers' call does nothing: the rename has to be planned first, the applier then calls `before_rename`.
---@param cfg RP_Config
---@param items RP_Match[]
---@return nil
function M.before_apply(cfg, items)
  if cfg.checkpoint and not cfg.lsp then
    M.before_rename(cfg, items)
  end
end

--- The snapshot before an apply with `--lsp`, whatever the option says: the server changes files nobody chose.
---@param cfg RP_Config
---@param items RP_Match[]
---@return nil
function M.before_rename(cfg, items)
  local ok, id = pcall(M.create, items, true)
  if ok and id then
    notify.info(string.format("checkpoint '%s' created — :ReplaceUndo to revert", id))
    -- the apply goes on whatever comes of this
    pcall(function()
      prune(limit_of(cfg))
    end)
  else
    notify.warn("failed to create a checkpoint — proceeding without one")
  end
end

--- List existing checkpoint ids, most recent first (id is a sortable
--- timestamp prefix).
---@return string[]
function M.list()
  local dir = checkpoints_dir()
  -- readdir() writes E484 to :messages for a folder that is not there (no checkpoint yet); pcall does not catch that
  if vim.fn.isdirectory(dir) == 0 then
    return {}
  end
  local ok, entries = pcall(vim.fn.readdir, dir)
  if not ok or type(entries) ~= "table" then
    return {}
  end
  table.sort(entries, function(a, b)
    return a > b
  end)
  return entries
end

--- Restore every file in checkpoint `id` (or the most recent one when nil)
--- from its snapshot: a byte-exact write to disk, plus a reload of any
--- currently loaded buffer for that path. A file that no longer holds what the apply wrote (changed since, on
--- disk or in an unsaved buffer) is left alone unless `force`; so is one the apply skipped that changed since.
---@param id string|nil
---@param force boolean|nil
---@return integer restored, string|nil err, string[]|nil kept  # kept: files left alone
function M.undo(id, force)
  if not id then
    id = M.list()[1]
    if not id then
      return 0, "no checkpoints found"
    end
  end

  local dir = checkpoints_dir() .. "/" .. id
  local ok_read, raw = pcall(vim.fn.readfile, dir .. "/manifest.json")
  if not ok_read or type(raw) ~= "table" or #raw == 0 then
    return 0, "checkpoint '" .. id .. "' not found"
  end
  local ok_json, manifest = pcall(vim.json.decode, table.concat(raw, "\n"))
  if not ok_json or type(manifest) ~= "table" then
    return 0, "checkpoint '" .. id .. "' manifest is corrupt"
  end

  local restored, kept = 0, {}
  for _, entry in ipairs(manifest) do
    -- SEC-33: this manifest is a persisted snapshot, not a value this run
    -- just produced -- validate before trusting it, same as any other
    -- checkpoint/cache file loaded back from disk. `entry.snapshot` is
    -- always a flat, separator-free name on create
    -- (see above); a manifest crafted or corrupted since then could set it
    -- to a `../`-style traversal and read an arbitrary file as if it were
    -- this checkpoint's own snapshot, then have it written to `entry.path`
    -- below -- an arbitrary-file-write primitive via a single :ReplaceUndo.
    if
      type(entry) ~= "table"
      or type(entry.path) ~= "string"
      or entry.path == ""
      or type(entry.snapshot) ~= "string"
      or entry.snapshot == ""
      or entry.snapshot:find("[/\\]") ~= nil
    then
      notify.warn("checkpoint: skipped a malformed manifest entry")
      goto continue
    end

    local ok_snap, fh = pcall(io.open, dir .. "/" .. entry.snapshot, "rb")
    if ok_snap and fh then
      local content = fh:read("*a") or ""
      fh:close()
      local own = dir .. "/" .. entry.snapshot
      local after_fh = not force and io.open(own .. ".after", "rb")
      local after, skipped
      if after_fh then
        after = after_fh:read("*a")
        after_fh:close()
      elseif not force and entry.tracked and vim.fn.filereadable(own .. ".touched") == 0 then
        after, skipped = content, true
      end
      if after then
        local current = read_current(entry.path)
        if current and current ~= after and current ~= content then
          kept[#kept + 1] = entry.path
          goto continue
        end
        if current and skipped then
          goto continue -- nothing to take back, and unsaved changes in it are not ours to write
        end
      end
      if write_exact(entry.path, content) then
        restored = restored + 1
        local bufnr = bufnr_exact(entry.path)
        if bufnr ~= -1 and vim.api.nvim_buf_is_loaded(bufnr) then
          pcall(vim.api.nvim_buf_call, bufnr, function()
            vim.cmd("silent! edit!")
          end)
        end
      else
        notify.warn("checkpoint: failed to restore " .. entry.path)
      end
    end
    ::continue::
  end

  return restored, nil, kept
end

--------------------------------------------------------------------------------
-- :ReplaceUndo
--------------------------------------------------------------------------------

--- Register :ReplaceUndo[!] [id].
---@return nil
function M.register()
  local usercmd = require("lib.nvim.bindings.usercmd")
  usercmd.create("ReplaceUndo", function(opts)
    local id = (type(opts.args) == "string" and opts.args ~= "") and opts.args or nil
    local restored, err, kept = M.undo(id, opts.bang)
    if err then
      notify.error("ReplaceUndo: " .. err)
      return
    end
    notify.info(
      string.format(
        "restored %d file(s) from checkpoint%s",
        restored,
        id and (" '" .. id .. "'") or " (most recent)"
      )
    )
    if kept and #kept > 0 then
      notify.warn(
        string.format(
          "left %d file(s) changed since the replace alone (:ReplaceUndo! overwrites them): %s",
          #kept,
          table.concat(kept, ", ")
        )
      )
    end
  end, {
    bang = true,
    nargs = "?",
    complete = function()
      return M.list()
    end,
    desc = "Restore files from a replacer checkpoint: :ReplaceUndo[!] [id]",
  })
end

return M
