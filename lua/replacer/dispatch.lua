---@module 'replacer.dispatch'
--- What `replacer.run` does with the collected matches: write a plan (dry run / export),
--- send them to quickfix, apply ALL (with checkpoint / per-file / confirm), or open the picker.
--- Split out of `init.lua`; the apply path and the picker opener are built by two small
--- factories that share one explicit `tally` instead of closure upvalues.
---
---@see replacer

local apply = require("replacer.apply")
local export = require("replacer.export")
local common = require("replacer.pickers.common")
local notify = require("replacer.util.notify")

local M = {}

---@internal
--- Open a read-only scratch split showing diff text.
---@param patch string
local function show_diff_scratch(patch)
  if patch == "" then
    return
  end
  pcall(function()
    vim.cmd("botright new")
    local buf = vim.api.nvim_get_current_buf()
    vim.api.nvim_buf_set_lines(buf, 0, -1, false, vim.split(patch, "\n", { plain = true }))
    vim.bo[buf].buftype = "nofile"
    vim.bo[buf].bufhidden = "wipe"
    vim.bo[buf].swapfile = false
    vim.bo[buf].filetype = "diff"
    vim.bo[buf].modifiable = false
    pcall(vim.api.nvim_buf_set_name, buf, "[replacer-plan]")
  end)
end

---@internal
--- Dry-run / export path: compute the plan, report stats, optionally export, preview.
---@param request RP_Request
---@param items RP_Match[]
---@param cfg RP_Config
---@return nil
local function plan(request, items, cfg)
  local results, totals = export.build_results(items, request.new, cfg, request.old)
  notify.info(
    string.format(
      "dry-run: %d spot(s) in %d file(s)%s%s — no changes written",
      totals.spots,
      totals.files,
      totals.skipped > 0 and string.format(" (%d skipped)", totals.skipped) or "",
      totals.unreadable > 0
          and string.format(
            " (%d file(s) could not be read — permissions or vanished since scan)",
            totals.unreadable
          )
        or ""
    )
  )

  if request.export and request.export ~= "" then
    local ok, err = export.write_export(request.export, results, request.new)
    if ok then
      notify.info("plan exported to " .. request.export)
    else
      notify.error(err or "export failed")
    end
  end

  -- the \r of CRLF files belongs in the exported patch, on screen it is only noise
  show_diff_scratch((export.build_patch(results):gsub("\r\n", "\n")))
end

---@class RP_DispatchTally
---@field files integer # Files written by every apply of this run so far.
---@field spots integer # Spots written by every apply of this run so far.
---@field as_text integer # Of those, the ones `--lsp` replaced as text without having said so yet.

--- Whether the run of `request` only reports and leaves the searched files alone
--- (--dry, --export, --to-quickfix, --to-loclist).
---@param request RP_Request
---@return boolean
function M.writes_nothing(request)
  return request.dry
    or (request.export ~= nil and request.export ~= "")
    or request.to_quickfix
    or request.to_loclist
    or false
end

---@internal
--- Name the matches `--lsp` left alone, with the files to look at.
---@param held RP_Match[]
---@param cfg RP_Config
local function warn_held(held, cfg)
  if #held == 0 then
    return
  end
  local shown = require("replacer.lsp_write").names(held)
  notify.warn(require("replacer.messages").fmt(cfg, "lsp_held", #held, shown))
end

--- What the applies of one run share.
---@class RP_ApplyGate
---@field items RP_Match[]|nil  # ALL mode: every match of the run, for its one checkpoint
---@field saved boolean|nil     # that one has been made, or tried
---@field accepted table<string, boolean>|nil # `--lsp`: the user was asked and said yes to these keys

---@internal
--- Build the applier shared by ALL mode, per-file confirm and the pickers.
--- Records history for every real apply (never for dry-run/export/quickfix, which
--- do not reach here); a history-write failure must never affect the apply itself,
--- hence the pcall. Every apply adds into `tally`, which the end signal reports.
---
--- The returned function applies `chosen` and reports `(files, spots)`. The
--- wide-scope apply (`apply_matches`) runs asynchronously (chunked, with a progress
--- indicator), so the result is delivered through `on_result` rather than returned;
--- a single-buffer replace still finishes within the call, so `on_result` fires
--- synchronously then. The synchronous return value is kept for the few callers
--- (and tests) that ignore `on_result` and only ever apply a handful of files.
---@param request RP_Request
---@param cfg RP_Config
---@param single_file boolean
---@param tally RP_DispatchTally
---@param finish fun(reason: string, files?: integer, spots?: integer)
---@param gate RP_ApplyGate
---@return fun(chosen: RP_Match[], replacement: string, write_changes: boolean, on_result?: fun(files: integer, spots: integer, cancelled?: boolean)): integer, integer
local function make_applier(request, cfg, single_file, tally, finish, gate)
  -- The snapshot is taken when something is about to be written: a run answered with "no" or "Quit" must not
  -- leave a checkpoint behind, it would be the one `:ReplaceUndo` takes. ALL mode makes one for the whole run, an
  -- apply out of a picker one of its own.
  local function save(chosen)
    if gate.saved then
      return
    end
    gate.saved = gate.items ~= nil
    if cfg.lsp then
      require("replacer.checkpoint").before_rename(cfg, gate.items or chosen)
    elseif gate.items then -- the pickers have made theirs
      require("replacer.checkpoint").before_apply(cfg, gate.items)
    end
  end

  -- as the confirmations before an apply are switched
  local may_ask = (
    cfg.confirm_all
    or cfg.confirm_per_file
    or (cfg.confirm_wide_scope and not single_file)
  )
      and true
    or false

  return function(chosen, replacement, write_changes, on_result)
    local final_files, final_spots = 0, 0
    local lsp_count, lsp_files = 0, 0
    local unreadable = 0 -- replaced as text, too, and said with the reason
    local function settled(written, spots)
      if cfg.lsp then
        tally.as_text = tally.as_text + math.max(0, spots - unreadable)
      end
      local files = written + lsp_files
      spots = spots + lsp_count
      final_files, final_spots = files, spots
      tally.files, tally.spots = tally.files + files, tally.spots + spots
      pcall(function()
        require("replacer.history").add(request, { files = files, spots = spots })
      end)
      -- --also-rename-file: single-file scope only (never a directory tree:
      -- that is the job of :ReplaceFNames). Guarded so a rename-assist failure never
      -- affects the content apply it followed.
      if
        cfg._also_rename_file
        and (single_file or cfg._single_file_scope)
        and written > 0
        and chosen[1]
      then
        pcall(function()
          require("replacer.rename_assist").maybe_rename(
            chosen[1].path,
            request.old,
            replacement,
            cfg
          )
        end)
      end
      if on_result then
        on_result(files, spots)
      end
    end

    -- a chunk that raised on a later tick ends the run as "error"; the totals are those of the
    -- earlier applies (what this apply wrote before it raised stays written, uncounted)
    local function failed()
      finish("error", tally.files, tally.spots)
    end
    local function replace(matches)
      apply.apply_matches(matches, request.old, replacement, write_changes, cfg, settled, failed)
    end

    if not cfg.lsp then
      save(chosen)
      replace(chosen)
      return final_files, final_spots
    end

    -- Soft LSP integration: try an LSP-driven rename first for eligible
    -- (identifier-shaped) matches; only whatever falls back goes through
    -- the normal plain-text apply. What the server's edit may have
    -- changed already is left alone and named: a text replace over it could
    -- rename it a second time. The same after a failure in here.
    local run = {
      cfg = cfg,
      chosen = chosen,
      new_text = replacement,
      write_changes = write_changes,
      may_ask = may_ask and #vim.api.nvim_list_uis() > 0,
      gate = gate,
      save = function()
        save(chosen)
      end,
    }
    require("replacer.lsp_write").rename(run, function(renamed, fallback, held)
      if not renamed then
        local messages = require("replacer.messages")
        messages.info(cfg, messages.fmt(cfg, "cancelled"))
        if on_result then
          on_result(0, 0, true)
        end
        return
      end
      warn_held(held, cfg)
      lsp_count, unreadable = #renamed, run.unreadable or 0
      require("replacer.checkpoint").same_run(chosen, fallback)
      -- the plain-text apply counts the files of the fallback; add those only the server changed
      local counted = {}
      for _, it in ipairs(fallback) do
        counted[it.path] = true
      end
      for _, it in ipairs(renamed) do
        if not counted[it.path] then
          counted[it.path] = true
          lsp_files = lsp_files + 1
        end
      end
      replace(fallback)
    end)
    return final_files, final_spots
  end
end

---@internal
--- Build the interactive picker opener over a list of matches (engine auto-detected
--- when `cfg.engine = "auto"`). Shared by the default interactive path and
--- --confirm-per-file's "Only some" choice, which scopes it to a single file's matches
--- and passes `on_close` to hear when that picker session is over.
---@param request RP_Request
---@param cfg RP_Config
---@param apply_func function # From `make_applier`.
---@param finish fun(reason: string, files?: integer, spots?: integer)
---@param finish_applied fun() # Ends the run with the tally; the top-level session's default `on_close`.
---@return fun(pick_items: RP_Match[], on_close?: fun())
local function make_picker_opener(request, cfg, apply_func, finish, finish_applied)
  return function(pick_items, on_close)
    local engine = require("replacer.pickers.engine").resolve(cfg)
    if not engine then
      notify.error("no picker available — install fzf-lua or telescope.nvim")
      if on_close then
        vim.schedule(on_close)
      else
        finish("no_picker")
      end
      return
    end
    -- The top-level picker session (no caller-supplied `on_close`) ends the run.
    local rstate = { on_close = on_close or finish_applied }
    if engine == "fzf" then
      require("replacer.pickers.fzf").run(
        request.old,
        pick_items,
        request.new,
        cfg,
        apply_func,
        rstate
      )
    else
      require("replacer.pickers.telescope").run(pick_items, request.new, cfg, apply_func, rstate)
    end
  end
end

---@class RP_AllContext
---@field request RP_Request
---@field cfg RP_Config
---@field single_file boolean
---@field items RP_Match[]
---@field finish fun(reason: string, files?: integer, spots?: integer)
---@field finish_applied fun()
---@field apply_func function # From `make_applier`.
---@field open_picker function # From `make_picker_opener`.
---@field gate RP_ApplyGate # The one `make_applier` was given.

---@internal
--- ALL mode: optional checkpoint, then per-file confirm, confirm-all / wide-scope
--- confirm, or a straight apply of every match.
---@param ctx RP_AllContext
local function apply_all(ctx)
  local request, cfg, items = ctx.request, ctx.cfg, ctx.items
  local finish, finish_applied, apply_func = ctx.finish, ctx.finish_applied, ctx.apply_func

  ctx.gate.items = items

  ---@param cancelled boolean|nil  # and that has been said
  local function applied(files, spots, cancelled)
    if not cancelled or spots > 0 then
      common.notify_result(files, spots, cfg)
    end
    finish_applied()
  end

  if cfg.confirm_per_file then
    require("replacer.perfile").run(
      items,
      request.new,
      cfg.write_changes,
      apply_func,
      ctx.open_picker,
      applied
    )
    return
  end

  local fileset, filecount = {}, 0
  for _, it in ipairs(items) do
    if not fileset[it.path] then
      fileset[it.path] = true
      filecount = filecount + 1
    end
  end

  local wide = (not ctx.single_file) and cfg.confirm_wide_scope
  if cfg.confirm_all or wide then
    local messages = require("replacer.messages")
    -- Resolved per call: the confirm float is replaced in specs after `replacer` loaded.
    require("ui.kit.confirm").open({
      question = messages.fmt(cfg, "confirm_all", #items, filecount),
      on_answer = function(yes)
        if not yes then
          messages.info(cfg, messages.fmt(cfg, "cancelled"))
          finish("cancelled")
          return
        end
        apply_func(items, request.new, cfg.write_changes, applied)
      end,
    })
    return
  end

  apply_func(items, request.new, cfg.write_changes, applied)
end

---@internal
--- Handle collected matches: plan (dry/export), quickfix, apply ALL, or open the picker.
---@param request RP_Request
---@param cfg RP_Config
---@param single_file boolean
---@param items RP_Match[]
---@param on_finish fun(reason: string, files?: integer, spots?: integer)
---@return nil
function M.dispatch(request, cfg, single_file, items, on_finish)
  -- Plan-only path (dry-run / export). Never writes.
  if request.dry or (request.export and request.export ~= "") then
    plan(request, items, cfg)
    on_finish("plan")
    return
  end

  -- Quickfix/loclist export: send the raw match list and open it. Never writes.
  if request.to_quickfix or request.to_loclist then
    export.send_to_quickfix(items, request.to_loclist == true)
    notify.info(
      string.format(
        "%d match(es) sent to %s",
        #items,
        request.to_loclist and "the location list" or "quickfix"
      )
    )
    on_finish("quickfix")
    return
  end

  -- Everything this run wrote, summed over every apply (ALL, per-file, picker
  -- actions, reopened pickers): reported by the end signal.
  ---@type RP_DispatchTally
  local tally = { files = 0, spots = 0, as_text = 0 }
  -- A text replace may hit what a rename would have left alone: `--lsp` says once, when the run is over, how many there are.
  local function finish(...)
    local as_text = tally.as_text
    tally.as_text = 0
    if as_text > 0 then
      notify.warn(require("replacer.messages").fmt(cfg, "lsp_as_text", as_text))
    end
    on_finish(...)
  end
  local function finish_applied()
    finish(tally.spots > 0 and "applied" or "cancelled", tally.files, tally.spots)
  end

  ---@type RP_ApplyGate
  local gate = {}
  local apply_func = make_applier(request, cfg, single_file, tally, finish, gate)
  local open_picker = make_picker_opener(request, cfg, apply_func, finish, finish_applied)

  if request.all then
    apply_all({
      request = request,
      cfg = cfg,
      single_file = single_file,
      items = items,
      finish = finish,
      finish_applied = finish_applied,
      apply_func = apply_func,
      open_picker = open_picker,
      gate = gate,
    })
    return
  end

  open_picker(items)
end

return M
