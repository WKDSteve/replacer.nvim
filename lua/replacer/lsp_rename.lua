---@module 'replacer.lsp_rename'
--- Soft LSP integration (--lsp): when a match's old/new text both look like
--- plain identifiers and its buffer has an attached LSP client that
--- supports rename, offer an LSP-driven rename (a proper workspace-wide
--- symbol rename) instead of a plain text edit for that one match --
--- falling back to plain text replace otherwise (ineligible text shape, no
--- client, or the request failed/timed out). Never a hard requirement: no
--- fallback stops the run. How many matches were replaced as text is said
--- once at its end (`replacer.dispatch`), a text replace may hit other things.
---
--- Position-based (uses the match's own lnum/col0 via textDocument/rename
--- directly), not cursor-based (unlike vim.lsp.buf.rename()) -- so this
--- never moves the user's cursor or window, which matters since it can run
--- from inside a picker callback.

local notify = require("replacer.util.notify")

local M = {}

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
--- A match that is only part of a longer identifier ("foo" in "foobar"): the
--- server would rename the whole symbol, which is not what was searched.
---@param match RP_Match
---@param line string
---@return boolean
local function is_whole_identifier(match, line)
  local after = match.col0 + #match.old + 1
  return not line:sub(match.col0, match.col0):match("[%w_]")
    and not line:sub(after, after):match("[%w_]")
end

---@internal
--- The match is where it was found. With an unsaved line above, another word stands there: the server would rename that.
---@param match RP_Match
---@param bufnr integer
---@return boolean
local function in_place(match, bufnr)
  local line = vim.api.nvim_buf_get_lines(bufnr, match.lnum - 1, match.lnum, false)[1] or ""
  return line:sub(match.col0 + 1, match.col0 + #match.old) == match.old
    and require("replacer.apply").same_line(match.line, line)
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
--- The byte at which column `character` of the server starts, the end of the line when it is shorter.
---@param line string
---@param character integer
---@param encoding string
---@return integer col0
local function byte_column(line, character, encoding)
  if encoding == "utf-8" then
    return math.min(character, #line)
  end
  local units, col0 = 0, 0
  while units < character and col0 < #line do
    local size = vim.str_utf_end(line, col0 + 1) + 1
    units = units + ((encoding == "utf-16" and size == 4) and 2 or 1)
    col0 = col0 + size
  end
  return col0
end

---@internal
--- The buffer of the file of `match`, loaded and as the file is now.
---@param match RP_Match
---@return integer|nil bufnr
local function open(match)
  local ok_add, bufnr = pcall(vim.fn.bufadd, match.path)
  if not ok_add or not bufnr or bufnr == 0 then
    return nil
  end
  require("replacer.apply").refresh_from_disk(bufnr)
  pcall(vim.fn.bufload, bufnr)
  return vim.api.nvim_buf_is_loaded(bufnr) and bufnr or nil
end

---@internal
--- Ask the server for the edit that renames `match`; nothing is applied here.
--- Always calls `on_edit` exactly once, with nil for "fall back to plain text".
---@param match RP_Match
---@param bufnr integer|nil  # its buffer (`open`), nil when the server is not to be asked
---@param new_text string
---@param on_edit fun(found: { edit: table, client: table }|nil)
---@return nil
local function request_edit(match, bufnr, new_text, on_edit)
  if not bufnr or not vim.api.nvim_buf_is_loaded(bufnr) then
    return on_edit(nil)
  end

  local client = rename_capable_client(bufnr)
  local line = vim.api.nvim_buf_get_lines(bufnr, match.lnum - 1, match.lnum, false)[1] or ""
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
    if err or result == nil or result == vim.NIL then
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
--- A part of the answer that may be missing: a server may also send null for it, which is no nil here.
---@param value any
---@return table
local function part(value)
  return type(value) == "table" and value or {}
end

---@internal
--- `part` for what has to be a table when it is there: raises for anything else.
---@param value any
---@return table
local function table_part(value)
  assert(value == nil or value == vim.NIL or type(value) == "table", "not a workspace edit")
  return part(value)
end

---@internal
--- One workspace edit out of the answers of one server; raises when one of them is no such edit. Every answer was
--- computed on the same, unchanged text, so two matches of one symbol bring the
--- same edits twice; each is kept once, however the answers spell the file.
---@param found { edit: table }[]
---@return table edit
---@return table<string, table[]> by_file  # `file_key` -> the text edits of that file
---@return { key: string, bufnr: integer|nil, unfit: boolean|nil, confirm: boolean|nil }[] files  # one for each of the first entries of `edit`
---@return { change: table, confirm: boolean }[] operations  # one for each of the entries of `edit` behind them
local function merge_edits(found)
  local seen, keys, buffers = {}, {}, {}
  local by_file, files, operations = {}, {}, {}
  local file_of = {}

  -- the server wants the user to be asked first ("outside of the workspace")
  local function to_confirm(answer, id)
    return id ~= nil and part(part(answer.changeAnnotations)[id]).needsConfirmation == true
  end

  local function add(answer, uri, edits, version)
    if #edits == 0 then
      return
    end
    local key = keys[uri]
    if not key then
      local ok, bufnr = pcall(require("lib.nvim.uri").to_buf, uri)
      ok = ok and bufnr > 0
      key = ok and file_key(bufnr) or uri
      keys[uri] = key
      buffers[key] = buffers[key] or (ok and bufnr or nil)
    end
    if not by_file[key] then
      by_file[key] = {}
      file_of[key] = { key = key, uri = uri, bufnr = buffers[key] }
      files[#files + 1] = file_of[key]
    end
    if
      type(version) == "number"
      and version > 0
      and buffers[key]
      and (vim.lsp.util.buf_versions[buffers[key]] or 0) > version
    then
      file_of[key].unfit = true -- made for an older text
    end
    for _, e in ipairs(edits) do
      if to_confirm(answer, e.annotationId) then
        file_of[key].confirm = true
      end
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
    local edit = table_part(f.edit)
    local document_changes = table_part(edit.documentChanges)
    for _, change in ipairs(document_changes) do
      if change.kind then -- a file operation
        local id = vim.inspect(change)
        if not seen[id] then
          seen[id] = true
          operations[#operations + 1] =
            { change = change, confirm = to_confirm(f.edit, change.annotationId) }
        end
      else
        add(f.edit, change.textDocument.uri, change.edits, change.textDocument.version)
      end
    end
    if #document_changes == 0 then
      for uri, edits in pairs(table_part(edit.changes)) do
        add(f.edit, uri, edits)
      end
    end
  end

  local changes = {}
  for _, file in ipairs(files) do
    -- version 0: "not versioned"; Neovim compares it as a number
    changes[#changes + 1] =
      { textDocument = { uri = file.uri, version = 0 }, edits = vim.deepcopy(by_file[file.key]) }
  end
  for _, operation in ipairs(operations) do
    changes[#changes + 1] = operation.change
  end
  return { documentChanges = changes }, by_file, files, operations
end

---@internal
--- Whether two lists hold the same edits.
---@param a table[]
---@param b table[]
---@return boolean
local function same_edits(a, b)
  if #a ~= #b then
    return false
  end
  for _, e in ipairs(a) do
    local twin = false
    for _, other in ipairs(b) do
      twin = twin or vim.deep_equal(e, other)
    end
    if not twin then
      return false
    end
  end
  return true
end

---@internal
--- Two edits of one file reach into each other: the second one would hit what the first one wrote.
---@param edits table[]
---@return boolean
local function overlap(edits)
  local function before(a, b)
    return a.line < b.line or (a.line == b.line and a.character < b.character)
  end
  local sorted = {}
  for i, e in ipairs(edits) do
    sorted[i] = { start = e.range.start, ["end"] = e.range["end"], index = i }
  end
  -- at one place the order of the answer counts: insertions, then what is replaced there
  table.sort(sorted, function(a, b)
    return before(a.start, b.start) or (not before(b.start, a.start) and a.index < b.index)
  end)
  for i = 2, #sorted do
    if before(sorted[i].start, sorted[i - 1]["end"]) then
      return true
    end
  end
  return false
end

---@internal
--- Every edit that writes the new name does so over the old one (which may stand in quotes or behind a sigil). Where
--- it does not, the file is not the one the server read.
---@param bufnr integer
---@param edits table[]
---@param encoding string
---@param new_text string
---@param olds table<string, boolean>  # the searched names, in lower case
---@return boolean
local function over_old_name(bufnr, edits, encoding, new_text, olds)
  for _, e in ipairs(edits) do
    local from, to = e.range.start, e.range["end"]
    local empty = from.line == to.line and from.character == to.character
    if e.newText == new_text and not empty then
      local line = from.line == to.line
          and vim.api.nvim_buf_get_lines(bufnr, from.line, from.line + 1, false)[1]
        or ""
      local text = line
        :sub(
          byte_column(line, from.character, encoding) + 1,
          byte_column(line, to.character, encoding)
        )
        :lower()
      local found = false
      for old in pairs(olds) do
        found = found or text:find(old, 1, true) ~= nil
      end
      if not found then
        return false
      end
    end
  end
  return true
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

local OPERATION_NAMES = { create = { "uri" }, delete = { "uri" }, rename = { "oldUri", "newUri" } }

---@internal
--- The path of a `file:` address, nil for anything else: a file operation on that would end up in the current folder.
---@param uri any
---@return string|nil
local function file_path(uri)
  if type(uri) ~= "string" or not uri:find("^[Ff][Ii][Ll][Ee]:") then
    return nil
  end
  local ok, path = pcall(require("lib.nvim.uri").to_fname, uri)
  return ok and path ~= "" and path or nil
end

---@internal
--- The files the plans change, each once, with the matches that lie in it.
---@param plans table[]
---@param items RP_Match[]
---@param places table<integer, table>
---@return RP_LspFile[]
local function files_of(plans, items, places)
  local files, by_key = {}, {}
  for _, plan in ipairs(plans) do
    for _, file in ipairs(plan.files) do
      local known = by_key[file.key]
      if not known and file.bufnr then
        known = {
          key = file.key,
          path = vim.api.nvim_buf_get_name(file.bufnr),
          bufnr = file.bufnr,
          spots = 0,
          matches = {},
          edits = plan.by_file[file.key],
          encoding = plan.encoding,
          unfit = overlap(plan.by_file[file.key]),
        }
        by_key[file.key] = known
        files[#files + 1] = known
        known.spots = #known.edits
      elseif known then
        -- two servers know the file: the edits of the second one are the same, or nobody can say what comes out
        plan.skip[file.key] = true
        known.unfit = known.unfit
          or known.encoding ~= plan.encoding
          or not same_edits(known.edits, plan.by_file[file.key])
      end
      if known then
        known.unfit = known.unfit or file.unfit
        known.confirm = known.confirm or file.confirm
      end
    end
  end

  -- What is there already and is renamed, deleted or emptied by the server is a file of the rename, too.
  for _, plan in ipairs(plans) do
    for _, operation in ipairs(plan.operations) do
      local change = operation.change
      local overwrite = part(change.options).overwrite == true
      operation.keys, operation.files = {}, {}
      local names = OPERATION_NAMES[change.kind] or {} -- Neovim raises for any other kind
      for _, name in ipairs(names) do
        operation.unfit = operation.unfit or not file_path(change[name])
      end
      if operation.unfit then
        -- only the operation is left out: edits in the same file are a matter of their own
        local shown = change[names[1]]
        operation.path = file_path(shown)
          or (type(shown) == "string" and shown)
          or tostring(change.kind)
        names = {}
      end
      for _, name in ipairs(names) do
        local path = file_path(change[name]) --[[@as string]]
        local stat = (vim.uv or vim.loop).fs_stat(path)
        local key = require("replacer.util.file_key").of(path) or path
        operation.keys[#operation.keys + 1] = key
        operation.path = operation.path or path
        if change.kind == "create" and not overwrite then
          operation.creates = path
          operation.moot = stat ~= nil -- Neovim would empty the file
        end
        if stat and name == "newUri" and not overwrite then
          operation.skipped = true -- unless it has made way by then; `rename_files` looks again
        end
        local lost = change.kind == "delete" or (name ~= "oldUri" and overwrite)
        if stat and (lost or name == "oldUri") then
          local known = by_key[key]
          if not known then
            local is_file = stat ~= nil and stat.type == "file"
            known = {
              key = key,
              path = path,
              bufnr = is_file and vim.fn.bufadd(path) or -1,
              spots = 0,
              matches = {},
              edits = {},
              encoding = plan.encoding,
            }
            known.unfit = lost and not is_file -- a folder is in no checkpoint
            by_key[key] = known
            files[#files + 1] = known
          end
          known.operations = known.operations or {}
          table.insert(known.operations, operation)
          table.insert(operation.files, known)
          known.lost = known.lost or lost
        end
      end
    end
  end
  for i, it in ipairs(items) do
    local file = places[i] and by_key[places[i].key]
    if file then
      file.path = it.path
      file.matches[#file.matches + 1] = it
    end
  end
  return files
end

---@internal
--- Whether the file `file` holds the text the server's edit was made for. Loads it.
---@param file table
---@param ticks table<integer, integer>  # what the buffers held when the server was asked
---@param new_text string
---@param olds table<string, boolean>
---@return boolean
local function fits(file, ticks, new_text, olds)
  local bufnr = file.bufnr
  if file.unfit or (file.spots > 0 and not vim.api.nvim_buf_is_valid(bufnr)) then
    return false
  end
  if vim.api.nvim_buf_is_valid(bufnr) and vim.api.nvim_buf_is_loaded(bufnr) then
    -- one that is older than its file must not be written
    require("replacer.apply").refresh_from_disk(bufnr)
    if
      not vim.api.nvim_buf_is_valid(bufnr)
      or (ticks[bufnr] and vim.api.nvim_buf_get_changedtick(bufnr) ~= ticks[bufnr])
      or (file.lost and vim.bo[bufnr].modified)
    then
      return false
    end
  end
  if file.spots == 0 then
    return true
  end
  -- a new file with a match may never have been written, any other one has to be there
  if #file.matches == 0 and not (vim.uv or vim.loop).fs_stat(file.path) then
    return false
  end
  pcall(vim.fn.bufload, bufnr)
  return vim.api.nvim_buf_is_loaded(bufnr)
    and over_old_name(bufnr, file.edits, file.encoding, new_text, olds)
end

---@internal
--- Take the files `refused` names out of the edit of `plan`, with what the server does to them as files.
---@param plan table
---@param refused table<string, boolean>
---@return RP_LspOperation[] operated  # the operations that are still in it
local function leave_out(plan, refused)
  local kept, operated = {}, {}
  for i, change in ipairs(plan.edit and plan.edit.documentChanges or {}) do
    local file, operation = plan.files[i], plan.operations[i - #plan.files]
    if file then
      if not refused[file.key] and not plan.skip[file.key] then
        kept[#kept + 1] = change
      end
    else
      local out = operation.unfit
        or operation.moot
        or (operation.confirm and not operation.allowed)
        -- there by now: Neovim would empty it
        or (operation.creates and (vim.uv or vim.loop).fs_stat(operation.creates) ~= nil)
      for _, key in ipairs(operation.keys) do
        for other in pairs(refused) do
          out = out or key == other or vim.startswith(other, key .. "/") -- in a folder
        end
      end
      if not out then
        kept[#kept + 1] = change
        operated[#operated + 1] = operation
      end
    end
  end
  if plan.edit then
    plan.edit.documentChanges = kept
  end
  return operated
end

---@internal
--- Whether somebody else writes the files with this name (`BufWriteCmd`).
---@param bufnr integer
---@param name string
---@return boolean
local function written_by_others(bufnr, name)
  name = name:gsub("\\", "/")
  -- a pattern with a folder in it may also be meant from the current one. `:file` leaves the whole path, which no such
  -- pattern met in 0.12.6; asked all the same, as the text of the user would be written
  local short = vim.fn.fnamemodify(name, ":."):gsub("\\", "/")
  local case = vim.o.fileignorecase and "\\c" or "\\C"
  for _, autocmd in ipairs(vim.api.nvim_get_autocmds({ event = "BufWriteCmd" })) do
    if autocmd.buflocal then
      if autocmd.buffer == bufnr then
        return true
      end
    else
      local in_folder = autocmd.pattern:find("/", 1, true)
      for _, subject in ipairs(in_folder and { name, short } or { vim.fs.basename(name) }) do
        local ok, at = pcall(vim.fn.match, subject, case .. vim.fn.glob2regpat(autocmd.pattern))
        if not ok or at >= 0 then
          return true
        end
      end
    end
  end
  return false
end

---@internal
--- Whether `:write` refuses the buffer already (E13): an earlier rename left that so, or the buffer was never read from
--- this file, or not in full. `changed_outside` hears nothing about such a buffer, and `own_file` would lift the refusal.
--- Only `:file` tells.
---@param bufnr integer
---@return boolean
local function already_refused(bufnr)
  if not (vim.uv or vim.loop).fs_stat(vim.api.nvim_buf_get_name(bufnr)) then
    return false -- there is nothing to write over
  end
  local told = vim.api.nvim_buf_call(bufnr, function()
    return vim.api.nvim_exec2("file!", { output = true }).output
  end)
  told = told:match('.*"(.*)$') or told -- the name in front may hold anything
  for _, flag in ipairs({ "[Not edited]", "[New]", "[Read errors]" }) do
    if told:find(flag, 1, true) or told:find(vim.fn.gettext(flag), 1, true) then
      return true
    end
  end
  return false
end

---@internal
--- Whether another program has changed the file since the buffer read it. Asked before the file is renamed: `own_file`
--- makes Neovim forget it. An unchanged buffer with 'autoread' is read again instead, as it would be anyway.
---@param bufnr integer
---@return boolean
local function changed_outside(bufnr)
  local ignored, changed = vim.o.eventignore, false
  vim.o.eventignore = ""
  local id = vim.api.nvim_create_autocmd("FileChangedShell", {
    buffer = bufnr,
    callback = function()
      local reason = vim.v.fcs_reason
      changed = changed or reason == "conflict" or reason == "changed"
      vim.v.fcs_choice = "" -- nothing is read and nothing asked
    end,
  })
  pcall(function()
    vim.cmd("silent! checktime " .. bufnr)
  end)
  pcall(vim.api.nvim_del_autocmd, id)
  vim.o.eventignore = ignored
  return changed
end

---@internal
--- After `:file`, `:write` takes the file under the new name for a foreign one (E13), for good. Neovim forgets that once
--- the buffer counts as written; here by a command that writes nothing. The text, its undo and 'modified' stay, and a
--- change another program makes to the file is still noticed.
---@param bufnr integer
local function own_file(bufnr)
  if written_by_others(bufnr, vim.api.nvim_buf_get_name(bufnr)) then
    return
  end
  local id =
    vim.api.nvim_create_autocmd("BufWriteCmd", { buffer = bufnr, callback = function() end })
  local ignored, readonly = vim.o.eventignore, vim.bo[bufnr].readonly
  vim.o.eventignore = "all"
  vim.bo[bufnr].buftype = "acwrite" -- never to the disk, also where the command is not run (in an autocommand)
  vim.o.eventignore = ""
  pcall(vim.api.nvim_buf_call, bufnr, function()
    vim.cmd("silent! write!")
  end)
  vim.o.eventignore = "all"
  vim.bo[bufnr].buftype = ""
  vim.o.eventignore = ignored
  vim.bo[bufnr].readonly = readonly
  pcall(vim.api.nvim_del_autocmd, id)
end

---@internal
--- Give the loaded buffer `bufnr` the name `new`. Its text stays as it is: changes that are not written are still not.
---@param bufnr integer
---@param new string
---@param refuse boolean  # `:write` shall go on refusing: it would write over what the buffer does not know
---@return boolean
local function name_buffer(bufnr, new, refuse)
  local old = vim.api.nvim_buf_get_name(bufnr)
  local known = {}
  for _, other in ipairs(vim.api.nvim_list_bufs()) do
    known[other] = true
  end
  -- a server knows the file by its name: it is closed there and opened again
  local clients = {}
  for _, client in ipairs(list_clients(bufnr)) do
    if client.id and pcall(vim.lsp.buf_detach_client, bufnr, client.id) then
      clients[#clients + 1] = client.id
    end
  end
  pcall(vim.api.nvim_buf_call, bufnr, function()
    -- no `magic`: a `$NAME`, `%` or `#` is a part of the name
    vim.api.nvim_cmd({
      cmd = "file",
      args = { new },
      magic = { file = false, bar = false },
      mods = { keepalt = true, silent = true },
    }, {})
  end)
  local ok = vim.api.nvim_buf_get_name(bufnr) ~= old -- also when an autocommand of somebody raised after that
  if ok and not refuse then
    own_file(bufnr)
  end
  for _, id in ipairs(clients) do
    pcall(vim.lsp.buf_attach_client, bufnr, id)
  end
  for _, other in ipairs(vim.api.nvim_list_bufs()) do
    if not known[other] and vim.api.nvim_buf_get_name(other) == old then
      pcall(vim.api.nvim_buf_delete, other, { force = true }) -- `:file` leaves one with the old name
    end
  end
  return ok
end

---@internal
--- Rename a file or a folder, with the buffers in it. Neovim's own (`vim.lsp.util.rename`) is not used: on Windows it
--- does not find the buffers (0.12.6), so that the edits would end up under the old name, and elsewhere it writes every
--- one of them, also with changes of the user.
---@param operation RP_LspOperation
---@param moved table<integer, string|false>  # gets the new path of each buffer, false where it could not be given
---@return boolean done  # false: left out, which is said; raises when the file system refuses
local function rename_files(operation, moved)
  local uv = vim.uv or vim.loop
  local options = part(operation.change.options)
  local new = file_path(operation.change.newUri):gsub("(.)[/\\]+$", "%1")
  local old = uv.fs_realpath(file_path(operation.change.oldUri))
  local function skip(why)
    notify.error(why .. ", it is not renamed")
    return false
  end
  if not old then
    return skip(tostring(operation.path) .. " is not there")
  end
  local overwrite = options.overwrite == true and options.ignoreIfExists ~= true
  if uv.fs_lstat(new) and not overwrite then
    return skip(new .. " is there already: " .. tostring(operation.path))
  end
  local target, source = uv.fs_lstat(new), uv.fs_lstat(old)
  if target and source and (target.type == "directory") ~= (source.type == "directory") then
    return skip(new .. " is not of the same kind as " .. tostring(operation.path))
  end

  local windows = vim.fn.has("win32") == 1
  local function key_of(path)
    local key = require("replacer.util.file_key").of(path)
    if not key then -- on a share: the spelling has to do
      key = vim.fs.normalize(path, { expand_env = false })
      key = windows and key:lower() or key
    end
    return key
  end
  local old_key, new_key = key_of(old), key_of(new)
  local old_spelled = key_of(file_path(operation.change.oldUri):gsub("(.)[/\\]+$", "%1") .. "") -- not resolved on a share
  local moves, in_the_way = {}, {}
  for _, bufnr in ipairs(vim.api.nvim_list_bufs()) do
    local name = vim.api.nvim_buf_get_name(bufnr)
    if name ~= "" and vim.bo[bufnr].buftype == "" then
      local key = key_of(name)
      local loaded = vim.api.nvim_buf_is_loaded(bufnr)
      local root = (key == old_key or vim.startswith(key, old_key .. "/")) and old_key
        or (key == old_spelled or vim.startswith(key, old_spelled .. "/")) and old_spelled
      if root then
        if loaded then
          -- what follows the renamed folder: as the file is called, and not by the links in the name of the buffer
          local real, rest = uv.fs_realpath(name), key:sub(#root + 1)
          if real and vim.startswith(real, old) then
            rest = real:sub(#old + 1)
          end
          if windows then
            rest = rest:gsub("\\", "/")
          end
          moves[#moves + 1] = { bufnr = bufnr, new = new .. rest }
        end
      elseif key == new_key or vim.startswith(key, new_key .. "/") then
        if loaded and (not overwrite or vim.bo[bufnr].modified) then
          return skip(name .. " is open and has no file yet or unsaved changes")
        end
        in_the_way[#in_the_way + 1] = bufnr
      end
    end
  end

  for _, move in ipairs(moves) do
    move.refused = already_refused(move.bufnr)
    move.foreign = not move.refused and changed_outside(move.bufnr)
  end

  vim.fn.mkdir(vim.fs.dirname(new), "p")
  local old_undo = vim.fn.undofile(old)
  assert(uv.fs_rename(old, new))
  if old_undo ~= "" and uv.fs_stat(old_undo) then
    local new_undo = vim.fn.undofile(new)
    pcall(vim.fn.mkdir, vim.fs.dirname(new_undo), "p")
    uv.fs_rename(old_undo, new_undo)
  end

  for _, bufnr in ipairs(in_the_way) do
    pcall(vim.api.nvim_buf_delete, bufnr, {})
  end
  for _, move in ipairs(moves) do
    local refuse = move.foreign or move.refused
    moved[move.bufnr] = name_buffer(move.bufnr, move.new, refuse) and move.new or false
    if refuse then
      notify.warn(
        move.new
          .. (move.foreign and " was changed by another program, :write refuses it" or " is still refused by :write")
          .. ": :edit! reads it, :write! writes over it"
      )
    end
  end
  return true
end

---@class RP_LspOperation
---@field change { kind: string }
---@field path string|nil     # the file it is about, or what the server calls it
---@field unfit boolean|nil   # it cannot be done
---@field moot boolean|nil    # it would do nothing, or harm only
---@field confirm boolean     # the server wants the user to be asked
---@field allowed boolean|nil # and that is settled: without it, one to be confirmed is left out
---@field keys string[]
---@field files RP_LspFile[]  # those that are there already
---@field done boolean|nil    # a rename that was carried out

--- What a server wants to change. Nothing has been changed yet.
---@class RP_LspJob
---@field files RP_LspFile[]
---@field operations RP_LspOperation[]
---@field unreadable RP_Match[] # a server answered for these, but not with an edit: they are replaced as text
---@field opened fun(): fun() # call it now to get what closes the buffers opened for the job so far
---@field finish fun(refused: table<string, boolean>, applied?: fun(broken: boolean, operated: { path: string }[])): RP_Match[], RP_Match[], RP_Match[]

---@internal
--- Notes which buffers there are. The function it returns, called later, notes those that came since, and returns what
--- closes them again: a rename the user did not want leaves none behind.
---@return fun(): fun()
local function opened_since()
  local before = {}
  for _, bufnr in ipairs(vim.api.nvim_list_bufs()) do
    before[bufnr] = vim.api.nvim_buf_is_loaded(bufnr) and "loaded" or "known"
  end
  return function()
    local new = {}
    for _, bufnr in ipairs(vim.api.nvim_list_bufs()) do
      if before[bufnr] ~= "loaded" and (not before[bufnr] or vim.api.nvim_buf_is_loaded(bufnr)) then
        new[#new + 1] = bufnr
      end
    end
    return function()
      for _, bufnr in ipairs(new) do
        if
          vim.api.nvim_buf_is_valid(bufnr)
          and vim.bo[bufnr].buftype == ""
          and vim.api.nvim_buf_get_name(bufnr) ~= ""
          and not vim.bo[bufnr].modified
          and #vim.fn.win_findbuf(bufnr) == 0
          and (before[bufnr] or not vim.bo[bufnr].buflisted)
        then
          pcall(vim.api.nvim_buf_delete, bufnr, { unload = before[bufnr] ~= nil })
        end
      end
    end
  end
end

local track_ns = vim.api.nvim_create_namespace("replacer.lsp_rename")

--- Ask the servers for the rename of every item in `items`, blocking (vim.wait) until
--- every server answered or `timeout_ms` elapses. The answers are collected
--- first and applied together: applying each one as it arrives would run the
--- second edit of a symbol on text the first already changed. An answer after
--- the timeout is ignored, its item is a fallback (never applied twice).
---
--- Nothing is changed here: that is what `finish` of the result does, which leaves out the files whose keys are in
--- `refused`, tells `applied` once the edit is in the buffers, and returns three lists, `lsp_renamed`, `fallback` and
--- `held`. `fallback` is what may be replaced as text: nothing of the server reached it, and its position is the one after the
--- rename. An item the server's edit may have changed, or whose answer names no file it can be found in, is in neither
--- list but in `held`: a text replace over it could rename it a second time. One in a refused file
--- is in none of the three: that file is not touched, by the server or as text.
---@param items RP_Match[]
---@param new_text string
---@param timeout_ms integer|nil
---@return RP_LspJob
---@see replacer.apply.apply_matches
function M.prepare(items, new_text, timeout_ms)
  ---@type RP_Match[], RP_Match[], RP_Match[]
  local lsp_renamed, fallback, held = {}, {}, {}
  local opened = opened_since()
  items = vim.tbl_filter(function(it)
    if renamed_before(it) then
      held[#held + 1] = it
      return false
    end
    return true
  end, items)

  -- What the server is asked about, and what its answer is for: a buffer that is another one by then is left alone.
  local buffers, ticks, olds = {}, {}, {}
  items = vim.tbl_filter(function(it)
    if M.looks_like_identifier(it.old) and M.looks_like_identifier(new_text) then
      local bufnr = open(it)
      if bufnr and not in_place(it, bufnr) then
        fallback[#fallback + 1] = it -- the text replace leaves it alone and says so
        return false
      end
      buffers[it] = bufnr
      olds[it.old:lower()] = true
    end
    return true
  end, items)
  for _, bufnr in ipairs(vim.api.nvim_list_bufs()) do
    if vim.api.nvim_buf_is_loaded(bufnr) then
      ticks[bufnr] = vim.api.nvim_buf_get_changedtick(bufnr)
    end
  end

  local pending, closed = #items, false
  local found = {}
  for i, it in ipairs(items) do
    request_edit(it, buffers[it], new_text, function(answer)
      if not closed then
        found[i] = answer
        pending = pending - 1
      end
    end)
  end
  if pending > 0 then
    pcall(vim.wait, timeout_ms or 2000, function()
      return pending <= 0
    end, 10)
  end
  closed = true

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

  if #order == 0 then
    return {
      files = {},
      operations = {},
      unreadable = {},
      opened = opened,
      finish = function()
        return lsp_renamed, vim.list_extend(fallback, items), held
      end,
    }
  end

  local plans, unreadable = {}, {}
  for _, client in ipairs(order) do
    local ok, edit, by_file, files, operations = pcall(merge_edits, groups[client])
    plans[#plans + 1] = {
      client = client,
      edit = ok and edit or nil,
      by_file = ok and by_file or {},
      files = ok and files or {},
      operations = ok and operations or {},
      skip = {},
      encoding = client.offset_encoding or "utf-16",
      changes = ok and (#edit.documentChanges > 0),
    }
    for i, it in ipairs(items) do
      if not ok and found[i] and found[i].client == client then
        unreadable[#unreadable + 1] = it
      end
    end
  end

  -- where every match stands
  local places, keys = {}, {}
  for i, it in ipairs(items) do
    local ok, bufnr = pcall(vim.fn.bufadd, it.path)
    if ok and bufnr > 0 and vim.api.nvim_buf_is_loaded(bufnr) then
      keys[bufnr] = keys[bufnr] or file_key(bufnr)
      local key = keys[bufnr]
      local line = vim.api.nvim_buf_get_lines(bufnr, it.lnum - 1, it.lnum, false)[1] or ""
      local place = { bufnr = bufnr, key = key }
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
      places[i] = place
    end
  end

  local files, operations = files_of(plans, items, places), {}
  for _, plan in ipairs(plans) do
    vim.list_extend(operations, plan.operations)
  end
  for _, file in ipairs(files) do
    file.fits = function()
      local fit = fits(file, ticks, new_text, olds)
      -- from here on for the ones just loaded, too: the user may be asked before the edit is applied
      if fit and vim.api.nvim_buf_is_valid(file.bufnr) then
        ticks[file.bufnr] = ticks[file.bufnr] or vim.api.nvim_buf_get_changedtick(file.bufnr)
      end
      return fit
    end
  end

  local function finish(refused, applied)
    local todo, of_change = {}, {}
    for _, plan in ipairs(plans) do
      vim.list_extend(todo, leave_out(plan, refused))
    end
    for _, operation in ipairs(todo) do
      of_change[operation.change] = operation
    end

    -- what the edit moves is found again by a mark
    for i, it in ipairs(items) do
      local p = places[i]
      if p and vim.api.nvim_buf_is_valid(p.bufnr) then
        p.tick = vim.api.nvim_buf_get_changedtick(p.bufnr)
        if p.known and not p.met then
          local ok, mark =
            pcall(vim.api.nvim_buf_set_extmark, p.bufnr, track_ns, it.lnum - 1, it.col0, {})
          p.mark = ok and mark or nil
        end
      end
    end

    local moved = {}
    ---@param changes table[]
    ---@param encoding string
    local function carry_out(changes, encoding)
      for _, change in ipairs(changes) do
        if change.kind == "rename" then
          local operation = of_change[change]
          operation.done = rename_files(operation, moved)
        else
          vim.lsp.util.apply_workspace_edit({ documentChanges = { change } }, encoding)
        end
      end
    end
    local broken = false -- an edit that raised on the way: what it reached is not known
    for _, plan in ipairs(plans) do
      if plan.changes then
        local ok = pcall(carry_out, plan.edit.documentChanges, plan.encoding)
        broken = broken or not ok
      end
    end

    local operated = {}
    for _, operation in ipairs(todo) do
      local done = operation.done
      if operation.change.kind ~= "rename" then
        done = not operation.skipped
      end
      if operation.path and done then
        operated[#operated + 1] = { path = operation.path }
        for _, touched in ipairs(operation.files) do
          touched.operated = true
        end
      end
    end
    for _, file in ipairs(files) do
      file.now, file.stuck = moved[file.bufnr] or nil, moved[file.bufnr] == false
    end

    if applied and #files + #operated > 0 then
      applied(broken, operated)
    end

    -- files an answer was about without naming them: every match in them is in doubt
    local doubtful = {}
    for i = 1, #items do
      local p = places[i]
      if p and not p.known and not refused[p.key] then
        local changed = not vim.api.nvim_buf_is_valid(p.bufnr)
          or vim.api.nvim_buf_get_changedtick(p.bufnr) ~= p.tick
        doubtful[p.key] = doubtful[p.key] or p.answered or changed
      end
    end

    for i, it in ipairs(items) do
      local p = places[i]
      if p and moved[p.bufnr] then
        it = vim.tbl_extend("force", it, { path = moved[p.bufnr] })
      end
      if not p then
        fallback[#fallback + 1] = it
      elseif refused[p.key] then -- luacheck: ignore 542
        -- left as it is; who refused it says so
      elseif p.met == "renamed" and not broken then
        lsp_renamed[#lsp_renamed + 1] = it
      elseif p.met or doubtful[p.key] or (broken and (p.known or p.answered)) then
        held[#held + 1] = it
      elseif not p.known then
        fallback[#fallback + 1] = it
      else
        -- the server changed the file around it: it may have moved
        local ok, pos =
          pcall(vim.api.nvim_buf_get_extmark_by_id, p.bufnr, track_ns, p.mark or 0, {})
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
    return lsp_renamed, fallback, held
  end

  return {
    files = files,
    operations = operations,
    unreadable = unreadable,
    opened = opened,
    finish = finish,
  }
end

--- `prepare` and `finish` in one, for a caller that asks nobody: files the answer does not fit are left out, and so is
--- what the server wants confirmed.
---@param items RP_Match[]
---@param new_text string
---@param timeout_ms integer|nil
---@return RP_Match[] lsp_renamed, RP_Match[] fallback, RP_Match[] held  # `held` with those in a file left out
function M.try_rename_batch(items, new_text, timeout_ms)
  local job = M.prepare(items, new_text, timeout_ms)
  local refused, left_out = {}, {}
  for _, file in ipairs(job.files) do
    if file.confirm or not file.fits() then
      refused[file.key] = true
      vim.list_extend(left_out, file.matches)
    end
  end
  local lsp_renamed, fallback, held = job.finish(refused)
  return lsp_renamed, fallback, vim.list_extend(held, left_out)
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
