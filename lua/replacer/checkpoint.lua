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
---@type { dir: string, manifest: table[], snapshots: table<string, string>, matches: table<RP_Match, boolean>, used?: boolean }|nil
local pending

--- Keep what the apply has just written (or left as it is), so that :ReplaceUndo can tell a later change from its own.
---@param path string
---@param matches RP_Match[]  # the matches applied to `path`
---@return nil
function M.wrote(path, matches)
  if not pending or not pending.matches[matches[1]] then
    return
  end
  local name = pending.snapshots[path]
  local content = name and read_current(path)
  if content and not write_exact(pending.dir .. "/" .. name .. ".after", content) then
    vim.fn.delete(pending.dir .. "/" .. name .. ".after")
  end
end

--------------------------------------------------------------------------------
-- Create
--------------------------------------------------------------------------------

---@internal
--- Snapshot every path of `items` that is not in `cp` yet, and write the manifest.
---@param cp table  # see `pending`
---@param items RP_Match[]
---@return boolean ok  # false: what `cp` held before is all it holds
local function add_files(cp, items)
  local manifest, snapshots = vim.list_extend({}, cp.manifest), {}
  for _, it in ipairs(items) do
    local content = not cp.snapshots[it.path] and not snapshots[it.path] and read_current(it.path)
    if content then
      -- Numbered, not named after the path: "foo/bar" and "foo_bar" gave the same
      -- name, and undo then wrote one file's content into the other.
      local snap_name = tostring(#manifest + 1)
      if not write_exact(cp.dir .. "/" .. snap_name, content) then
        -- half a snapshot would be written over the whole file by :ReplaceUndo
        return false
      end
      manifest[#manifest + 1] = { path = it.path, snapshot = snap_name }
      snapshots[it.path] = snap_name
    end
  end
  if #manifest == 0 then
    return false
  end
  if #manifest > #cp.manifest then
    local ok =
      require("lib.nvim.fs.write.to_file")(cp.dir .. "/manifest.json", vim.json.encode(manifest))
    if not ok then
      return false
    end
  end
  cp.manifest = manifest
  for path, name in pairs(snapshots) do
    cp.snapshots[path] = name
  end
  for _, it in ipairs(items) do
    cp.matches[it] = true
  end
  return true
end

--- Create a checkpoint of every distinct path in `items`. Returns the
--- checkpoint id (a timestamp-based directory name) on success, nil on
--- failure or when `items` touches no files.
---@param items RP_Match[]
---@return string|nil id
function M.create(items)
  if #items == 0 then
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

  local cp = { dir = dir, manifest = {}, snapshots = {}, matches = {} }
  if not add_files(cp, items) then
    -- without a manifest the folder is nothing :ReplaceUndo could restore, but as the most
    -- recent one it would hide the good checkpoint before it
    vim.fn.delete(dir, "rf")
    return nil
  end
  pending = cp

  return id
end

--------------------------------------------------------------------------------
-- List / Undo
--------------------------------------------------------------------------------

--- The snapshot before an apply of many matches at once, when `--checkpoint` or the option asks for one: the `!` form
--- and the picker's apply-all both go through here. A snapshot that fails is said, and the apply goes on.
---@param cfg RP_Config
---@param items RP_Match[]
---@return nil
function M.before_apply(cfg, items)
  if not cfg.checkpoint then
    return
  end
  local ok, id = pcall(M.create, items)
  if ok and id then
    notify.info(string.format("checkpoint '%s' created — :ReplaceUndo to revert", id))
  else
    notify.warn("failed to create a checkpoint — proceeding without one")
  end
end

--- The apply of `chosen` starts now, and an LSP rename also changes the files of `reached`: they belong into the
--- checkpoint made for `chosen`. Without one (a single entry taken in the picker makes none) they get their own: a
--- rename is many spots, whatever it was started from.
---@param cfg RP_Config
---@param chosen RP_Match[]
---@param reached RP_Match[]
---@return nil
function M.cover(cfg, chosen, reached)
  local mine = pending and pending.matches[chosen[1]] and pending
  if mine then
    mine.used = true
  end
  if #reached == 0 or not cfg.checkpoint then
    return
  end
  if not mine then
    M.before_apply(cfg, vim.list_extend(vim.list_extend({}, chosen), reached))
  else
    local ok, added = pcall(add_files, mine, reached)
    if not (ok and added) then
      notify.warn("the checkpoint does not hold every file the LSP rename changes")
    end
  end
end

--- Nothing is applied after all: a checkpoint made for `chosen` alone goes, it would be the one `:ReplaceUndo` takes.
---@param chosen RP_Match[]
---@return nil
function M.discard(chosen)
  if pending and pending.matches[chosen[1]] and not pending.used then
    vim.fn.delete(pending.dir, "rf")
    pending = nil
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
--- disk or in an unsaved buffer) is left alone unless `force`.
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
      local after_fh = not force and io.open(dir .. "/" .. entry.snapshot .. ".after", "rb")
      if after_fh then
        local after = after_fh:read("*a")
        after_fh:close()
        local current = read_current(entry.path)
        if current and current ~= after and current ~= content then
          kept[#kept + 1] = entry.path
          goto continue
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
