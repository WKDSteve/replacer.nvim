---@module 'replacer.lsp_rename'
--- Soft LSP integration (--lsp): when a match's old/new text both look like
--- plain identifiers and its buffer has an attached LSP client that
--- supports rename, offer an LSP-driven rename (a proper workspace-wide
--- symbol rename) instead of a plain text edit for that one match --
--- falling back to plain text replace otherwise (ineligible text shape, no
--- client, or the request failed/timed out). Never a hard requirement:
--- every fallback path is silent and safe.
---
--- Nothing is changed here behind the back of the normal apply: `plan` asks
--- the server and says which files its rename reaches, `replacer.apply` then
--- takes those files the way it takes every other one (safe_mode, hooks,
--- writing, checkpoint) and calls `apply_file` for the edits themselves.
---
--- Position-based (uses the match's own lnum/col0 via textDocument/rename
--- directly), not cursor-based (unlike vim.lsp.buf.rename()) -- so this
--- never moves the user's cursor or window, which matters since it can run
--- from inside a picker callback.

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
--- The text of the match stands where it was found. Another word at its place (a line added above) is not what the
--- server is to rename.
---@param match RP_Match
---@param line string
---@return boolean
local function in_place(match, line)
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
--- Ask the server for the edit that renames `match`; nothing is applied here.
--- Always calls `on_edit` exactly once, with nil for "fall back to plain text".
---@param match RP_Match
---@param new_text string
---@param on_edit fun(found: { edit: table, client: table, bufnr: integer, tick: integer }|nil)
---@return nil
local function request_edit(match, new_text, on_edit)
  if not M.looks_like_identifier(match.old) or not M.looks_like_identifier(new_text) then
    return on_edit(nil)
  end

  local ok_add, bufnr = pcall(vim.fn.bufadd, match.path)
  if not ok_add or not bufnr or bufnr == 0 then
    return on_edit(nil)
  end
  require("replacer.apply").refresh_from_disk(bufnr)
  pcall(vim.fn.bufload, bufnr)
  if not vim.api.nvim_buf_is_loaded(bufnr) then
    return on_edit(nil)
  end

  local client = rename_capable_client(bufnr)
  local line = vim.api.nvim_buf_get_lines(bufnr, match.lnum - 1, match.lnum, false)[1] or ""
  if not client or not in_place(match, line) or not is_whole_identifier(match, line) then
    return on_edit(nil)
  end

  local uri = require("lib.nvim.uri").from_buf(bufnr)
  local character = server_column(line, match.col0, client.offset_encoding or "utf-16")
  local params = {
    textDocument = { uri = uri },
    position = { line = match.lnum - 1, character = character },
    newName = new_text,
  }

  local tick = vim.api.nvim_buf_get_changedtick(bufnr)

  -- Dot-call form (client.request(client, ...)), not client:request(...):
  -- works across every Neovim LSP client API generation, unlike the
  -- method-call sugar which only exists on newer client objects.
  local ok_req = client.request(client, "textDocument/rename", params, function(err, result)
    if err or type(result) ~= "table" then
      return on_edit(nil)
    end
    on_edit({ edit = result, client = client, bufnr = bufnr, tick = tick })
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
--- The edits of every file out of the answers of one server. Every answer was
--- computed on the same, unchanged text, so two matches of one symbol bring the
--- same edits twice; each is kept once, however the answers spell the file.
---@param found { edit: table }[]
---@return { key: string, bufnr: integer, uri: string, edits: table[], ids: table<string, true> }[] files
---@return string|nil why_not  # why nothing of it may be applied
local function merge_edits(found)
  local by_uri, by_key, files = {}, {}, {}
  local why_not

  local function add(uri, edits, version)
    if #edits == 0 then
      return
    end
    local file = by_uri[uri]
    if not file then
      local bufnr = require("lib.nvim.uri").to_buf(uri)
      local key = file_key(bufnr)
      file = by_key[key]
      if not file then
        file = { key = key, bufnr = bufnr, uri = uri, edits = {}, ids = {} }
        by_key[key] = file
        files[#files + 1] = file
      end
      by_uri[uri] = file
    end
    local versions = vim.lsp.util.buf_versions
    if type(version) == "number" and version > 0 and versions then
      if (versions[file.bufnr] or 0) > version then
        why_not = ("%s was changed after the server read it"):format(M.shown(file.bufnr))
      end
    end
    for _, e in ipairs(edits) do
      local from, to = e.range.start, e.range["end"]
      local id = table.concat({ from.line, from.character, to.line, to.character, e.newText }, "|")
      if not file.ids[id] then
        file.ids[id] = true
        table.insert(file.edits, { range = e.range, newText = e.newText })
      end
    end
  end

  for _, f in ipairs(found) do
    for _, annotation in pairs(f.edit.changeAnnotations or {}) do
      if annotation.needsConfirmation then
        why_not = "the server wants its changes confirmed one by one"
      end
    end
    for _, change in ipairs(f.edit.documentChanges or {}) do
      if change.kind then
        why_not =
          "it also creates, renames or deletes files, which :ReplaceUndo could not take back"
      else
        add(change.textDocument.uri, change.edits, change.textDocument.version)
      end
    end
    if not f.edit.documentChanges then
      for uri, edits in pairs(f.edit.changes or {}) do
        add(uri, edits)
      end
    end
  end
  return files, why_not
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

--- The file of a buffer as messages name it.
---@param bufnr integer
---@return string
function M.shown(bufnr)
  return vim.fn.fnamemodify(vim.api.nvim_buf_get_name(bufnr), ":.")
end

---@internal
--- The edits of one file as matches: what the hooks and the checkpoint are told, one per edit.
---@param file { bufnr: integer, edits: table[] }
---@param path string
---@param encoding string
---@return RP_Match[]
local function edits_as_matches(file, path, encoding)
  local matches = {}
  for _, e in ipairs(file.edits) do
    local from, to = e.range.start, e.range["end"]
    local lines = vim.api.nvim_buf_get_lines(file.bufnr, from.line, to.line + 1, false)
    local line = lines[1] or ""
    local col0 = byte_column(line, from.character, encoding)
    if #lines > to.line - from.line then
      lines[#lines] = lines[#lines]:sub(1, byte_column(lines[#lines], to.character, encoding))
    end
    lines[1] = (lines[1] or ""):sub(col0 + 1)
    matches[#matches + 1] = {
      id = 0,
      path = path,
      lnum = from.line + 1,
      col0 = col0,
      old = table.concat(lines, "\n"),
      line = line,
    }
  end
  return matches
end

---@internal
--- Why the rename may not touch this file: nothing to write to, or not the text the server has computed it on.
---@param file { bufnr: integer, edits: table[], matches: RP_Match[] }
---@param new_text string
---@param olds table<string, true>  # the searched names, in lower case
---@return string|nil
local function file_trouble(file, new_text, olds)
  for i, e in ipairs(file.edits) do
    local from, to = e.range.start, e.range["end"]
    for j = i + 1, #file.edits do
      local other = file.edits[j].range
      local function before(a, b)
        return a.line < b.line or (a.line == b.line and a.character < b.character)
      end
      if before(from, other["end"]) and before(other.start, to) then
        return "its edits of %s overlap"
      end
    end
    -- a name in quotes or behind a sigil is the name, too
    local word = file.matches[i].old:gsub("[^%w_]", ""):lower()
    if e.newText == new_text and file.matches[i].old ~= "" and not olds[word] then
      return "%s does not hold the text the server read"
    end
  end
end

---@internal
--- The buffer of a file the server names, loaded and as the file is now.
---@param bufnr integer
---@param chosen boolean  # one of the matches is in it: it may be a new one that was never written
---@return string|nil trouble
local function load_file(bufnr, chosen)
  local name = vim.api.nvim_buf_get_name(bufnr)
  local stat = (vim.uv or vim.loop).fs_stat(name)
  local writable = stat and stat.type == "file" or (not stat and chosen)
  if vim.bo[bufnr].buftype ~= "" or not writable then
    return "%s is no file on disk"
  end
  if vim.api.nvim_buf_is_loaded(bufnr) then
    local tick = vim.api.nvim_buf_get_changedtick(bufnr)
    require("replacer.apply").refresh_from_disk(bufnr)
    if vim.api.nvim_buf_get_changedtick(bufnr) ~= tick then
      return "%s has changed on disk"
    end
    return
  end
  pcall(vim.fn.bufload, bufnr)
  if not vim.api.nvim_buf_is_loaded(bufnr) then
    return "%s cannot be loaded"
  end
end

---@class RP_LspFile
---@field path string
---@field bufnr integer
---@field tick integer            # changedtick the edits were checked at
---@field encoding string
---@field edits table[]           # LSP text edits
---@field ids table<string, true>
---@field matches RP_Match[]      # one per edit
---@field chosen boolean          # one of the matches is in it
---@field unsaved boolean         # the user has unsaved changes in it
---@field changed? boolean        # set by `apply_file`
---@field written? boolean        # set by `replacer.apply`

---@class RP_LspPlan
---@field files table<string, RP_LspFile>  # by path: what the server's rename changes
---@field order RP_LspFile[]               # the same files, sorted by path
---@field renamed RP_Match[]               # what those edits rename
---@field text RP_Match[]                  # to be replaced as text (once the edits of their file are applied)
---@field held RP_Match[]                  # left alone, the server may reach them
---@field refused { why: string, items: RP_Match[] }[]  # left alone, nothing of that rename is applied

--- Ask the server for the rename of every item in `items`, blocking (vim.wait) until
--- every server answered or `timeout_ms` elapses. Changes no file and no text: that is up to
--- `replacer.apply.apply_matches`, which is given `plan.files`. The answers are collected
--- first and merged: applying each one as it arrives would run the
--- second edit of a symbol on text the first already changed. An answer after
--- the timeout is ignored, its item is replaced as text (never both).
---
--- A rename is taken whole or not at all as far as that can be known beforehand: one that does more than edit files on
--- disk, or was computed on another text than the one that is there, is in `refused`. An item the server's edit may
--- reach, or whose answer names no file it can be found in, is in `held`: a text replace over it could rename it a
--- second time.
---@param items RP_Match[]
---@param new_text string
---@param timeout_ms integer|nil
---@return RP_LspPlan
---@see replacer.apply.apply_matches
function M.plan(items, new_text, timeout_ms)
  ---@type RP_LspPlan
  local plan = { files = {}, order = {}, renamed = {}, text = {}, held = {}, refused = {} }
  local asked = vim.tbl_filter(function(it)
    if renamed_before(it) then
      plan.held[#plan.held + 1] = it
      return false
    end
    return true
  end, items)

  local pending, closed = #asked, false
  local found = {}
  for i, it in ipairs(asked) do
    request_edit(it, new_text, function(answer)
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
  for i = 1, #asked do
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
    vim.list_extend(plan.text, asked)
    return plan
  end

  -- where every match stands
  local places, path_of, buf_of, olds = {}, {}, {}, {}
  for i, it in ipairs(asked) do
    olds[it.old:lower()] = true
    local ok, bufnr = pcall(vim.fn.bufadd, it.path)
    if ok and bufnr > 0 and vim.api.nvim_buf_is_loaded(bufnr) then
      local key = file_key(bufnr)
      if not path_of[key] then
        path_of[key], buf_of[key] = it.path, bufnr
      end
      places[i] = { bufnr = bufnr, key = key }
    end
  end

  local by_key = {} -- the files of the renames that are taken
  for _, client in ipairs(order) do
    local encoding = client.offset_encoding or "utf-16"
    local ok, files, why_not = pcall(merge_edits, groups[client])
    if not ok then
      files, why_not = {}, "its answer cannot be read"
    end
    for _, f in ipairs(groups[client]) do
      if vim.api.nvim_buf_get_changedtick(f.bufnr) ~= f.tick then
        why_not = why_not or ("%s was changed while the server was asked"):format(M.shown(f.bufnr))
      end
    end
    for _, file in ipairs(files) do
      if why_not then
        break
      end
      -- the server may call the file by another name than the search: the buffer of the match is the one to change
      local other_buf = file.bufnr
      file.bufnr = buf_of[file.key] or other_buf
      local trouble = load_file(file.bufnr, path_of[file.key] ~= nil)
      if other_buf ~= file.bufnr and vim.bo[other_buf].modified then
        trouble = "%s has unsaved changes in a second buffer"
      end
      if not trouble then
        file.chosen = path_of[file.key] ~= nil
        file.path = path_of[file.key] or vim.api.nvim_buf_get_name(file.bufnr)
        file.encoding = encoding
        file.tick = vim.api.nvim_buf_get_changedtick(file.bufnr)
        file.unsaved = vim.bo[file.bufnr].modified
        local read, matches = pcall(edits_as_matches, file, file.path, encoding)
        file.matches = read and matches or {}
        trouble = not read and "its edits of %s cannot be read"
          or file_trouble(file, new_text, olds)
      end
      local other = by_key[file.key]
      if not trouble and other then
        -- two servers know the file: fine as long as they agree
        if other.encoding ~= encoding or not vim.deep_equal(other.ids, file.ids) then
          trouble = "another server changes %s as well"
        end
      end
      why_not = trouble and trouble:format(M.shown(file.bufnr))
    end

    local refused = why_not and { why = why_not, items = {} }
    if refused then
      plan.refused[#plan.refused + 1] = refused
    end
    for i, it in ipairs(asked) do
      local place = places[i]
      if place then
        local line = vim.api.nvim_buf_get_lines(place.bufnr, it.lnum - 1, it.lnum, false)[1] or ""
        local met, known
        for _, file in ipairs(files) do
          if file.key == place.key then
            known = true
            met = meets(
              file.edits,
              it.lnum - 1,
              server_column(line, it.col0, encoding),
              server_column(line, it.col0 + #it.old, encoding)
            )
          end
        end
        local answered = found[i] and found[i].client == client and (#files > 0 or refused)
        if refused then
          if (met or answered) and not place.fate then
            place.fate = "refused"
            refused.items[#refused.items + 1] = it
          end
        elseif met == "renamed" then
          place.fate = "renamed"
        elseif met or (answered and not known) then
          place.fate = place.fate or "held"
        end
      end
    end
    if not refused then
      for _, file in ipairs(files) do
        if not by_key[file.key] then
          by_key[file.key] = file
          plan.files[file.path] = file
          plan.order[#plan.order + 1] = file
        end
      end
    end
  end

  -- files an answer was about without naming them: every match in them is in doubt
  local doubtful = {}
  for i = 1, #asked do
    local place = places[i]
    if place and place.fate == "held" and not by_key[place.key] then
      doubtful[place.key] = true
    end
  end
  for i, it in ipairs(asked) do
    local place = places[i]
    if not place or (not place.fate and not doubtful[place.key]) then
      plan.text[#plan.text + 1] = it
    elseif place.fate == "renamed" then
      plan.renamed[#plan.renamed + 1] = it
    elseif place.fate ~= "refused" then
      plan.held[#plan.held + 1] = it
    end
  end
  table.sort(plan.order, function(a, b)
    return a.path < b.path
  end)
  -- refused by one server, renamed by another one
  for _, refused in ipairs(plan.refused) do
    refused.items = vim.tbl_filter(function(it)
      return not vim.tbl_contains(plan.renamed, it)
    end, refused.items)
  end
  return plan
end

--- Whether every file still holds the text the edits of `plan` are for; a question may have been open since.
---@param plan RP_LspPlan
---@return string|nil why_not
function M.outdated(plan)
  for _, file in ipairs(plan.order) do
    if not vim.api.nvim_buf_is_loaded(file.bufnr) then
      return ("%s was closed"):format(M.shown(file.bufnr))
    end
    require("replacer.apply").refresh_from_disk(file.bufnr)
    if vim.api.nvim_buf_get_changedtick(file.bufnr) ~= file.tick then
      return ("%s was changed since"):format(M.shown(file.bufnr))
    end
  end
end

--- Apply the edits of the server to the buffer of one file, without writing it. All of them or none.
---@param file RP_LspFile
---@param bufnr integer
---@param list RP_Match[]  # matches of the file to be replaced as text afterwards
---@return RP_Match[]|nil placed  # those of `list` that were in place, where they are now; nil: nothing was changed
---@return string|nil why_not
function M.apply_file(file, bufnr, list)
  local api = vim.api
  if bufnr ~= file.bufnr or api.nvim_buf_get_changedtick(bufnr) ~= file.tick then
    return nil, "it was changed since the server was asked"
  end
  local marks = {}
  for _, it in ipairs(list) do
    local line = api.nvim_buf_get_lines(bufnr, it.lnum - 1, it.lnum, false)[1]
    if line and in_place(it, line) then
      marks[#marks + 1] =
        { it = it, id = api.nvim_buf_set_extmark(bufnr, track_ns, it.lnum - 1, it.col0, {}) }
    end
  end

  local before = api.nvim_buf_get_lines(bufnr, 0, -1, false)
  local ok, err =
    pcall(vim.lsp.util.apply_text_edits, vim.deepcopy(file.edits), bufnr, file.encoding)
  local placed = {}
  if ok then
    file.changed = true
    for _, mark in ipairs(marks) do
      local pos = api.nvim_buf_get_extmark_by_id(bufnr, track_ns, mark.id, {})
      local line = pos[1] and api.nvim_buf_get_lines(bufnr, pos[1], pos[1] + 1, false)[1]
      if line and line:sub(pos[2] + 1, pos[2] + #mark.it.old) == mark.it.old then
        placed[#placed + 1] =
          vim.tbl_extend("force", mark.it, { lnum = pos[1] + 1, col0 = pos[2], line = line })
      end
    end
  elseif api.nvim_buf_get_changedtick(bufnr) ~= file.tick then
    pcall(api.nvim_buf_set_lines, bufnr, 0, -1, false, before)
    vim.bo[bufnr].modified = file.unsaved
  end
  api.nvim_buf_clear_namespace(bufnr, track_ns, 0, -1)
  if not ok then
    return nil, "its edits failed: " .. tostring(err)
  end
  return placed
end

return M
