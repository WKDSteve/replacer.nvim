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
---
--- A file is kept as two things: its bytes on disk, and, when a buffer holds unsaved edits, the text of that buffer.
--- For entry `1` of the manifest these are the files `1` and `1.buffer`; `1.after` and `1.after.buffer` are the same two
--- after the replace. Undo compares the file with the second pair to find later work, and goes back to the first.
---
--- A checkpoint belongs to one run: the matches it was made for lead to it (`owner`), so runs that overlap do not meet.
--- It is made right before the first change, counts as used once a match was replaced under it, and is deleted at the end
--- of the run only when none was. When a run ends in an error it stays.

local notify = require("replacer.util.notify")

local bufnr_exact = require("replacer.util.buffer").exact
local file_id = require("replacer.util.file_key").id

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
---@param path string
---@return string|nil
local function read_file(path)
  local ok, fh = pcall(io.open, path, "rb")
  if not ok or not fh then
    return nil
  end
  local content = fh:read("*a")
  fh:close()
  return content
end

--------------------------------------------------------------------------------
-- The state of a file
--------------------------------------------------------------------------------

---@class RP_BufferText
---@field lines string[]
---@field options table<string, any>  # how the lines become bytes, see `TEXT_OPTIONS`

---@class RP_FileState
---@field disk string|nil           # the bytes of the file, nil without one
---@field buffer RP_BufferText|nil  # only when a buffer holds unsaved edits

local TEXT_OPTIONS = { "fileencoding", "fileformat", "bomb", "endofline", "fixendofline" }

---@internal
---@param bufnr integer
---@return RP_BufferText
function M.text_of(bufnr)
  local options = {}
  for _, name in ipairs(TEXT_OPTIONS) do
    options[name] = vim.bo[bufnr][name]
  end
  return { lines = vim.api.nvim_buf_get_lines(bufnr, 0, -1, false), options = options }
end

---@internal
---@param path string
---@return RP_FileState
local function current_state(path)
  local state = { disk = read_file(path) }
  local bufnr = bufnr_exact(path)
  if bufnr ~= -1 and vim.api.nvim_buf_is_loaded(bufnr) and vim.bo[bufnr].modified then
    state.buffer = M.text_of(bufnr)
  end
  return state
end

---@internal
--- Keep `state` in the files `base` and `base.buffer`; neither is left behind when one of them cannot be written.
---@param base string
---@param state RP_FileState
---@return boolean ok
local function save_state(base, state)
  local parts = {
    [base] = state.disk,
    [base .. ".buffer"] = state.buffer and vim.mpack.encode(state.buffer) or nil,
  }
  vim.fn.delete(base)
  vim.fn.delete(base .. ".buffer")
  for name, content in pairs(parts) do
    if not write_exact(name, content) then
      vim.fn.delete(base)
      vim.fn.delete(base .. ".buffer")
      return false
    end
  end
  return true
end

---@internal
---@param base string
---@return RP_FileState state  # what is there and can be read
local function load_state(base)
  local state = { disk = read_file(base) }
  local raw = read_file(base .. ".buffer")
  if raw then
    local ok, buffer = pcall(vim.mpack.decode, raw)
    if
      ok
      and type(buffer) == "table"
      and type(buffer.lines) == "table"
      and type(buffer.options) == "table"
    then
      state.buffer = buffer
    end
  end
  return state
end

---@internal
--- The bytes Neovim writes for the text of a buffer. nil when that is not known, or when the encoding of the file does
--- not have every character.
---@param buffer RP_BufferText
---@return string|nil
local function saved_bytes(buffer)
  local o = buffer.options
  local eol = ({ dos = "\r\n", mac = "\r" })[o.fileformat] or "\n"
  local content = table.concat(buffer.lines, eol)
  if o.endofline or o.fixendofline then
    content = content .. eol
  end
  if o.bomb then
    content = "\239\187\191" .. content
  end
  if o.fileencoding ~= "" and o.fileencoding ~= "utf-8" then
    local bytes = vim.iconv(content, "utf-8", o.fileencoding)
    return bytes and vim.iconv(bytes, o.fileencoding, "utf-8") == content and bytes or nil
  end
  return content
end

---@internal
--- Whether the file holds `text`: a hook has saved it, and closed the buffer.
---@param path string
---@param text RP_BufferText
---@return boolean
function M.is_saved(path, text)
  local bytes = saved_bytes(text)
  return bytes ~= nil and bytes == read_file(path)
end

--------------------------------------------------------------------------------
-- The checkpoint of a run
--------------------------------------------------------------------------------

---@class RP_CheckpointEntry
---@field path string
---@field snapshot string    # name of the snapshot file
---@field unsaved boolean|nil # there was unsaved text, kept beside it
---@field no_file boolean|nil # there was only that text, and no file yet

---@class RP_Checkpoint
---@field id string
---@field dir string
---@field manifest RP_CheckpointEntry[]
---@field entries table<string, RP_CheckpointEntry>  # by path and by `file_id`
---@field count integer                              # the last number given to a snapshot
---@field used boolean                               # a match was replaced under it, or may have been
---@field over boolean                               # its run has ended

---@internal
--- The checkpoint of every match that has one.
---@type table<RP_Match, RP_Checkpoint>
local owner = setmetatable({}, { __mode = "k" })

---@internal
---@param checkpoint RP_Checkpoint
---@param matches RP_Match[]
local function own(checkpoint, matches)
  for _, it in ipairs(matches) do
    owner[it] = checkpoint
  end
end

---@internal
---@param dir string
---@param manifest RP_CheckpointEntry[]
---@return boolean ok
local function write_manifest(dir, manifest)
  return (require("lib.nvim.fs.write.to_file")(dir .. "/manifest.json", vim.json.encode(manifest)))
end

---@internal
--- Take a snapshot of `path` as it is now. The manifest is for the caller to write.
---@param checkpoint RP_Checkpoint
---@param path string
---@return boolean|nil ok  # nil: there is nothing to keep
local function add(checkpoint, path)
  local state = current_state(path)
  if not state.disk and not state.buffer then
    return nil
  end
  -- Numbered, not named after the path: "foo/bar" and "foo_bar" gave the same
  -- name, and undo then wrote one file's content into the other.
  checkpoint.count = checkpoint.count + 1
  local entry = {
    path = path,
    snapshot = tostring(checkpoint.count),
    unsaved = state.buffer and true or nil,
    no_file = not state.disk and true or nil,
  }
  if not save_state(checkpoint.dir .. "/" .. entry.snapshot, state) then
    return false
  end
  checkpoint.manifest[#checkpoint.manifest + 1] = entry
  checkpoint.entries[path] = entry
  local id = file_id(path)
  checkpoint.entries[id] = checkpoint.entries[id] or entry
  return true
end

---@internal
--- Take the files among `paths` that the checkpoint does not hold; one it holds keeps its snapshot.
---@param checkpoint RP_Checkpoint
---@param paths string[]
---@param known fun(path: string): RP_CheckpointEntry|nil
---@return string[] failed  # files without a snapshot
local function add_missing(checkpoint, paths, known)
  local failed, added = {}, {}
  for _, path in ipairs(paths) do
    if not known(path) then
      local list = add(checkpoint, path) and added or failed
      list[#list + 1] = path
    end
  end
  if #added > 0 and not write_manifest(checkpoint.dir, checkpoint.manifest) then
    vim.list_extend(failed, added)
  end
  return failed
end

---@internal
---@param items RP_Match[]
---@return string[] paths  # each once, in the order of the matches
local function paths_of(items)
  local paths, seen = {}, {}
  for _, it in ipairs(items) do
    if not seen[it.path] then
      seen[it.path] = true
      paths[#paths + 1] = it.path
    end
  end
  return paths
end

--- Create a checkpoint of every distinct path in `items`. Returns the
--- checkpoint id (a timestamp-based directory name) on success, nil on
--- failure or when `items` touches no files.
---@param items RP_Match[]
---@return string|nil id
function M.create(items)
  local paths = paths_of(items)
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

  ---@type RP_Checkpoint
  local checkpoint =
    { id = id, dir = dir, manifest = {}, entries = {}, count = 0, used = false, over = false }
  for _, path in ipairs(paths) do
    if add(checkpoint, path) == false then
      -- half a snapshot would be written over the whole file by :ReplaceUndo
      vim.fn.delete(dir, "rf")
      return nil
    end
  end
  -- without a manifest the folder is nothing :ReplaceUndo could restore, but as the most
  -- recent one it would hide the good checkpoint before it
  if #checkpoint.manifest == 0 or not write_manifest(dir, checkpoint.manifest) then
    vim.fn.delete(dir, "rf")
    return nil
  end
  own(checkpoint, items)
  return id
end

--- The snapshot before an apply of many matches at once, when `--checkpoint` or the option asks for one: the `!` form
--- and the picker's apply-all both go through here. A run that has a checkpoint already (a picker opened by
--- `--confirm-per-file`) goes on with it: one run, one checkpoint. A snapshot that fails is said, and the apply goes on.
---@param cfg RP_Config
---@param items RP_Match[]
---@return nil
function M.before_apply(cfg, items)
  if not cfg.checkpoint then
    return
  end
  for _, it in ipairs(items) do
    local checkpoint = owner[it]
    if checkpoint and not checkpoint.over then
      local failed = add_missing(checkpoint, paths_of(items), function(path)
        return checkpoint.entries[path]
      end)
      own(checkpoint, items)
      if #failed > 0 then
        notify.warn("no snapshot for :ReplaceUndo of " .. table.concat(failed, ", "))
      end
      return
    end
  end
  local ok, id = pcall(M.create, items)
  if ok and id then
    notify.info(string.format("checkpoint '%s' created — :ReplaceUndo to revert", id))
  else
    notify.warn("failed to create a checkpoint — proceeding without one")
  end
end

--- Take more files into the checkpoint of `items`, right before they are changed: a server's rename reaches files the
--- search did not name. Nothing to do without a checkpoint.
---@param items RP_Match[]
---@param paths string[]
---@return string[] failed  # files without a snapshot
function M.extend(items, paths)
  local checkpoint = items[1] and owner[items[1]]
  if not checkpoint or #paths == 0 then
    return {}
  end
  checkpoint.used = true
  return add_missing(checkpoint, paths, function(path)
    return checkpoint.entries[path] or checkpoint.entries[file_id(path)]
  end)
end

--- Keep what the apply has just made of a file, written or not, so that :ReplaceUndo can tell a later change from its
--- own. To be called for every file a match was replaced in: one it was not called for is one the run did not change.
---@param path string
---@param matches RP_Match[]  # matches of the run
---@return nil
function M.wrote(path, matches)
  local checkpoint = matches[1] and owner[matches[1]]
  if not checkpoint then
    return
  end
  checkpoint.used = true
  local entry = checkpoint.entries[path] or checkpoint.entries[file_id(path)]
  if entry then
    save_state(checkpoint.dir .. "/" .. entry.snapshot .. ".after", current_state(path))
  end
end

--- Matches that came out of `from` (a copy with a new position) belong to the checkpoint of `from`.
---@param from RP_Match[]
---@param matches RP_Match[]
---@return nil
function M.adopt(from, matches)
  local checkpoint = from[1] and owner[from[1]]
  if checkpoint then
    own(checkpoint, matches)
  end
end

--- The end of the run of `items`. A checkpoint nothing was replaced under is removed: as the most recent one it would
--- hide the good checkpoint before it.
---@param items RP_Match[]
---@param unsure boolean|nil  # the run raised: it is not known what it changed
---@return nil
function M.close(items, unsure)
  for _, it in ipairs(items) do
    local checkpoint = owner[it]
    if checkpoint and not checkpoint.over then
      checkpoint.over = true
      if not checkpoint.used and not unsure then
        vim.fn.delete(checkpoint.dir, "rf")
        notify.info(string.format("checkpoint '%s' removed — nothing was changed", checkpoint.id))
      end
    end
  end
end

--------------------------------------------------------------------------------
-- List / Undo
--------------------------------------------------------------------------------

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

---@internal
--- What a restore that failed left of a file, by snapshot: its own half, not later work.
---@type table<string, string>
local half_restored = {}

---@internal
--- Whether the user has saved what the replace left unsaved, and nothing else has happened to the file.
---@param now RP_FileState
---@param after RP_FileState
---@return boolean
local function saved_since(now, after)
  return after.buffer ~= nil
    and not now.buffer
    and now.disk ~= nil
    and now.disk == saved_bytes(after.buffer)
end

---@internal
--- Whether `now` holds no work of the user that came after the replace.
---@param base string
---@param now RP_FileState
---@param before RP_FileState
---@param after RP_FileState
---@return boolean
local function is_own(base, now, before, after)
  if not now.disk and not now.buffer then
    return true -- deleted since
  end
  if vim.deep_equal(now, after) or vim.deep_equal(now, before) then
    return true
  end
  if now.disk and now.disk == half_restored[base] then
    return vim.deep_equal(now.buffer, after.buffer)
  end
  if not now.buffer and now.disk == after.disk and now.disk ~= before.disk then
    return true -- what the replace wrote is there; the buffer, with text the file cannot hold, was closed
  end
  return saved_since(now, after)
end

---@internal
--- The buffer of `path`, loaded; nil when it cannot be.
---@param path string
---@return integer|nil bufnr
local function open_buffer(path)
  local bufnr = bufnr_exact(path)
  if bufnr == -1 or not vim.api.nvim_buf_is_loaded(bufnr) then
    bufnr = vim.fn.bufadd(path)
    pcall(vim.fn.bufload, bufnr)
    if not vim.api.nvim_buf_is_loaded(bufnr) then
      return nil
    end
    vim.bo[bufnr].buflisted = true
  end
  return bufnr
end

---@internal
--- Bring a file, and the buffer of it, back to `before`: the bytes on disk where they differ, and unsaved edits as
--- unsaved edits.
---@param base string
---@param path string
---@param before RP_FileState
---@param now RP_FileState
---@return boolean ok
local function restore(base, path, before, now)
  if vim.deep_equal(now, before) then
    return true -- the file may even be read-only
  end
  -- the buffer first, because once the disk is written the unsaved edits have no other place
  local bufnr = before.buffer and open_buffer(path) or bufnr_exact(path)
  local loaded = bufnr ~= -1 and vim.api.nvim_buf_is_loaded(bufnr)
  if before.buffer and not loaded then
    return false
  end

  local rewrite = before.disk ~= nil and before.disk ~= now.disk
  if rewrite and not write_exact(path, before.disk) then
    half_restored[base] = read_file(path)
    return false
  end
  half_restored[base] = nil

  if loaded and (rewrite or (not before.buffer and vim.bo[bufnr].modified)) then
    pcall(vim.api.nvim_buf_call, bufnr, function()
      vim.cmd("silent! edit!")
    end)
  end
  if not before.buffer then
    return true
  end
  local ok = pcall(function()
    vim.api.nvim_buf_set_lines(bufnr, 0, -1, false, before.buffer.lines)
    for _, name in ipairs(TEXT_OPTIONS) do
      vim.bo[bufnr][name] = before.buffer.options[name]
    end
    vim.bo[bufnr].modified = true
  end)
  return ok and (before.disk ~= nil or not now.disk)
end

--- Restore every file in checkpoint `id` (or the most recent one when nil)
--- from its snapshot: a byte-exact write to disk, plus a reload of any
--- currently loaded buffer for that path. Edits that were unsaved before the replace come back as unsaved edits.
--- A file that no longer holds what the apply left (changed since, on disk or in an unsaved buffer) is left alone
--- unless `force`. So is one the apply is not known to have changed.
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

    local base = dir .. "/" .. entry.snapshot
    local before = load_state(base)
    if not before.disk and not (entry.no_file and before.buffer) then
      notify.warn("checkpoint: the snapshot of " .. entry.path .. " is gone — not restored")
    else
      local now, after = current_state(entry.path), load_state(base .. ".after")
      if not force then
        if not after.disk and not after.buffer then
          -- the apply did not change this file: what differs is later work
          if not vim.deep_equal(now, before) then
            kept[#kept + 1] = entry.path
          end
          goto continue
        elseif not is_own(base, now, before, after) then
          kept[#kept + 1] = entry.path
          goto continue
        end
      end
      if entry.unsaved and not before.buffer then
        notify.warn(
          "checkpoint: the unsaved text of "
            .. entry.path
            .. " from before the replace cannot be read — only the file is restored, the buffer keeps its text"
        )
        -- as unsaved text: it may be the last place of the user's own edits
        local bufnr = open_buffer(entry.path)
        before.buffer = bufnr and M.text_of(bufnr)
        if not bufnr then
          notify.warn("checkpoint: failed to restore " .. entry.path)
          goto continue
        end
      elseif before.buffer and (saved_since(now, after) or (not before.disk and now.disk)) then
        -- the edits from before the replace were saved with it, or there was no file before it: they stay saved
        local bytes = saved_bytes(before.buffer)
        before = bytes and { disk = bytes } or before
      end
      if restore(base, entry.path, before, now) then
        restored = restored + 1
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
          "left %d file(s) alone, changed since the replace or not known to be changed by it "
            .. "(:ReplaceUndo! overwrites them): %s",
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
