---@module 'replacer.pickers.fzf'
--- fzf-lua picker using the official builtin previewer:
---  - A subclass of buffer_or_file names the span of the match, so the previewer highlights all of it.
---
--- Keys:
---  - <CR>                        apply multi if present, else single (fixed, fzf's own default)
---  - cfg.keymaps.toggle_select / toggle_select_prev: multi-select (default <Tab>/<S-Tab>, marker "*")
---  - cfg.keymaps.apply_all       apply ALL (respects cfg.confirm_all; default <C-a>)
---  - cfg.keymaps.quit            close the picker (default <Esc>, after leaving terminal-insert)
---  - cfg.keymaps.replace_and_reopen  apply the entry under cursor, reopen with the
---                                    rest (default <C-r>)

local common = require("replacer.pickers.common")
local notify = require("replacer.util.notify")
local confirm = require("ui.kit.confirm")
local map = require("lib.nvim.bindings.keymap")
local window = require("lib.nvim.window")

---@internal
--- Translate a Neovim-style key notation ("<C-a>", "<Tab>", "<S-Tab>", "<Esc>")
--- into fzf's own `--bind`/actions-table key spec ("ctrl-a", "tab", "shift-tab", "esc").
--- Covers the modifiers replacer's default keymaps actually use; unrecognized
--- input is lowercased as a best-effort fallback rather than erroring.
---@param nvim_key string
---@return string
local function to_fzf_key(nvim_key)
  local s = tostring(nvim_key or ""):gsub("^<", ""):gsub(">$", "")
  s = s:gsub("[Cc]%-", "ctrl-"):gsub("[Ss]%-", "shift-"):gsub("[MmAa]%-", "alt-")
  s = s:lower()
  if s == "cr" then
    return "enter"
  end
  return s
end

-- Time limit of the fzf run that checks the query. It only filters the rows of the picker.
local FILTER_TIMEOUT_MS = 10000

---@internal
--- Whether the query typed into fzf matches no row at all, asked of fzf itself. false when there is no query,
--- or when fzf cannot say (only its "no match" exit counts). nil when the check was cut short (time limit,
--- signal): then nothing is known and nothing must be written.
---@param call table|nil  the options fzf-lua hands an action: `last_query`, `fzf_bin`, `fzf_opts`
---@param source string[] the rows of the picker
---@return boolean|nil
local function query_matches_nothing(call, source)
  local query = call and call.last_query
  if type(query) ~= "string" or query == "" then
    return false
  end
  local cmd =
    { call.fzf_bin or "fzf", "--ansi", "--delimiter", "\t", "--with-nth", "1", "--filter", query }
  -- the options of the picker that decide what a query matches
  for _, flag in ipairs({
    "--exact",
    "--no-extended",
    "--literal",
    "-i",
    "+i",
    "--scheme",
    "--algo",
  }) do
    local value = call.fzf_opts and call.fzf_opts[flag]
    if value == true then
      cmd[#cmd + 1] = flag
    elseif type(value) == "string" then
      cmd[#cmd + 1] = flag .. "=" .. value
    end
  end
  local ok, res = pcall(function()
    local opts = { stdin = table.concat(source, "\n") .. "\n", timeout = FILTER_TIMEOUT_MS }
    return require("replacer.start_text").system(require("replacer.start_argv")(cmd), opts):wait()
  end)
  if not ok then
    return false
  end
  if not res or res.code == 124 or (res.signal or 0) ~= 0 then
    return nil
  end
  return res.code == 1
end

---@internal
--- Whether <M-a> is still "toggle-all" in this fzf-lua: neither the user's setup nor replacer's options bind it
--- to something else.
---@param cfg RP_Config
---@return boolean
local function alt_a_toggles_all(cfg)
  local own = cfg.fzf and cfg.fzf.keymap and cfg.fzf.keymap.fzf and cfg.fzf.keymap.fzf["alt-a"]
  if own == nil then
    local ok, config = pcall(require, "fzf-lua.config")
    if ok and config.globals and config.globals.keymap and config.globals.keymap.fzf then
      own = config.globals.keymap.fzf["alt-a"]
    end
  end
  return own == nil or own == "toggle-all"
end

---@internal
--- The fzf action that drops every mark. "clear-selection", not "deselect-all": fzf's "deselect-all" only reaches
--- the rows the query matches. skim has no "clear-selection"; its "deselect-all" is what it has.
---@param cfg RP_Config
---@return string
local function drop_marks_action(cfg)
  local bin = cfg.fzf and cfg.fzf.fzf_bin
  if bin == nil then
    local ok, config = pcall(require, "fzf-lua.config")
    bin = ok and config.globals and config.globals.fzf_bin or nil
  end
  -- the file name, after either separator
  local is_skim = type(bin) == "string" and bin:match("[^/\\]*$"):match("^sk") ~= nil
  return is_skim and "deselect-all" or "clear-selection"
end

---@internal
--- The "--layout" a table of fzf-lua options asks for: a string, false (the flag is switched off) or nil.
---@param options table|nil
---@return string|false|nil
local function layout_of(options)
  if type(options) == "table" and type(options.fzf_opts) == "table" then
    return options.fzf_opts["--layout"]
  end
  return nil
end

---@internal
--- Whether the list of rows grows upward from the prompt (fzf's "default" layout, also what it does without
--- "--layout"): "down" then leads towards the first row, so "mark and go to the next one" has to go up. The
--- places are read in the order fzf-lua ranks them: replacer's own options, the "defaults" of the user's
--- fzf-lua setup, its top level (the "telescope" profile is such a layout).
---@param cfg RP_Config
---@return boolean
local function list_grows_upward(cfg)
  local layout = layout_of(cfg.fzf)
  local ok, config = pcall(require, "fzf-lua.config")
  if layout == nil and ok and config.globals then
    layout = layout_of(config.globals.defaults)
    if layout == nil then
      layout = layout_of(config.globals)
    end
  end
  return layout == "default" or layout == false
end

---@internal
---@param old string
---@param items RP_Match[]
---@param new_text string
---@param cfg RP_Config            -- expects: write_changes, fzf?
---@param apply_func fun(items: RP_Match[], new_text: string, write_changes: boolean, on_result?: fun(files: integer, spots: integer, cancelled?: boolean))
---@param rstate? { original?: RP_Match[], handle?: table|false, on_close?: fun(cancelled?: boolean) }  session state, threaded across reopens (on_close: see pickers.common "Session end signal")
local function run(old, items, new_text, cfg, apply_func, rstate)
  rstate = rstate or {}
  -- A reopen starts with nothing pending; an action marks it again. Only
  -- this window's close (gen) can end the session from here on.
  local gen = common.session_open(rstate)

  local ok_fzf, fzf = pcall(require, "fzf-lua")
  if not ok_fzf then
    notify.error("fzf-lua not found")
    common.session_end(rstate)
    return
  end

  rstate.original = rstate.original or items
  if rstate.handle == nil then
    rstate.handle = common.new_refine() or false
  end
  local refine_h = rstate.handle or nil

  local base_title = "Select matches"
  local function current_prompt()
    if refine_h and refine_h:is_active() then
      return refine_h:title(base_title, #items, #rstate.original) .. "> "
    end
    return base_title .. "> "
  end

  -- Build candidates in "file:line:col: text\tIDxx". The tab is the delimiter of the row, so the visible part
  -- must not hold one (see common.search_text).
  local source, idmap = {}, {}
  for i = 1, #items do
    local it = items[i] --[[@as RP_Match]]
    local hidden = string.format("ID%d", it.id)
    source[#source + 1] = common.search_text(it) .. "\t" .. hidden
    idmap[hidden] = it
  end

  -- The official previewer, told where the match ends. By itself it marks what
  -- was typed into fzf, or one character. OPTIONAL: without it (another fzf-lua)
  -- the picker still works, fzf-lua then picks its own previewer.
  local ctor
  do
    local ok_prev, Previewer = pcall(require, "fzf-lua.previewer")
    local official = ok_prev
      and type(Previewer) == "table"
      and Previewer.builtin
      and Previewer.builtin.buffer_or_file
    if official then
      pcall(vim.api.nvim_set_hl, 0, "ReplacerTarget", { link = "Search" })
      ctor = function()
        local base = official()
        local spanned = base:extend()
        function spanned:parse_entry(entry_str, ...)
          local entry = base.parse_entry(self, entry_str, ...)
          local id = type(entry_str) == "string" and entry_str:match("\t(ID%d+)$")
          local it = id and idmap[id]
          if it and type(entry) == "table" then
            -- a match across lines is marked up to the end of its first one
            local first = it.old:match("^[^\n]*")
            entry.end_line = it.lnum
            entry.end_col = it.col0 + 1 + #first
            entry.hlgroup = "ReplacerTarget"
          end
          return entry
        end
        return spanned
      end
    end
  end

  local keys = (cfg.keymaps or {}) --[[@as RP_Keymaps]]
  local key_all = to_fzf_key(keys.apply_all or "<C-a>")
  local key_next = to_fzf_key(keys.toggle_select or "<Tab>")
  local key_prev = to_fzf_key(keys.toggle_select_prev or "<S-Tab>")
  local key_reopen = to_fzf_key(keys.replace_and_reopen or "<C-r>")
  local key_filter = to_fzf_key(keys.filter or "<C-f>")

  ---@param line string|table|nil  a row as fzf hands it over
  ---@return RP_Match|nil
  local function match_of(line)
    local s = type(line) == "table" and line[1] or line
    local id = (type(s) == "string") and s:match("\t(ID%d+)$") or nil
    return id and idmap[id] or nil
  end

  --- Apply the entry under the cursor and reopen with the rest.
  ---@param it RP_Match
  local function apply_and_reopen(it)
    -- The session goes on in the reopened picker (or ends below).
    common.session_hold(rstate)
    common.apply_and_move(
      apply_func,
      it,
      rstate.original,
      new_text,
      cfg.write_changes,
      function(files, spots, cancelled)
        if cancelled then
          common.session_result(rstate, cfg)(files, spots, true)
          return
        end
        common.notify_result(files, spots, cfg)

        local remaining = {} ---@type RP_Match[]
        for _, other in ipairs(items) do
          if other.id ~= it.id then
            remaining[#remaining + 1] = other
          end
        end
        if #remaining == 0 then
          notify.info("no more matches")
          common.session_end(rstate)
          return
        end
        rstate.original = common.without(rstate.original, it.id)
        -- Reopen after this picker instance finishes closing.
        vim.schedule(function()
          run(old, remaining, new_text, cfg, apply_func, rstate)
        end)
      end
    )
  end

  -- The row under the cursor when the reopen key was pressed. fzf hands an
  -- action the marked rows, when there are any, so the key notes the cursor's
  -- row, drops the marks and then accepts. Should the note not arrive, the
  -- accept is a plain <CR> and, without marks, reaches that one row only.
  local reopen_row ---@type string|nil
  local reopen_pressed = false
  local marked_all = false -- <M-a> was pressed in this picker

  --- Ask with the same dialog as apply_all, then apply or end the session.
  ---@param chosen RP_Match[]
  ---@param message string  "confirm_all" or "confirm_marked"
  local function confirm_and_apply(chosen, message)
    local messages = require("replacer.messages")
    common.session_hold(rstate)
    confirm.open({
      question = messages.fmt(cfg, message, #chosen, common.file_count(chosen)),
      on_answer = function(yes)
        if not yes then
          messages.info(cfg, messages.fmt(cfg, "cancelled"))
          common.session_end(rstate)
          return
        end
        require("replacer.checkpoint").before_apply(cfg, chosen)
        apply_func(chosen, new_text, cfg.write_changes, common.session_result(rstate, cfg))
      end,
    })
  end

  local actions = {
    ["default"] = function(selected, fzf_call)
      if reopen_pressed then
        reopen_pressed = false
        local it = match_of(reopen_row)
        local count = selected and #selected or 0
        if it and count == 1 and match_of(selected[1]) == it then
          apply_and_reopen(it)
        elseif it or count > 0 then
          -- what fzf accepted is not the row it noted: which one was meant is not known
          notify.warn(require("replacer.messages").fmt(cfg, "reopen_unclear"))
        end
        return
      end
      if not selected or #selected == 0 then
        return
      end
      local chosen = {} ---@type RP_Match[]
      for _, line in ipairs(selected) do
        chosen[#chosen + 1] = match_of(line)
      end
      if #chosen == 0 then
        return
      end
      -- With a query that matches nothing, fzf still hands over the marked rows: none of them is on screen.
      local nothing_shown = query_matches_nothing(fzf_call, source)
      if nothing_shown == nil then
        notify.warn(require("replacer.messages").fmt(cfg, "filter_unanswered", #chosen))
        return
      end
      if nothing_shown then
        notify.warn(require("replacer.messages").fmt(cfg, "marked_hidden", #chosen))
        return
      end
      -- Every match at once is what apply_all asks about: <M-a> then <CR>, or every row marked another way.
      if cfg.confirm_all and #chosen > 1 and (marked_all or #chosen == #items) then
        confirm_and_apply(chosen, #chosen == #items and "confirm_all" or "confirm_marked")
        return
      end
      common.session_hold(rstate)
      if #chosen > 1 then
        require("replacer.checkpoint").before_apply(cfg, chosen)
      end
      apply_func(chosen, new_text, cfg.write_changes, common.session_result(rstate, cfg))
    end,
    [key_all] = function()
      local all = {} ---@type RP_Match[]
      for _, s in ipairs(source) do
        all[#all + 1] = match_of(s)
      end
      if #all == 0 then
        return
      end
      if cfg.confirm_all then
        confirm_and_apply(all, "confirm_all")
        return
      end
      common.session_hold(rstate)
      require("replacer.checkpoint").before_apply(cfg, all)
      apply_func(all, new_text, cfg.write_changes, common.session_result(rstate, cfg))
    end,
    [key_reopen] = {
      fn = function(rows)
        reopen_row, reopen_pressed = rows[1], true
      end,
      exec_silent = true,
      field_index = "{}",
      postfix = "+" .. drop_marks_action(cfg) .. "+accept",
    },
    [key_filter] = function()
      if not refine_h then
        notify.warn("result filtering needs pickers.nvim (pickers.refine) — not installed")
        return
      end
      -- fzf-lua has already closed the picker window by the time an action
      -- runs, so reopen unconditionally (on_done) — with the current filtered
      -- view, which is unchanged when the prompt was cancelled.
      common.session_hold(rstate)
      refine_h:prompt(nil, function()
        local filtered = refine_h:apply(rstate.original)
        vim.schedule(function()
          run(old, filtered, new_text, cfg, apply_func, rstate)
        end)
      end)
    end,
  }

  -- <M-a> is fzf-lua's "toggle-all". It stays that, and says so here, so that <CR> can ask before it writes
  -- every match the query showed. Not when the key is one of replacer's own or bound to something else.
  if
    actions["alt-a"] == nil
    and key_next ~= "alt-a"
    and key_prev ~= "alt-a"
    and alt_a_toggles_all(cfg)
  then
    actions["alt-a"] = {
      fn = function()
        marked_all = true
      end,
      exec_silent = true,
      prefix = "toggle-all",
      field_index = "{q} {n}",
    }
  end

  -- "next" and "previous" are meant in the order of the list, as in Telescope: the same keys mark the same matches
  -- in both pickers.
  local next_row, prev_row = "down", "up"
  if list_grows_upward(cfg) then
    next_row, prev_row = "up", "down"
  end

  local base = {
    prompt = current_prompt(),
    fzf_opts = {
      ["--multi"] = true,
      ["--with-nth"] = "1",
      ["--delimiter"] = "\t",
      ["--no-mouse"] = true,
      ["--marker"] = "*",
    },
    -- Not `fzf_opts["--bind"]`: fzf-lua builds that option from `keymap.fzf` and
    -- drops whatever stands there. fzf itself already toggles on tab/shift-tab, so
    -- this only matters when the keys are remapped.
    keymap = { fzf = { [key_next] = "toggle+" .. next_row, [key_prev] = "toggle+" .. prev_row } },
    actions = actions,
  }
  local opts = vim.tbl_deep_extend("force", base, cfg.fzf or {})

  -- Ensure preview is visible unless user explicitly hid it
  opts.winopts = opts.winopts or {}
  opts.winopts.preview = opts.winopts.preview or {}
  if opts.winopts.preview.hidden == nil then
    opts.winopts.preview.hidden = false
  end

  -- Double-escape: fzf runs in a terminal, so the analog of "normal mode" is
  -- terminal-normal mode. 1st <Esc> leaves terminal-insert (<C-\><C-n>) — this
  -- step is the standard Vim terminal-mode convention, not part of "quit", so
  -- it stays fixed even when cfg.keymaps.quit is remapped. The quit key itself
  -- (now in normal mode) closes the picker window.
  do
    local key_quit = keys.quit or "<Esc>"
    local prev_on_create = opts.winopts.on_create
    opts.winopts.on_create = function(...)
      if type(prev_on_create) == "function" then
        pcall(prev_on_create, ...)
      end
      local buf = vim.api.nvim_get_current_buf()
      local win = vim.api.nvim_get_current_win()
      pcall(function()
        map("t", "<Esc>", [[<C-\><C-n>]], { buffer = buf, nowait = true, silent = true })
      end)
      window.nice_quit(win, { keys = { key_quit }, force = true })
      if rstate.on_close then
        -- Also covers the quit key above, which closes the window directly.
        pcall(vim.api.nvim_create_autocmd, "WinClosed", {
          pattern = tostring(win),
          once = true,
          callback = function()
            common.session_closed(rstate, gen)
          end,
        })
      end

      -- Only "quit" is a real Neovim keymap which-key can see: toggle_select
      -- and apply_all are fzf's own terminal-native bindings (--bind/actions
      -- table), consumed by the fzf binary before Neovim's keymap layer ever
      -- sees them, so which-key cannot label those two.
      common.register_which_key(buf, {
        { lhs = key_quit, desc = "replacer: close picker", modes = { "n" } },
      })
    end
  end

  -- Session end signal: fzf-lua calls winopts.on_close when it closes the
  -- window, right before it runs the chosen action (if any) -- hence
  -- session_closed's check on a later tick.
  if rstate.on_close then
    local prev_on_close = opts.winopts.on_close
    opts.winopts.on_close = function(...)
      if type(prev_on_close) == "function" then
        pcall(prev_on_close, ...)
      end
      common.session_closed(rstate, gen)
    end
  end

  if ctor then
    opts.previewer = { _ctor = ctor }
  end

  fzf.fzf_exec(source, opts)
end

return { run = run }
