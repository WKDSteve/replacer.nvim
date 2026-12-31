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
  local before = line:sub(1, col0)
  local unit = encoding == "utf-32" and "utf-32" or "utf-16"
  local ok, column = pcall(vim.str_utfindex, before, unit)
  if ok then
    return column
  end
  -- Up to 0.10 the second argument was the byte index, and both counts came back.
  ---@diagnostic disable-next-line: missing-parameter
  local ok_old, utf32, utf16 = pcall(vim.str_utfindex, before)
  if not ok_old then
    return col0
  end
  return unit == "utf-32" and utf32 or utf16
end

---@internal
--- Ask the server for the edit that renames `match`; nothing is applied here.
--- Always calls `on_edit` exactly once, with nil for "fall back to plain text".
---@param match RP_Match
---@param new_text string
---@param on_edit fun(found: { edit: table, client: table }|nil)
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
--- One workspace edit out of the answers of one server. Every answer was
--- computed on the same, unchanged text, so two matches of one symbol bring the
--- same edits twice; each is kept once, however the answers spell the file.
---@param found { edit: table }[]
---@return table edit
---@return table<string, table[]> by_file  # `file_key` -> the text edits of that file
---@return { key: string, bufnr: integer|nil }[] files  # one for each of the first entries of `edit`
local function merge_edits(found)
  local seen, keys, buffers = {}, {}, {}
  local by_file, files, operations = {}, {}, {}

  local function add(uri, edits)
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
      files[#files + 1] = { key = key, uri = uri, bufnr = buffers[key] }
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
    for _, change in ipairs(f.edit.documentChanges or {}) do
      if change.kind then -- a file operation
        local id = vim.inspect(change)
        if not seen[id] then
          seen[id] = true
          operations[#operations + 1] = change
        end
      else
        add(change.textDocument.uri, change.edits)
      end
    end
    if not f.edit.documentChanges then
      for uri, edits in pairs(f.edit.changes or {}) do
        add(uri, edits)
      end
    end
  end

  local changes = {}
  for _, file in ipairs(files) do
    -- version 0: "not versioned"; Neovim compares it as a number
    changes[#changes + 1] =
      { textDocument = { uri = file.uri, version = 0 }, edits = vim.deepcopy(by_file[file.key]) }
  end
  return { documentChanges = vim.list_extend(changes, operations) }, by_file, files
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
        }
        by_key[file.key] = known
        files[#files + 1] = known
      end
      if known then
        known.spots = known.spots + #plan.by_file[file.key]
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
--- Take the files `refused` names out of the edit of `plan`.
---@param plan table
---@param refused table<string, boolean>
---@return nil
local function leave_out(plan, refused)
  local kept = {}
  for i, change in ipairs(plan.edit and plan.edit.documentChanges or {}) do
    local file = plan.files[i]
    if not (file and refused[file.key]) then
      kept[#kept + 1] = change
    end
  end
  if plan.edit then
    plan.edit.documentChanges = kept
  end
end

---@class RP_LspAround
---@field before fun(files: RP_LspFile[], new_text: string): table<string, boolean> # the keys of the files to leave out
---@field after fun(files: RP_LspFile[], broken: boolean) # once the edit is in the buffers

local track_ns = vim.api.nvim_create_namespace("replacer.lsp_rename")

--- Attempt LSP rename for every item in `items`, blocking (vim.wait) until
--- every server answered or `timeout_ms` elapses. The answers are collected
--- first and applied together: applying each one as it arrives would run the
--- second edit of a symbol on text the first already changed. An answer after
--- the timeout is ignored, its item is a fallback (never applied twice).
---
--- `fallback` is what may be replaced as text: nothing of the server reached it, and its position is the one after the
--- rename. An item the server's edit may have changed, or whose answer names no file it can be found in, is in neither
--- list but in `held`: a text replace over it could rename it a second time. One in a file that `around.before` refuses
--- is in none of the three: that file is not touched, by the server or as text.
---@param items RP_Match[]
---@param new_text string
---@param timeout_ms integer|nil
---@param around RP_LspAround|nil  # asked before the server's edit is applied, told after it
---@return RP_Match[] lsp_renamed, RP_Match[] fallback, RP_Match[] held
---@see replacer.apply.apply_matches
function M.try_rename_batch(items, new_text, timeout_ms, around)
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
  local found = {}
  for i, it in ipairs(items) do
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
    return lsp_renamed, vim.list_extend(fallback, items), held
  end

  local plans = {}
  for _, client in ipairs(order) do
    local ok, edit, by_file, files = pcall(merge_edits, groups[client])
    plans[#plans + 1] = {
      client = client,
      edit = ok and edit or nil,
      by_file = ok and by_file or {},
      files = ok and files or {},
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

  local files, refused = files_of(plans, items, places), {}
  if around and #files > 0 then
    refused = around.before(files, new_text)
    for _, plan in ipairs(plans) do
      leave_out(plan, refused)
    end
  end

  local broken = false -- an edit that raised on the way: what it reached is not known
  for _, plan in ipairs(plans) do
    if plan.changes then
      local ok = pcall(vim.lsp.util.apply_workspace_edit, plan.edit, plan.encoding)
      broken = broken or not ok
    end
  end

  if around and #files > 0 then
    around.after(
      vim.tbl_filter(function(file)
        return not refused[file.key]
      end, files),
      broken
    )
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
    if not p then
      fallback[#fallback + 1] = it
    elseif refused[p.key] then -- luacheck: ignore 542
      -- left as it is, `around` has said so
    elseif p.met == "renamed" and not broken then
      lsp_renamed[#lsp_renamed + 1] = it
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
  return lsp_renamed, fallback, held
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
