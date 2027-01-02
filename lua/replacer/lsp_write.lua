---@module 'replacer.lsp_write'
--- What `--lsp` does with the files a language server renames in, so that they get the same treatment as the files of a
--- text replace: `safe_mode` and the `before_apply` hook are asked first, a checkpoint holds them as they were, and they
--- are written afterwards. The server also names files the search did not look at; they are no exception.
--- When the rename would do more or less than was asked for, the user is asked before anything is changed.

local notify = require("replacer.util.notify")

local M = {}

---@class RP_LspFile
---@field key string        # what tells the file apart, however it is spelled
---@field path string       # as the search spelled it, else the name of its buffer
---@field bufnr integer
---@field spots integer     # how many edits the server makes in it
---@field matches RP_Match[] # those of the search that lie in it, may be empty
---@field unfit boolean|nil  # the server's answer cannot be applied to it
---@field confirm boolean|nil # the server wants the user to be asked about an edit in it
---@field operations RP_LspOperation[]|nil # those of the server that rename, delete or empty it
---@field operated boolean|nil # one of them is done
---@field now string|nil     # its path by now, when the server renamed it
---@field stuck boolean|nil  # renamed, but its buffer still has the old name: writing it would bring the old file back
---@field fits fun(): boolean # loads it; false: it does not hold the text the edit was made for

--- What is shown of a file, or of a file operation (`kind`).
---@class RP_LspNamed
---@field path string
---@field kind string|nil

--- What becomes of the files of a rename. Nothing has been changed yet.
---@class RP_LspReview
---@field refused table<string, boolean> # the keys of the files the server may not change
---@field left_out RP_LspNamed[]
---@field kept RP_LspFile[]
---@field unsaved RP_LspFile[]   # of `kept`: with changes of the user that would be written along
---@field confirm RP_LspNamed[]  # what the server wants the user to be asked about
---@field need string[]          # the keys of `unsaved` and `confirm`

--- One apply of a run with `--lsp`.
---@class RP_LspRun
---@field cfg RP_Config
---@field chosen RP_Match[]
---@field new_text string
---@field write_changes boolean
---@field may_ask boolean          # false: confirmations are switched off, or there is nobody to answer
---@field gate RP_ApplyGate
---@field save fun()               # makes the checkpoint; called right before the first change

---@internal
--- The files as they are shown to the user: the first `most` (five), relative to the current folder.
---@param files RP_LspNamed[]
---@param most integer|nil
---@return string
function M.names(files, most)
  most = most or 5
  local shown, seen, count = {}, {}, 0
  for _, file in ipairs(files) do
    local name = vim.fn.fnamemodify(file.path, ":.")
    if file.kind and file.kind ~= file.path then
      name = file.kind .. " " .. name
    end
    if not seen[name] then
      seen[name] = true
      count = count + 1
      if count <= most then
        shown[count] = name
      end
    end
  end
  return table.concat(shown, ", ") .. (count > most and ", ..." or "")
end

---@internal
---@param cfg RP_Config
---@param key string
---@param files RP_LspNamed[]
---@return nil
local function warn(cfg, key, files)
  if #files > 0 then
    notify.warn(require("replacer.messages").fmt(cfg, key, #files, M.names(files)))
  end
end

---@internal
--- The user has changes in the buffer of `file` that are not written, and the rename would write them.
---@param file RP_LspFile
---@param write_changes boolean
---@return boolean
local function has_own_changes(file, write_changes)
  return write_changes
    and vim.api.nvim_buf_is_valid(file.bufnr)
    and vim.api.nvim_buf_is_loaded(file.bufnr)
    and vim.bo[file.bufnr].modified
end

---@internal
--- As far as that can be known before it is tried.
---@param file RP_LspFile
---@return boolean
local function writable(file)
  return (vim.uv or vim.loop).fs_stat(file.path) == nil or vim.fn.filewritable(file.path) == 1
end

---@internal
--- The operation is left out, by itself or with one of its files.
---@param operation RP_LspOperation
---@param refused table<string, boolean>|nil
---@return boolean
local function is_out(operation, refused)
  for _, file in ipairs(refused and operation.files or {}) do
    if refused[file.key] then
      return true
    end
  end
  return operation.unfit or operation.moot or (operation.confirm and not operation.allowed) or false
end

---@internal
--- Decide about every file and every file operation of the rename. The `before_apply` hook runs here, once per file.
---@param run RP_LspRun
---@param job RP_LspJob
---@param may fun(key: string): boolean  # what needs the user's word has it, or can get it
---@return RP_LspReview
local function review(run, job, may)
  local cfg = run.cfg
  ---@type RP_LspReview
  local r = { refused = {}, left_out = {}, kept = {}, unsaved = {}, confirm = {}, need = {} }

  local to_confirm = {}
  for _, operation in ipairs(job.operations) do
    local kind = tostring(operation.change.kind)
    local named = { path = operation.path or kind, kind = kind }
    if operation.unfit then
      r.left_out[#r.left_out + 1] = named
    elseif operation.confirm and not operation.moot then
      local key = table.concat({ "operation", kind, named.path }, "|")
      operation.allowed = may(key)
      if operation.allowed then
        to_confirm[#to_confirm + 1] = { operation, named }
        r.need[#r.need + 1] = key
      else
        r.left_out[#r.left_out + 1] = named
      end
    end
  end

  for _, file in ipairs(job.files) do
    local touched = file.spots > 0
    for _, operation in ipairs(file.operations or {}) do
      touched = touched or not is_out(operation)
    end
    local own = has_own_changes(file, run.write_changes)
    local needs_word = own or file.confirm or false
    if touched then
      local ok = not file.unfit
        and (not needs_word or may(file.key))
        and (not run.write_changes or file.spots == 0 or writable(file))
        and require("replacer.apply").safe_mode_allows(file.path, cfg)
        and require("replacer.hooks").run(
          "before_apply",
          { path = file.path, matches = file.matches, new_text = run.new_text },
          cfg
        )
        and file.fits()
      if ok and file.spots > 0 then
        local bo = vim.bo[file.bufnr]
        ok = bo.modifiable and not (run.write_changes and bo.readonly)
      end
      if ok then
        r.kept[#r.kept + 1] = file
        if own then
          r.unsaved[#r.unsaved + 1] = file
        end
        if file.confirm then
          r.confirm[#r.confirm + 1] = file
        end
        if needs_word then
          r.need[#r.need + 1] = file.key
        end
      else
        r.refused[file.key] = true
        r.left_out[#r.left_out + 1] = file
      end
    end
  end
  for _, entry in ipairs(to_confirm) do
    if not is_out(entry[1], r.refused) then
      r.confirm[#r.confirm + 1] = entry[2]
    end
  end
  return r
end

---@internal
--- Nothing is left to do: the server may change no file, and no match is left for the text replace.
---@param run RP_LspRun
---@param job RP_LspJob
---@param r RP_LspReview
---@return boolean
local function is_idle(run, job, r)
  if #r.kept > 0 then
    return false
  end
  for _, operation in ipairs(job.operations) do
    if not is_out(operation, r.refused) then
      return false
    end
  end
  local refused = 0
  for _, file in ipairs(job.files) do
    refused = refused + (r.refused[file.key] and #file.matches or 0)
  end
  return refused == #run.chosen
end

---@internal
--- What the user is asked, nil when there is nothing to warn about.
---@param cfg RP_Config
---@param r RP_LspReview
---@return string|nil
local function question(cfg, r)
  if #r.left_out + #r.need == 0 then
    return nil
  end
  local messages = require("replacer.messages")
  local beyond = vim.tbl_filter(function(file)
    return #file.matches == 0 and file.spots > 0
  end, r.kept)
  local lines = {}
  for _, entry in ipairs({
    { "lsp_ask_left_out", r.left_out },
    { "lsp_ask_unsaved", r.unsaved },
    { "lsp_ask_confirm", r.confirm },
    { "lsp_ask_beyond", beyond },
  }) do
    if #entry[2] > 0 then
      lines[#lines + 1] = messages.fmt(cfg, entry[1], #entry[2], M.names(entry[2], 20))
    end
  end
  return messages.fmt(cfg, "lsp_ask", table.concat(lines, "\n"))
end

---@internal
--- Write what the server changed. An edit that raised on the way (`broken`) is not written: what it reached is
--- not known, so the user is told which files to look at.
---@param run RP_LspRun
---@param files RP_LspFile[]  # those the server was allowed to change
---@param broken boolean
---@param operated { path: string }[]
---@return nil
local function write(run, files, broken, operated)
  local apply = require("replacer.apply")
  local checkpoint = require("replacer.checkpoint")
  local hooks = require("replacer.hooks")
  local cfg, chosen = run.cfg, run.chosen
  local unsaved, beyond = {}, {}
  for _, file in ipairs(files) do
    if file.operated then
      checkpoint.touched(file.path, chosen)
    end
    if vim.api.nvim_buf_is_valid(file.bufnr) and vim.bo[file.bufnr].modified then
      checkpoint.touched(file.path, chosen)
      local path = file.now or file.path
      local shown = { path = path }
      if not broken and file.spots > 0 then
        hooks.run("after_apply", { path = path, spots = file.spots, skipped = 0 }, cfg)
      end
      if file.spots == 0 then -- luacheck: ignore 542
        -- only renamed: what is not written in it are changes of the user
      elseif broken or file.stuck or not run.write_changes then
        unsaved[#unsaved + 1] = shown
      else
        local err = apply.write_buffer(path, file.bufnr, cfg, file.now ~= nil)
        if err then
          notify.error(require("replacer.error").format(err))
          unsaved[#unsaved + 1] = shown
        else
          checkpoint.wrote(file.path, chosen)
          if #file.matches == 0 then
            beyond[#beyond + 1] = shown
          end
        end
      end
    end
  end
  warn(cfg, "lsp_unsaved", unsaved)
  warn(cfg, "lsp_operated", operated)
  if #beyond > 0 then
    local messages = require("replacer.messages")
    messages.info(cfg, messages.fmt(cfg, "lsp_beyond", #beyond, M.names(beyond)))
  end
end

---@internal
--- Change what may be changed.
---@param run RP_LspRun
---@param job RP_LspJob
---@param r RP_LspReview
---@param asked boolean  # the user was asked in between: the files may be others by now
---@return RP_Match[] renamed, RP_Match[] fallback, RP_Match[] held
local function carry_out(run, job, r, asked)
  if asked then
    r.kept = vim.tbl_filter(function(file)
      if file.fits() then
        return true
      end
      r.refused[file.key] = true
      r.left_out[#r.left_out + 1] = file
      return false
    end, r.kept)
  end
  warn(run.cfg, "lsp_unreadable", job.unreadable)
  warn(run.cfg, "lsp_left_out", r.left_out)
  if not is_idle(run, job, r) then
    run.save()
    if #r.kept > 0 then
      require("replacer.checkpoint").add_files(run.chosen, r.kept)
    end
  end
  return job.finish(r.refused, function(broken, operated)
    write(run, r.kept, broken, operated)
  end)
end

--- Rename the chosen matches through their language servers. `on_done` gets what `RP_LspJob.finish` returns, or
--- `nil` when the user was asked and said no: nothing has been changed then. It is called before this returns, unless
--- there is something to ask.
---
--- The user is asked once per run at the most. What a later apply of it (per file, or out of a picker) would need an
--- answer for that the question did not name is left out, as it is where nobody can be asked.
---@param run RP_LspRun
---@param on_done fun(renamed: RP_Match[]|nil, fallback: RP_Match[], held: RP_Match[])
---@return nil
function M.rename(run, on_done)
  local gate, cfg = run.gate, run.cfg
  local function failed(err)
    -- the first line: what follows is a traceback, if anything
    local why = tostring(err):match("^[^\n]*")
    notify.warn(require("replacer.messages").fmt(cfg, "lsp_failed", why))
    on_done({}, {}, run.chosen)
  end

  local ok, job = pcall(require("replacer.lsp_rename").prepare, run.chosen, run.new_text)
  if not ok then
    return failed(job)
  end
  local can_ask = run.may_ask and not gate.accepted
  local ok_review, r = pcall(review, run, job, function(key)
    return can_ask or (gate.accepted or {})[key] == true
  end)
  if not ok_review then
    return failed(r)
  end

  local function go(asked)
    local done, renamed, fallback, held = pcall(carry_out, run, job, r, asked)
    if not done then
      return failed(renamed)
    end
    on_done(renamed, fallback, held)
  end

  local ask = can_ask and not is_idle(run, job, r) and question(cfg, r)
  if not ask then
    return go(false)
  end
  local close_buffers = job.opened()
  -- Resolved per call: the confirm float is replaced in specs after `replacer` loaded.
  require("ui.kit.confirm").open({
    question = ask,
    -- the server took its time: a key typed ahead is no answer to this
    hotkey_grace_ms = 500,
    on_answer = function(yes)
      if not yes then
        close_buffers()
        on_done(nil, {}, {})
        return
      end
      gate.accepted = {}
      for _, key in ipairs(r.need) do
        gate.accepted[key] = true
      end
      go(true)
    end,
  })
end

return M
