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
---@param on_edit fun(found: { edit: table, client: table, uri: string, line: integer, character: integer }|nil)
---@return nil
local function request_edit(match, new_text, on_edit)
  if not M.looks_like_identifier(match.old) or not M.looks_like_identifier(new_text) then
    return on_edit(nil)
  end

  local ok_add, bufnr = pcall(vim.fn.bufadd, match.path)
  if not ok_add or not bufnr or bufnr == 0 then
    return on_edit(nil)
  end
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
    on_edit({
      edit = result,
      client = client,
      uri = uri,
      line = match.lnum - 1,
      character = character,
    })
  end, bufnr)

  if not ok_req then
    on_edit(nil)
  end
end

---@internal
--- One workspace edit out of the answers of one server. Every answer was
--- computed on the same, unchanged text, so two matches of one symbol bring the
--- same edits twice; each is kept once.
---@param found { edit: table }[]
---@return table edit
---@return table<string, true> starts  # "uri|line|character" of every text edit
local function merge_edits(found)
  local seen, starts = {}, {}
  local by_uri, uris, operations = {}, {}, {}

  local function add(uri, edits)
    if not by_uri[uri] then
      by_uri[uri] = {}
      uris[#uris + 1] = uri
    end
    for _, e in ipairs(edits) do
      local from, to = e.range.start, e.range["end"]
      local start = table.concat({ uri, from.line, from.character }, "|")
      local id = table.concat({ start, to.line, to.character, e.newText }, "|")
      if not seen[id] then
        seen[id] = true
        starts[start] = true
        table.insert(by_uri[uri], { range = e.range, newText = e.newText })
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
  for _, uri in ipairs(uris) do
    -- version 0: "not versioned"; Neovim compares it as a number
    changes[#changes + 1] = { textDocument = { uri = uri, version = 0 }, edits = by_uri[uri] }
  end
  return { documentChanges = vim.list_extend(changes, operations) }, starts
end

--- Attempt LSP rename for every item in `items`, blocking (vim.wait) until
--- every server answered or `timeout_ms` elapses. The answers are collected
--- first and applied together: applying each one as it arrives would run the
--- second edit of a symbol on text the first already changed. An answer after
--- the timeout is ignored, its item is a fallback (never applied twice).
---@param items RP_Match[]
---@param new_text string
---@param timeout_ms integer|nil
---@return RP_Match[] lsp_renamed, RP_Match[] fallback
---@see replacer.apply.apply_matches
function M.try_rename_batch(items, new_text, timeout_ms)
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

  local renamed_at = {}
  for _, client in ipairs(order) do
    local ok_merge, edit, starts = pcall(merge_edits, groups[client])
    if
      ok_merge
      and pcall(vim.lsp.util.apply_workspace_edit, edit, client.offset_encoding or "utf-16")
    then
      renamed_at = vim.tbl_extend("force", renamed_at, starts)
    end
  end

  ---@type RP_Match[]
  local lsp_renamed, fallback = {}, {}
  for i, it in ipairs(items) do
    local f = found[i]
    if f and renamed_at[table.concat({ f.uri, f.line, f.character }, "|")] then
      lsp_renamed[#lsp_renamed + 1] = it
    else
      fallback[#fallback + 1] = it
    end
  end
  return lsp_renamed, fallback
end

--- Attempt an LSP rename for one match. Calls `on_done(ok)` exactly once: true
--- when the workspace edit was applied, false to signal "fall back to plain
--- text replace" for this match. Blocks like |try_rename_batch|.
---@param match RP_Match
---@param new_text string
---@param on_done fun(ok: boolean)
---@return nil
function M.try_rename(match, new_text, on_done)
  local renamed = M.try_rename_batch({ match }, new_text)
  on_done(#renamed == 1)
end

return M
