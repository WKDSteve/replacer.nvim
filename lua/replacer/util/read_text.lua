---@module 'replacer.util.read_text'
--- Does a file still hold what its buffer has last read or written? The same as `lib.nvim.fs.moved_buffers.read_text`,
--- which not every lib.nvim this plugin runs with has.
---
--- Neovim does not tell. `:checktime` reports a change by another program once, to whoever asks first, and takes the file
--- for the known one from then on; the time it keeps for `:w` cannot be asked for. So the bytes are compared: with the
--- text of the buffer, or, when that has unsaved changes, with what it was before them, as its undo history has it.
--- Whatever cannot be told counts as "no".

local uv = vim.uv or vim.loop
local api = vim.api

local M = {}

---@param text string  UTF-8
---@param encoding string  a 'fileencoding'
---@return string|nil
local function encoded(text, encoding)
  if encoding == "" or encoding == "utf-8" then
    return text
  end
  -- by this name `iconv` puts a mark of its own in front, and which end comes first is up to it
  local big_end = encoding == "utf-16"
  local ok, out = pcall(vim.iconv, text, "utf-8", big_end and "utf-16le" or encoding)
  if not ok or not out then
    return nil
  end
  return big_end and (out:gsub("(.)(.)", "%2%1")) or out
end

---The bytes of `lines` in a file of the format and encoding of `buf`, without the end of the last line.
---@param buf integer
---@param lines string[]
---@return string|nil body  nil: not known
---@return string eol
local function bytes_of(buf, lines)
  local bo = vim.bo[buf]
  local eol = bo.binary and "\n" or ({ dos = "\r\n", mac = "\r" })[bo.fileformat] or "\n"
  local out = {}
  for i, line in ipairs(lines) do
    line = line:gsub("\n", "\0") -- how a line of a buffer holds a NUL byte
    if eol == "\r" then
      line = line:gsub("\r", "\n") -- and how one of this format holds a line feed
    end
    out[i] = line
  end
  local body = table.concat(out, eol)
  if bo.bomb and not bo.binary then
    body = "\239\187\191" .. body
  end
  local last = encoded(eol, bo.fileencoding)
  return last and encoded(body, bo.fileencoding), last or eol
end

---@param path string
---@return string|nil
local function read(path)
  local stat = uv.fs_stat(path)
  if not stat or stat.type ~= "file" then
    return nil
  end
  local file = io.open(path, "rb")
  if not file then
    return nil
  end
  local data = file:read("*a")
  file:close()
  return data
end

---The number of the change after which the buffer was last written, nil when there is none.
---@param tree table  `undotree()`
---@return integer|nil
local function written_at(tree)
  local function among(entries)
    for _, entry in ipairs(entries) do
      if entry.save == tree.save_last then
        return entry.seq
      end
      local found = entry.alt and among(entry.alt)
      if found then
        return found
      end
    end
    return nil
  end
  return (tree.save_last or 0) > 0 and among(tree.entries) or nil
end

---The text a buffer with unsaved changes had when it was last read or written. Its history is laid under a second buffer
---for that: in the buffer itself going back would be seen by everybody. The history knows at which change the buffer was
---without unsaved ones; an older text that was once in the file does not count.
---@param buf integer
---@return string[]|nil lines  nil: the history does not reach back to it
local function text_before(buf)
  local history = vim.fn.tempname()
  local copy = api.nvim_create_buf(false, false)
  if copy == 0 then
    return nil
  end
  local lines
  pcall(function()
    api.nvim_buf_call(buf, function()
      vim.cmd("silent wundo! " .. vim.fn.fnameescape(history))
    end)
    local bo = vim.bo[copy]
    bo.swapfile, bo.undofile, bo.modeline = false, false, false
    bo.undolevels = -1 -- putting the text in is no change of its own
    api.nvim_buf_set_lines(copy, 0, -1, false, api.nvim_buf_get_lines(buf, 0, -1, false))
    bo.undolevels = 1000
    bo.modified = true -- as the buffer is: the history tells from there where that ends
    api.nvim_buf_call(copy, function()
      vim.cmd("silent rundo " .. vim.fn.fnameescape(history))
      local function clean()
        if not bo.modified then
          lines = api.nvim_buf_get_lines(copy, 0, -1, false)
        end
        return lines ~= nil
      end
      local tree = vim.fn.undotree()
      -- the user may have gone back behind it
      local last = written_at(tree)
      if last and last ~= tree.seq_cur then
        vim.cmd("silent undo " .. last)
        if clean() then
          return
        end
        vim.cmd("silent undo " .. tree.seq_cur)
      end
      local at = tree.seq_cur
      while at > 0 do
        vim.cmd("silent undo")
        local now = vim.fn.undotree().seq_cur
        if clean() or now == at then
          return
        end
        at = now
      end
    end)
  end)
  pcall(api.nvim_buf_delete, copy, { force = true })
  os.remove(history)
  return lines
end

---Does the file at `path` hold the text `buf` has last read or written? Then `:w` writes over nothing the buffer does
---not know.
---@param buf integer  a loaded one
---@param path string
---@return boolean
function M.is_in(buf, path)
  local data = read(path)
  if not data then
    return false
  end
  ---@param lines string[]
  local function same(lines)
    local body, eol = bytes_of(buf, lines)
    -- 'fixendofline' may have added the last line end since, and some old programs end a file with a Ctrl-Z
    return body ~= nil and (data == body or data == body .. eol or data == body .. eol .. "\26")
  end
  if not vim.bo[buf].modified then
    return same(api.nvim_buf_get_lines(buf, 0, -1, false))
  end
  local ignored = vim.o.eventignore
  vim.o.eventignore = "all"
  local ok, lines = pcall(text_before, buf)
  vim.o.eventignore = ignored
  return ok and lines ~= nil and same(lines)
end

return M
