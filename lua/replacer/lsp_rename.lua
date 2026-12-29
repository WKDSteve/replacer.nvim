---@module 'replacer.lsp_rename'
--- Soft LSP integration (--lsp): when a match's old/new text both look like
--- plain identifiers and its buffer has an attached LSP client that
--- supports rename, offer an LSP-driven rename (a proper workspace-wide
--- symbol rename) instead of a plain text edit for that one match --
--- falling back to plain text replace otherwise (ineligible text shape, no
--- client, or the request failed/timed out). Never a hard requirement:
--- every fallback path is silent and safe.
---
--- Position-based (uses the match's own lnum/col0 via textDocument/rename
--- directly), not cursor-based (unlike vim.lsp.buf.rename()) -- so this
--- never moves the user's cursor or window, which matters since it can run
--- from inside a picker callback.
---
--- The rename reaches files the search did not name. Each of them goes the way of a text replace (`replacer.apply`):
--- `safe_mode` and `before_apply` are asked, the checkpoint gets a snapshot, the file is written. Two things differ.
--- A symbol is renamed everywhere or not at all, so one file that may not be touched refuses the whole rename. And a
--- buffer that held unsaved work before is changed but not written: the user has not chosen that file.

local M = {}

local apply = require("replacer.apply")
local notify = require("replacer.util.notify")

---@class RP_LspOpts
---@field cfg RP_Config|nil
---@field write_changes boolean|nil

---@class RP_LspReport
---@field files string[]      # the files the rename wrote; those it changed, when nothing is to be written
---@field unsaved string[]    # those of them that were not written
---@field refused RP_Match[]  # matches whose rename was not applied: nothing was changed for them
---@field reasons string[]    # why, with the file: "b.lua (before_apply)"

---@class RP_LspFile
---@field key string
---@field uri string
---@field bufnr integer|nil
---@field path string
---@field tick integer|nil    # the text the server's answer is about
---@field verdict string|nil  # why it may not be touched, false once it may
---@field stale boolean|nil   # see `outdated`
---@field client table|nil    # the server whose edits it gets
---@field unsaved boolean|nil

--- True when `text` looks like a plain identifier (letters/digits/
--- underscore only, at least one char) -- the shape LSP rename is designed
--- for. Anything else (whitespace, punctuation, partial tokens, multi-word
--- phrases) falls back to plain text.
---@param text string|nil
---@return boolean
function M.looks_like_identifier(text)
  return text ~= nil and text ~= "" and text:match("^[%w_]+$") ~= nil
end

---@internal
--- List LSP clients attached to `bufnr`, tolerant of the Neovim API
--- generation (vim.lsp.get_clients is 0.10+; older versions only have
--- get_active_clients).
---@param bufnr integer
---@return table[]
local function list_clients(bufnr)
  if vim.lsp.get_clients then
    local ok, clients = pcall(vim.lsp.get_clients, { bufnr = bufnr })
    if ok and clients then
      return clients
    end
  end
  ---@diagnostic disable-next-line: deprecated
  if vim.lsp.get_active_clients then
    ---@diagnostic disable-next-line: deprecated
    local ok, clients = pcall(vim.lsp.get_active_clients, { bufnr = bufnr })
    if ok and clients then
      return clients
    end
  end
  return {}
end

---@internal
---@param client table
---@return boolean
local function supports_rename(client)
  if client.supports_method then
    local ok, result = pcall(client.supports_method, client, "textDocument/rename")
    if ok then
      return result == true
    end
  end
  return client.server_capabilities ~= nil and client.server_capabilities.renameProvider ~= nil
end

---@internal
--- Find an attached client for `bufnr` that supports textDocument/rename.
---@param bufnr integer
---@return table|nil
local function rename_capable_client(bufnr)
  for _, client in ipairs(list_clients(bufnr)) do
    if supports_rename(client) then
      return client
    end
  end
  return nil
end

---@internal
--- A byte of a name: outside of ASCII every one counts as a letter.
local WORD = "[%w_\128-\255]"
local NO_WORD = "[^%w_\128-\255]"

---@internal
--- A match that is only part of a longer identifier ("foo" in "foobar"): the
--- server would rename the whole symbol, which is not what was searched.
---@param match RP_Match
---@param line string
---@return boolean
local function is_whole_identifier(match, line)
  local after = match.col0 + #match.old + 1
  return not line:sub(match.col0, match.col0):match(WORD) and not line:sub(after, after):match(WORD)
end

---@internal
--- The match stood as a whole word in the line it was found in and is part of a longer one now: an earlier rename of
--- this run (per file, or out of a picker) has reached it, `foo` is the start of `foox`.
---@param match RP_Match
---@return boolean
local function renamed_before(match)
  if not match.line or not M.looks_like_identifier(match.old) then
    return false
  end
  local ok, bufnr = pcall(vim.fn.bufadd, match.path)
  if not ok or bufnr == 0 or not vim.api.nvim_buf_is_loaded(bufnr) then
    return false
  end
  local line = vim.api.nvim_buf_get_lines(bufnr, match.lnum - 1, match.lnum, false)[1] or ""
  return line:sub(match.col0 + 1, match.col0 + #match.old) == match.old
    and is_whole_identifier(match, match.line)
    and not is_whole_identifier(match, line)
end

---@internal
--- Column of byte `col0` in the unit the server counts in.
---@param line string
---@param col0 integer
---@param encoding string
---@return integer
local function server_column(line, col0, encoding)
  if encoding == "utf-8" then
    return col0
  end
  local ok, utf32, utf16 = pcall(vim.str_utfindex, line:sub(1, col0))
  if not ok then
    return col0
  end
  return encoding == "utf-32" and utf32 or utf16
end

---@internal
--- Ask the server for the edit that renames `match`; nothing is applied here.
--- Always calls `on_edit` exactly once, with nil for "fall back to plain text".
---@param match RP_Match
---@param new_text string
---@param on_edit fun(found: { edit: table, client: table }|nil, stale: boolean|nil)  # stale: not at its place any more
---@return nil
local function request_edit(match, new_text, on_edit)
  if not M.looks_like_identifier(match.old) or not M.looks_like_identifier(new_text) then
    return on_edit(nil)
  end

  local ok_add, bufnr = pcall(vim.fn.bufadd, match.path)
  if not ok_add or not bufnr or bufnr == 0 then
    return on_edit(nil)
  end
  apply.refresh_from_disk(bufnr)
  pcall(vim.fn.bufload, bufnr)
  if not vim.api.nvim_buf_is_loaded(bufnr) then
    return on_edit(nil)
  end

  local client = rename_capable_client(bufnr)
  local line = vim.api.nvim_buf_get_lines(bufnr, match.lnum - 1, match.lnum, false)[1] or ""
  -- the server renames whatever stands there now
  if line:sub(match.col0 + 1, match.col0 + #match.old) ~= match.old or apply.moved(match, line) then
    return on_edit(nil, true)
  end
  if not client or not is_whole_identifier(match, line) then
    return on_edit(nil)
  end

  local uri = require("lib.nvim.uri").from_buf(bufnr)
  local character = server_column(line, match.col0, client.offset_encoding or "utf-16")
  local params = {
    textDocument = { uri = uri },
    position = { line = match.lnum - 1, character = character },
    newName = new_text,
  }

  -- Dot-call form (client.request(client, ...)), not client:request(...):
  -- works across every Neovim LSP client API generation, unlike the
  -- method-call sugar which only exists on newer client objects.
  local ok_req = client.request(client, "textDocument/rename", params, function(err, result)
    if err or type(result) ~= "table" then
      return on_edit(nil)
    end
    on_edit({ edit = result, client = client })
  end, bufnr)

  if not ok_req then
    on_edit(nil)
  end
end

---@internal
--- What tells the file of buffer `bufnr` apart from every other one. The server may spell a path in its own way (a
--- linked folder as it was typed, while Neovim resolves it in a buffer's name): the names are compared resolved. A file
--- on a share is not looked at again.
---@param bufnr integer
---@return string
local function file_key(bufnr)
  local name = vim.api.nvim_buf_get_name(bufnr)
  return require("replacer.util.file_key").of(name) or (bufnr .. "|" .. name)
end

---@internal
--- The files of one batch: one entry per file, however the answers spell it.
---@return fun(uri: string): RP_LspFile
local function file_index()
  local by_uri, by_key = {}, {}
  return function(uri)
    local file = by_uri[uri]
    if not file then
      local ok, bufnr = pcall(require("lib.nvim.uri").to_buf, uri)
      ok = ok and bufnr > 0
      local key = ok and file_key(bufnr) or uri
      file = by_key[key]
        or {
          key = key,
          uri = uri,
          bufnr = ok and bufnr or nil,
          path = ok and vim.api.nvim_buf_get_name(bufnr) or uri,
        }
      by_uri[uri], by_key[key] = file, file
    end
    return file
  end
end

---@internal
--- What an answer is about: its files, and the first file operation in it ("rename", "create", "delete"). Raises on an
--- answer that is not a workspace edit.
---@param edit table
---@param file_of fun(uri: string): RP_LspFile
---@return RP_LspFile[] files, string|nil operation
local function reach(edit, file_of)
  local files, operation = {}, nil
  local function add(uri, edits)
    for _, e in ipairs(edits) do
      local from, to = e.range.start, e.range["end"]
      assert(from.line and from.character and to.line and to.character and e.newText)
    end
    if #edits > 0 then
      files[#files + 1] = file_of(uri)
    end
  end
  for _, change in ipairs(edit.documentChanges or {}) do
    if change.kind then
      operation = operation or tostring(change.kind)
    else
      add(change.textDocument.uri, change.edits)
    end
  end
  if not edit.documentChanges then
    for uri, edits in pairs(edit.changes or {}) do
      add(uri, edits)
    end
  end
  table.sort(files, function(a, b)
    return a.path < b.path
  end)
  return files, operation
end

---@internal
--- Every file of an answer without file operations, with its edits.
---@param edit table
---@param visit fun(uri: string, edits: table[])
local function each_file_edits(edit, visit)
  for _, change in ipairs(edit.documentChanges or {}) do
    visit(change.textDocument.uri, change.edits)
  end
  if not edit.documentChanges then
    for uri, edits in pairs(edit.changes or {}) do
      visit(uri, edits)
    end
  end
end

---@internal
--- One workspace edit out of the answers of one server. Every answer was
--- computed on the same, unchanged text, so two matches of one symbol bring the
--- same edits twice; each is kept once, however the answers spell the file.
---@param found { edit: table }[]  # without file operations
---@param file_of fun(uri: string): RP_LspFile
---@return table edit
---@return table<string, table[]> by_file  # `file_key` -> the text edits of that file
---@return RP_LspFile[] files
local function merge_edits(found, file_of)
  local seen = {}
  local by_file, files = {}, {}

  local function add(uri, edits)
    if #edits == 0 then
      return
    end
    local file = file_of(uri)
    local key = file.key
    if not by_file[key] then
      by_file[key] = {}
      files[#files + 1] = file
    end
    for _, e in ipairs(edits) do
      local from, to = e.range.start, e.range["end"]
      local id =
        table.concat({ key, from.line, from.character, to.line, to.character, e.newText }, "|")
      if not seen[id] then
        seen[id] = true
        table.insert(by_file[key], { range = e.range, newText = e.newText })
      end
    end
  end

  for _, f in ipairs(found) do
    each_file_edits(f.edit, add)
  end

  local changes = {}
  for _, file in ipairs(files) do
    -- version 0: "not versioned"; Neovim compares it as a number
    changes[#changes + 1] =
      { textDocument = { uri = file.uri, version = 0 }, edits = vim.deepcopy(by_file[file.key]) }
  end
  return { documentChanges = changes }, by_file, files
end

---@internal
--- Where an edit is in its buffer, in bytes, and what stands there.
---@param bufnr integer
---@param edit table
---@param encoding string
---@return { line: string, last: string, from: integer, to: integer, text: string, past_end: boolean }
local function span(bufnr, edit, encoding)
  local from, to = edit.range.start, edit.range["end"]
  local function place(pos)
    local line = vim.api.nvim_buf_get_lines(bufnr, pos.line, pos.line + 1, false)[1] or ""
    if encoding == "utf-8" or pos.character == math.huge then
      return line, math.min(pos.character, #line)
    end
    local ok, col = pcall(vim.str_byteindex, line, pos.character, encoding == "utf-16")
    return line, ok and col or #line
  end
  local line, col0 = place(from)
  local count = vim.api.nvim_buf_line_count(bufnr)
  local past_end = to.line >= count and from.line < count
  if past_end then
    to = { line = count - 1, character = math.huge } -- "up to the end" is the start of the line behind the last one
  end
  local last, col1 = place(to)
  local ok, text = pcall(vim.api.nvim_buf_get_text, bufnr, from.line, col0, to.line, col1, {})
  return {
    line = line,
    last = last,
    from = col0,
    to = col1,
    text = ok and table.concat(text, "\n") or "",
    past_end = past_end,
  }
end

---@internal
--- What is wrong with an edit that is said to rename `old`, nil when nothing is. `old` stands in the replaced text as a
--- whole word, and what stands around it there comes back in the new text: `foo-bar` or `$foo` replaced as a whole is
--- another name. An edit that replaces a part of a word is about that word, and an insertion about its line (the alias of
--- an import stands before the path). Where `old` is missing, the server knows another text than the one there is (a file
--- that changed on disk and is not open).
---@param bufnr integer
---@param edit table
---@param encoding string
---@param old string
---@return string|nil why
local function mismatch(bufnr, edit, encoding, old)
  local at = span(bufnr, edit, encoding)
  local from, to = edit.range.start, edit.range["end"]
  local word = "%f" .. WORD .. old:lower() .. "%f" .. NO_WORD -- a language may not care about case
  local missing = ("no '%s' where the server renames"):format(old)
  if from.line == to.line and from.character == to.character then
    return not at.line:lower():find(word) and missing or nil
  end

  local head = at.line:sub(1, at.from):match(WORD .. "*$")
  local tail = at.last:sub(at.to + 1):match("^" .. WORD .. "*")
  local text = head .. at.text .. tail
  local new = head .. edit.newText:gsub("\r\n?", "\n") .. tail
  if at.past_end then
    text = text .. "\n"
    new = vim.endswith(new, "\n") and new or new .. "\n"
  end

  -- the pieces around `old`, in order: the first starts the new text, the last ends it
  local lower, start, reached = text:lower(), 1, 1
  local first, last = lower:find(word)
  if not first then
    return missing
  end
  local changed = ("more than '%s' is replaced"):format(old)
  while first do
    local piece = text:sub(start, first - 1)
    local s, e = new:find(piece, reached, true)
    if not s or (start == 1 and s ~= 1) then
      return changed
    end
    start, reached = last + 1, e + 1
    first, last = lower:find(word, start)
  end
  local rest = text:sub(start)
  return (#new - #rest + 1 < reached or not vim.endswith(new, rest)) and changed or nil
end

---@internal
---@param p table
---@param q table
---@return integer  # below, at or above 0: `p` is before, at or behind `q`
local function by_place(p, q)
  return p.line ~= q.line and p.line - q.line or p.character - q.character
end

---@internal
--- Whether two edits cannot both be applied. Two answers do not know of each other: there an insertion at the edge of
--- the other edit counts, too (`{ foo }` renamed to `{ foo: new }` by one and to `{ new: foo }` by the other).
---@param a table
---@param b table
---@param one_answer boolean
---@return boolean
local function collide(a, b, one_answer)
  local a0, a1, b0, b1 = a.range.start, a.range["end"], b.range.start, b.range["end"]
  if by_place(a0, b1) < 0 and by_place(b0, a1) < 0 then
    return true
  end
  local inserts = by_place(a0, a1) == 0 or by_place(b0, b1) == 0
  return not one_answer and inserts and by_place(a0, b1) <= 0 and by_place(b0, a1) <= 0
end

---@internal
---@param a table
---@param b table
---@return boolean
local function comes_first(a, b)
  local by_start = by_place(a.range.start, b.range.start)
  return by_start < 0 or (by_start == 0 and by_place(a.range["end"], b.range["end"]) < 0)
end

---@internal
--- The index at which `edit` belongs in `list`, which is in order.
---@param list table[]
---@param edit table
---@return integer
local function place_in(list, edit)
  local low, high = 1, #list + 1
  while low < high do
    local middle = math.floor((low + high) / 2)
    if comes_first(edit, list[middle]) then
      high = middle
    else
      low = middle + 1
    end
  end
  return low
end

---@internal
--- The edits of a file as matches, for the `before_apply` hook: what stands there now and is about to be replaced.
---@param path string
---@param bufnr integer
---@param edits table[]
---@param encoding string
---@return RP_Match[]
local function as_matches(path, bufnr, edits, encoding)
  local matches = {}
  for _, e in ipairs(edits) do
    local at = span(bufnr, e, encoding)
    matches[#matches + 1] = {
      id = 0,
      path = path,
      lnum = e.range.start.line + 1,
      col0 = at.from,
      old = at.text,
      line = at.line,
    }
  end
  return matches
end

---@internal
--- Why the rename may not touch `file`, nil when it may. Loads the file; nothing is changed.
---@param file RP_LspFile
---@param edits table[]
---@param client table
---@param new_text string
---@param opts RP_LspOpts
---@return string|nil reason
local function refusal(file, edits, client, new_text, opts)
  local bufnr, cfg = file.bufnr, opts.cfg
  if not bufnr then
    return "not a file"
  end
  if vim.api.nvim_buf_is_loaded(bufnr) then
    if vim.bo[bufnr].buftype ~= "" then
      return "not a file"
    end
  elseif vim.fn.filereadable(file.path) == 0 then
    return "no such file"
  end
  local unsafe = apply.safe_mode_skip_reason(file.path, cfg)
  if unsafe then
    return "safe_mode: " .. unsafe
  end
  pcall(vim.fn.bufload, bufnr)
  if not vim.api.nvim_buf_is_loaded(bufnr) then
    return "cannot be loaded"
  end
  if not vim.bo[bufnr].modifiable then
    return "not modifiable"
  end
  -- known before the first file is written; a file with unsaved work is not written
  if
    opts.write_changes
    and not vim.bo[bufnr].modified
    and (vim.bo[bufnr].readonly or vim.fn.filewritable(file.path) == 0)
    and vim.fn.filereadable(file.path) == 1
  then
    return "read-only"
  end
  -- the server read the file on disk: its positions are not those of the buffer
  if vim.bo[bufnr].modified and client.id and not vim.lsp.buf_is_attached(bufnr, client.id) then
    return "unsaved changes the server does not know"
  end
  file.tick = file.tick or vim.api.nvim_buf_get_changedtick(bufnr)
  local matches = as_matches(file.path, bufnr, edits, client.offset_encoding or "utf-16")
  local proceed = require("replacer.hooks").run(
    "before_apply",
    { path = file.path, matches = matches, new_text = new_text },
    cfg
  )
  return not proceed and "before_apply" or nil
end

---@internal
--- Whether the text of `file` is no longer the one the answer is about: changed by a hook, or on disk by another
--- program.
---@param file RP_LspFile
---@return boolean
local function outdated(file)
  if file.stale == nil then
    apply.refresh_from_disk(file.bufnr)
    file.stale = not vim.api.nvim_buf_is_loaded(file.bufnr)
      or vim.api.nvim_buf_get_changedtick(file.bufnr) ~= file.tick
  end
  return file.stale
end

---@internal
--- Take out of `found` every answer that may not be applied, before anything is changed. An answer is one symbol: it is
--- applied to all of its files or to none.
---@param found table<integer, { edit: table, client: table }>  # by item; changed in place
---@param items RP_Match[]
---@param file_of fun(uri: string): RP_LspFile
---@param new_text string
---@param opts RP_LspOpts
---@return table<integer, boolean> refused, table<string, boolean> keys, string[] reasons  # keys: files of refused answers
local function sift(found, items, file_of, new_text, opts)
  local count = #items
  local refused, keys, reasons, seen = {}, {}, {}, {}
  local reached, edits = {}, {}

  local function refuse(i, name, why)
    local reason = ("%s (%s)"):format(vim.fn.fnamemodify(name, ":."), why)
    if not seen[reason] then
      seen[reason] = true
      reasons[#reasons + 1] = reason
    end
    refused[i], found[i] = true, nil
    for _, file in ipairs(reached[i]) do
      keys[file.key] = true
    end
  end

  local by_client = {}
  for i = 1, count do
    if found[i] then
      local ok, files, operation = pcall(reach, found[i].edit, file_of)
      reached[i] = ok and files or {}
      if not ok then
        found[i] = nil -- like a request that failed: replaced as text
      elseif operation then
        -- Neovim's own handler writes unsaved work into the renamed file and empties a file that is "created"
        local name = files[1] and files[1].path or "the project"
        refuse(i, name, ("the server wants to %s files, too"):format(operation))
      else
        by_client[found[i].client] = by_client[found[i].client] or {}
        table.insert(by_client[found[i].client], found[i])
      end
    end
  end
  for client, answers in pairs(by_client) do
    edits[client] = select(2, merge_edits(answers, file_of))
  end

  for i = 1, count do
    for _, file in ipairs(found[i] and reached[i] or {}) do
      if file.verdict == nil then
        local client = found[i].client
        file.verdict = refusal(file, edits[client][file.key], client, new_text, opts) or false
      end
      if file.verdict then
        refuse(i, file.path, file.verdict)
        break
      end
    end
  end
  local taken, checked = {}, {} -- per file: the edits of the answers let through, in order; what `mismatch` said of an edit
  --- What is wrong with the edits of answer `i`, looked at one by one: the file and the reason.
  ---@param i integer
  ---@return RP_LspFile|nil file, string|nil why
  local function flaw(i)
    local old, encoding = items[i].old, found[i].client.offset_encoding or "utf-16"
    local own, bad, why = {}, nil, nil
    each_file_edits(found[i].edit, function(uri, list)
      local file = #list > 0 and not bad and file_of(uri)
      if not file then
        return
      end
      taken[file.key] = taken[file.key] or { ids = {}, list = {} }
      local others = taken[file.key]
      for _, e in ipairs(list) do
        local from, to = e.range.start, e.range["end"]
        local id =
          table.concat({ from.line, from.character, to.line, to.character, e.newText }, "|")
        local place = table.concat({ file.key, old, id }, "|")
        if checked[place] == nil then
          checked[place] = mismatch(file.bufnr, e, encoding, old) or false
        end
        if checked[place] then
          bad, why = file, checked[place]
          return
        end
        local mine = own[file.key] or { file = file, ids = {}, list = {} }
        own[file.key] = mine
        if not others.ids[id] and not mine.ids[id] then
          mine.ids[id] = true
          mine.list[#mine.list + 1] = e
        end
      end
    end)
    if bad then
      return bad, why
    end
    -- in order, an edit can only meet the ones next to it
    for key, mine in pairs(own) do
      local others = taken[key].list
      table.sort(mine.list, comes_first)
      for n, e in ipairs(mine.list) do
        if n > 1 and collide(mine.list[n - 1], e, true) then
          return mine.file, "the server's edits overlap"
        end
        local at = place_in(others, e)
        if
          (others[at - 1] and collide(others[at - 1], e, false))
          or (others[at] and collide(others[at], e, false))
        then
          return mine.file, "overlaps the rename of another symbol"
        end
      end
    end
    for key, mine in pairs(own) do
      local others = taken[key]
      for id in pairs(mine.ids) do
        others.ids[id] = true
      end
      for _, e in ipairs(mine.list) do
        table.insert(others.list, place_in(others.list, e), e)
      end
    end
  end

  -- after the last hook, which may have changed a file that was asked for before
  for i = 1, count do
    local client = found[i] and found[i].client
    for _, file in ipairs(client and reached[i] or {}) do
      if outdated(file) then
        refuse(i, file.path, "changed since the server was asked")
        break
      elseif file.client and file.client ~= client then
        -- both answers are about the text before either of them
        refuse(i, file.path, "another server renames in it")
        break
      end
    end
    if found[i] then
      local file, why = flaw(i)
      if file and why then
        refuse(i, file.path, why)
      end
    end
    for _, file in ipairs(found[i] and reached[i] or {}) do
      file.client = client
    end
  end
  return refused, keys, reasons
end

---@internal
--- After the edits: hooks, the write, and what the checkpoint needs to tell a later change from this one.
---@param files RP_LspFile[]
---@param spots table<string, integer>  # edits per file key
---@param broken boolean                # an edit raised: nothing is written
---@param items RP_Match[]
---@param opts RP_LspOpts
---@param report RP_LspReport
---@return table<string, boolean> lost  # keys of the files whose buffer was closed before they were written
local function settle(files, spots, broken, items, opts, report)
  local checkpoint = require("replacer.checkpoint")
  local lost = {}
  for _, file in ipairs(files) do
    local bufnr = file.bufnr
    local function loaded()
      return vim.api.nvim_buf_is_loaded(bufnr)
    end
    if not loaded() or vim.api.nvim_buf_get_changedtick(bufnr) ~= file.tick then
      local text = loaded() and checkpoint.text_of(bufnr)
      if text then
        require("replacer.hooks").run(
          "after_apply",
          { path = file.path, spots = spots[file.key], skipped = 0 },
          opts.cfg
        )
      end
      local failed = false
      if loaded() and vim.bo[bufnr].modified then
        if opts.write_changes and not file.unsaved and not broken then
          failed = not apply.write_buffer(file.path, bufnr, opts.cfg)
        end
      elseif not loaded() then
        failed = not (text and checkpoint.is_saved(file.path, text)) -- a hook has closed it
      end
      if failed then
        notify.error("failed to write " .. vim.fn.fnamemodify(file.path, ":."))
      end
      if not loaded() then
        lost[file.key] = failed or nil
      elseif vim.bo[bufnr].modified then
        report.unsaved[#report.unsaved + 1] = file.path
      end
      if not failed and not (opts.write_changes and loaded() and vim.bo[bufnr].modified) then
        report.files[#report.files + 1] = file.path
      end
      checkpoint.wrote(file.path, items)
    end
  end
  return lost
end

---@internal
--- How the edits of its file meet a match: "renamed" (one starts exactly there), "touched" (one reaches into it), nil.
---@param edits table[]
---@param lnum0 integer
---@param from integer  # server columns, `to` exclusive
---@param to integer
---@return "renamed"|"touched"|nil
local function meets(edits, lnum0, from, to)
  local touched
  for _, e in ipairs(edits) do
    local s, f = e.range.start, e.range["end"]
    if
      s.line == lnum0
      and s.character == from
      and (f.line ~= s.line or f.character ~= s.character)
    then
      return "renamed"
    end
    -- an insertion at the edge of the word belongs to it, a replaced neighbour does not
    local empty = s.line == f.line and s.character == f.character
    local starts_before = s.line < lnum0
      or (s.line == lnum0 and (s.character < to or (empty and s.character == to)))
    local ends_behind = f.line > lnum0
      or (f.line == lnum0 and (f.character > from or (empty and f.character == from)))
    if starts_before and ends_behind then
      touched = "touched"
    end
  end
  return touched
end

local track_ns = vim.api.nvim_create_namespace("replacer.lsp_rename")

--- Attempt LSP rename for every item in `items`, blocking (vim.wait) until
--- every server answered or `timeout_ms` elapses. The answers are collected
--- first and applied together: applying each one as it arrives would run the
--- second edit of a symbol on text the first already changed. An answer after
--- the timeout is ignored, its item is a fallback (never applied twice).
---
--- `fallback` is what may be replaced as text: nothing of the server reached it, and its position is the one after the
--- rename. An item the server's edit may have changed, or whose answer names no file it can be found in, is in neither
--- list but in `held`: a text replace over it could rename it a second time. One whose rename was not applied is in
--- `report.refused`: nothing of it was changed, and it is not replaced as text either.
---@param items RP_Match[]
---@param new_text string
---@param timeout_ms integer|nil
---@param opts RP_LspOpts|nil
---@return RP_Match[] lsp_renamed, RP_Match[] fallback, RP_Match[] held, RP_LspReport report
---@see replacer.apply.apply_matches
function M.try_rename_batch(items, new_text, timeout_ms, opts)
  opts = opts or {}
  local all_items = items
  ---@type RP_LspReport
  local report = { files = {}, unsaved = {}, refused = {}, reasons = {} }
  ---@type RP_Match[], RP_Match[], RP_Match[]
  local lsp_renamed, fallback, held = {}, {}, {}
  items = vim.tbl_filter(function(it)
    if renamed_before(it) then
      held[#held + 1] = it
      return false
    end
    return true
  end, items)

  local pending, closed = #items, false
  local found, stale = {}, {}
  for i, it in ipairs(items) do
    request_edit(it, new_text, function(answer, is_stale)
      if not closed then
        found[i], stale[i] = answer, is_stale
        pending = pending - 1
      end
    end)
  end
  local ticks = {}
  for _, bufnr in ipairs(vim.api.nvim_list_bufs()) do
    if vim.api.nvim_buf_is_loaded(bufnr) then
      ticks[bufnr] = vim.api.nvim_buf_get_changedtick(bufnr)
    end
  end
  if pending > 0 then
    pcall(vim.wait, timeout_ms or 2000, function()
      return pending <= 0
    end, 10)
  end
  closed = true

  local item_paths = {}
  for _, it in ipairs(items) do
    item_paths[require("replacer.util.file_key").id(it.path)] = it.path
  end
  local index = file_index()
  ---@param uri string
  ---@return RP_LspFile
  local function file_of(uri)
    local file = index(uri)
    if file.bufnr and not file.tick then
      file.tick = ticks[file.bufnr]
    end
    -- the spelling of the search, where it named the file
    file.path = item_paths[file.key] or file.path
    return file
  end
  local refused, refused_keys, reasons = sift(found, items, file_of, new_text, opts)
  report.reasons = reasons

  local groups, order = {}, {}
  for i = 1, #items do
    local f = found[i]
    if f then
      if not groups[f.client] then
        groups[f.client] = {}
        order[#order + 1] = f.client
      end
      table.insert(groups[f.client], f)
    end
  end

  if #order == 0 and not next(refused) then
    return lsp_renamed, vim.list_extend(fallback, items), held, report
  end

  local plans, files, spots = {}, {}, {}
  for _, client in ipairs(order) do
    local ok, edit, by_file, touched = pcall(merge_edits, groups[client], file_of)
    for _, file in ipairs(ok and touched or {}) do
      if not spots[file.key] then
        files[#files + 1] = file
      end
      spots[file.key] = (spots[file.key] or 0) + #by_file[file.key]
    end
    plans[#plans + 1] = {
      client = client,
      edit = ok and edit or nil,
      by_file = ok and by_file or {},
      encoding = client.offset_encoding or "utf-16",
      changes = ok and (#edit.documentChanges > 0),
    }
  end

  -- where every match stands, before anything moves it
  local places, keys = {}, {}
  for i, it in ipairs(items) do
    local ok, bufnr = pcall(vim.fn.bufadd, it.path)
    if ok and bufnr > 0 and vim.api.nvim_buf_is_loaded(bufnr) then
      keys[bufnr] = keys[bufnr] or file_key(bufnr)
      local key = keys[bufnr]
      local line = vim.api.nvim_buf_get_lines(bufnr, it.lnum - 1, it.lnum, false)[1] or ""
      local place = { bufnr = bufnr, key = key, tick = vim.api.nvim_buf_get_changedtick(bufnr) }
      for _, plan in ipairs(plans) do
        local edits = plan.by_file[key]
        if edits then
          place.known = true
          place.met = place.met
            or meets(
              edits,
              it.lnum - 1,
              server_column(line, it.col0, plan.encoding),
              server_column(line, it.col0 + #it.old, plan.encoding)
            )
        end
        if found[i] and found[i].client == plan.client then
          place.answered = plan.changes
        end
      end
      if place.known and not place.met then
        local ok_mark, mark =
          pcall(vim.api.nvim_buf_set_extmark, bufnr, track_ns, it.lnum - 1, it.col0, {})
        place.mark = ok_mark and mark or nil
      end
      places[i] = place
    end
  end

  table.sort(files, function(a, b)
    return a.path < b.path
  end)
  for _, file in ipairs(files) do
    file.unsaved = vim.bo[file.bufnr].modified or vim.fn.filereadable(file.path) == 0
  end
  local checkpoint = require("replacer.checkpoint")
  local no_snapshot = checkpoint.extend(
    all_items,
    vim.tbl_map(function(file)
      return file.path
    end, files)
  )
  if #no_snapshot > 0 then
    notify.warn("no snapshot for :ReplaceUndo of " .. table.concat(no_snapshot, ", "))
  end

  local broken = false -- an edit that raised on the way: what it reached is not known
  for _, plan in ipairs(plans) do
    if plan.changes then
      local ok = pcall(vim.lsp.util.apply_workspace_edit, plan.edit, plan.encoding)
      broken = broken or not ok
    end
  end

  local lost = settle(files, spots, broken, all_items, opts, report)

  -- files an answer was about without naming them: every match in them is in doubt
  local doubtful = {}
  for i = 1, #items do
    local p = places[i]
    if p and not p.known then
      local changed = not vim.api.nvim_buf_is_valid(p.bufnr)
        or vim.api.nvim_buf_get_changedtick(p.bufnr) ~= p.tick
      doubtful[p.key] = doubtful[p.key] or p.answered or changed
    end
  end

  for i, it in ipairs(items) do
    local p = places[i]
    if stale[i] then
      fallback[#fallback + 1] = it -- the text replace finds the same, skips it and says so
    elseif refused[i] or (p and not p.met and refused_keys[p.key]) then
      report.refused[#report.refused + 1] = it
    elseif not p then
      fallback[#fallback + 1] = it
    elseif p.met == "renamed" and not broken then
      if not lost[p.key] then -- said as a failed write
        lsp_renamed[#lsp_renamed + 1] = it
      end
    elseif p.met or doubtful[p.key] or (broken and (p.known or p.answered)) then
      held[#held + 1] = it
    elseif not p.known then
      fallback[#fallback + 1] = it
    else
      -- the server changed the file around it: it may have moved
      local ok, pos = pcall(vim.api.nvim_buf_get_extmark_by_id, p.bufnr, track_ns, p.mark or 0, {})
      local line = ok
        and pos[1]
        and vim.api.nvim_buf_get_lines(p.bufnr, pos[1], pos[1] + 1, false)[1]
      if line and line:sub(pos[2] + 1, pos[2] + #it.old) == it.old then
        fallback[#fallback + 1] =
          vim.tbl_extend("force", it, { lnum = pos[1] + 1, col0 = pos[2], line = line })
      else
        held[#held + 1] = it
      end
    end
  end
  for _, bufnr in ipairs(vim.tbl_keys(keys)) do
    if vim.api.nvim_buf_is_valid(bufnr) then
      vim.api.nvim_buf_clear_namespace(bufnr, track_ns, 0, -1)
    end
  end
  checkpoint.adopt(all_items, fallback)
  return lsp_renamed, fallback, held, report
end

--- Attempt an LSP rename for one match. Calls `on_done(ok)` exactly once: true
--- when the workspace edit was applied (or may have been: `held`), false to signal "fall back to plain
--- text replace" for this match. Blocks like |try_rename_batch|.
---@param match RP_Match
---@param new_text string
---@param on_done fun(ok: boolean)
---@return nil
function M.try_rename(match, new_text, on_done)
  local _, fallback = M.try_rename_batch({ match }, new_text)
  on_done(#fallback == 0)
end

return M
