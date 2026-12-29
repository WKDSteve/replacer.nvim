---@module 'replacer.pickers.telescope'
--- Telescope-based interactive selection with consistent UX:
---   - <CR>: apply multi if present, else single (fixed, Telescope's own default key)
---   - <M-a>: mark / unmark everything the query shows, as in fzf-lua (<CR> then asks)
---   - in Telescope's normal mode every key that writes asks first
---   - a mouse click selects a row, it never applies one
---   - cfg.keymaps.toggle_select / toggle_select_prev: toggle + next / previous entry (default <Tab>/<S-Tab>)
---   - cfg.keymaps.apply_all: apply ALL (respects cfg.confirm_all; default <C-a>)
---   - cfg.keymaps.replace_and_reopen: apply entry under cursor, reopen with
---     the rest (default <C-r>)
---   - cfg.keymaps.quit: close the picker (default <Esc>)
--- Preview:
---   - Uses common.preview_lines_with_pos to compute exact (row,col)
---   - Highlights the target span via extmarks (hl_group = "ReplacerTarget")
---
--- Notes:
---   - We highlight only when a literal old-length is available (cfg._old_len > 0).
---   - For regex, extend the collector to provide match length/col1 if needed.

local common = require("replacer.pickers.common")
local messages = require("replacer.messages")
local notify = require("replacer.util.notify")
local confirm = require("ui.kit.confirm")

--------------------------------------------------------------------------------
-- Implementation
--------------------------------------------------------------------------------

-- Use an extmark namespace for clean highlight management
local NS = vim.api.nvim_create_namespace("replacer_preview")

-- What the mouse sends to the prompt for a click, a double click and so on.
local CLICKS = { "<LeftMouse>", "<2-LeftMouse>", "<3-LeftMouse>", "<4-LeftMouse>" }

---@internal
--- A key notation as the codes Neovim compares it by, so "<A-a>" and "<M-a>" are the same key.
---@param lhs string
---@return string
local function key_codes(lhs)
  return vim.api.nvim_replace_termcodes(lhs, true, true, true)
end

---@internal
--- Whether the user's Telescope setup binds `lhs` itself in `mode`: then the key is theirs.
---@param mode string
---@param lhs string
---@return boolean
local function user_binds(mode, lhs)
  local ok, mappings = pcall(function()
    return require("telescope.config").values.mappings[mode]
  end)
  if not ok or type(mappings) ~= "table" then
    return false
  end
  for theirs in pairs(mappings) do
    if type(theirs) == "string" and key_codes(theirs) == key_codes(lhs) then
      return true
    end
  end
  return false
end

---@internal
---@param items RP_Match[]
---@param new_text string
---@param cfg RP_Config            -- receives _old_len optionally (we cast below)
---@param apply_func fun(items: RP_Match[], new_text: string, write_changes: boolean, on_result?: fun(files: integer, spots: integer, cancelled?: boolean))
---@param rstate? { original?: RP_Match[], handle?: table|false, on_close?: fun(cancelled?: boolean), query?: string }  session state, threaded across reopens (on_close: see pickers.common "Session end signal"; query: the prompt text a reopen starts with)
---@return nil
local function run(items, new_text, cfg, apply_func, rstate)
  rstate = rstate or {}
  -- A reopen starts with nothing pending; an action marks it again. Only
  -- this picker's close (gen) can end the session from here on: the old
  -- picker's prompt buffer is wiped on a later tick, after this reopen.
  local gen = common.session_open(rstate)

  local ok, _ = pcall(require, "telescope")
  if not ok then
    notify.error("telescope.nvim not found")
    common.session_end(rstate)
    return
  end

  local pickers_ok, pickers = pcall(require, "telescope.pickers")
  local finders_ok, finders = pcall(require, "telescope.finders")
  local previewers_ok, previewers = pcall(require, "telescope.previewers")
  local conf_ok, conf = pcall(require, "telescope.config")
  local actions_ok, actions = pcall(require, "telescope.actions")
  local action_state_ok, action_state = pcall(require, "telescope.actions.state")
  if
    not (pickers_ok and finders_ok and previewers_ok and conf_ok and actions_ok and action_state_ok)
  then
    notify.error("telescope submodules missing")
    common.session_end(rstate)
    return
  end

  -- Let LuaLS know that cfg may carry `_old_len`
  ---@cast cfg RP_ConfigPicker

  -- Refine state, created once and threaded across reopens. `handle` is a
  -- `pickers.refine` handle, or `false` once we have checked and pickers.nvim
  -- is absent. `original` is the full match set the filters run against.
  rstate.original = rstate.original or items
  if rstate.handle == nil then
    rstate.handle = common.new_refine() or false
  end
  local refine_h = rstate.handle or nil

  local query = rstate.query
  rstate.query = nil

  local base_title = "Select matches"
  local function current_title()
    if refine_h and refine_h:is_active() then
      return refine_h:title(base_title, #items, #rstate.original)
    end
    return base_title
  end

  -- Ensure a visible highlight group; harmless if repeatedly called.
  pcall(vim.api.nvim_set_hl, 0, "ReplacerTarget", { link = "Search" })

  ---@param it RP_Match
  local function entry_maker(it)
    return {
      value = it,
      display = common.format_display(it),
      -- the same text fzf-lua searches, the path as the list shows it
      ordinal = common.search_text(it),
      -- what Telescope's own actions (<C-q> to the quickfix list) read from an entry
      filename = it.path,
      path = it.path,
      lnum = it.lnum,
      col = it.col0 + 1,
      text = it.line,
    }
  end

  local previewer = previewers.new_buffer_previewer({
    title = "Preview",
    define_preview = function(self, entry)
      ---@cast entry { value: RP_Match }
      local it = entry and entry.value or nil
      if not it then
        vim.api.nvim_buf_set_lines(self.state.bufnr, 0, -1, false, { "[no selection]" })
        return
      end

      local lines, row0, col0 = common.preview_lines_with_pos(it, cfg.preview_context)
      vim.bo[self.state.bufnr].filetype = "" -- neutral to avoid syntax noise
      vim.api.nvim_buf_set_lines(self.state.bufnr, 0, -1, false, lines)

      -- Clear previous extmarks & apply fresh highlight if length is known
      vim.api.nvim_buf_clear_namespace(self.state.bufnr, NS, 0, -1)
      local len = tonumber(cfg._old_len or 0) or 0
      if len > 0 and row0 >= 0 and col0 >= 0 then
        -- extmark-based highlight (recommended API). end_col is exclusive.
        pcall(vim.api.nvim_buf_set_extmark, self.state.bufnr, NS, row0, col0, {
          end_col = col0 + len,
          hl_group = "ReplacerTarget",
        })
      end
    end,
  })

  -- Theme/layout options as first argument; picker options as second
  local theme_opts = vim.tbl_deep_extend("force", { multi_icon = "*" }, cfg.telescope or {})

  local picker = pickers.new(theme_opts, {
    default_text = query,
    prompt_title = current_title(),
    sorter = conf.values.generic_sorter(theme_opts),
    finder = finders.new_table({
      results = items,
      entry_maker = entry_maker,
    }),
    previewer = previewer,

    attach_mappings = function(prompt_bufnr, map)
      -- Telescope wipes the prompt buffer on every close (any key, any
      -- path), which makes it the one place that sees the picker go away.
      if rstate.on_close then
        pcall(vim.api.nvim_create_autocmd, "BufWipeout", {
          buffer = prompt_bufnr,
          once = true,
          callback = function()
            common.session_closed(rstate, gen)
          end,
        })
      end

      -- The entry selected in THIS picker, nil until its results are listed.
      -- Not action_state.get_selected_entry(): that is one global for all
      -- pickers and still names the previous picker's entry until this one
      -- has selected its own, so a quick key would apply a match of the last
      -- :Replace, in a file this one never searched.
      local function selected_entry()
        local picker = action_state.get_current_picker(prompt_bufnr)
        return picker and picker:get_selection()
      end

      -- <M-a> (toggle all) was pressed: <CR> asks before it writes more than one of the matches.
      local marked_all = false

      -- In Telescope's normal mode a key can be meant as a Vim command (<C-r> redo, <C-a> increment), and
      -- fzf-lua writes nothing there: every write asks.
      local function in_normal_mode()
        return vim.api.nvim_get_mode().mode:sub(1, 1) == "n"
      end

      --- Ask with the dialog that starts on "No", then run `on_yes`, or end the session.
      --- The picker is closed first: leaving it open underneath a second focus-stealing float corrupts
      --- Telescope's internal picker registry, so closing it afterward (from on_answer) crashes on a nil picker
      --- lookup inside actions.close.
      ---@param question string
      ---@param on_yes fun()
      local function ask(question, on_yes)
        common.session_hold(rstate)
        actions.close(prompt_bufnr)
        confirm.open({
          question = question,
          on_answer = function(yes)
            if not yes then
              messages.info(cfg, messages.fmt(cfg, "cancelled"))
              common.session_end(rstate)
              return
            end
            on_yes()
          end,
        })
      end

      local function apply_selected_or_one()
        local sel = selected_entry()
        if not sel then
          -- A query that matches nothing hides the marked rows: say why <CR> does nothing.
          local shown = action_state.get_current_picker(prompt_bufnr)
          local marks = shown and shown:get_multi_selection() or {}
          if #marks > 0 then
            notify.warn(messages.fmt(cfg, "marked_hidden", #marks))
          end
          return
        end

        local cur_picker = action_state.get_current_picker(prompt_bufnr)
        local multi = (cur_picker and cur_picker:get_multi_selection()) or {}

        local marked = type(multi) == "table" and #multi > 0
        ---@type RP_Match[]
        local chosen = {}
        if marked then
          for _, e in ipairs(multi) do
            if e and e.value then
              chosen[#chosen + 1] = e.value
            end
          end
        elseif sel.value then
          ---@cast sel { value: RP_Match }
          chosen[1] = sel.value
        else
          return
        end

        local function apply()
          if #chosen > 1 then
            require("replacer.checkpoint").before_apply(cfg, chosen)
          end
          apply_func(chosen, new_text, cfg.write_changes, common.session_result(rstate, cfg))
        end

        -- Ask where fzf-lua asks (every match of the list, or what <M-a> marked), and always in normal mode.
        local all = #chosen == #items
        if in_normal_mode() or (cfg.confirm_all and #chosen > 1 and (marked_all or all)) then
          local key = "confirm_spots"
          if marked then
            key = all and "confirm_all" or "confirm_marked"
          end
          ask(messages.fmt(cfg, key, #chosen, common.file_count(chosen)), apply)
          return
        end

        common.session_hold(rstate)
        actions.close(prompt_bufnr)
        apply()
      end

      local keys = (cfg.keymaps or {}) --[[@as RP_Keymaps]]

      -- <CR>: multi-aware default action (not user-remappable: Telescope
      -- treats <CR> as its own default select key, replaced in place).
      actions.select_default:replace(apply_selected_or_one)

      -- toggle_select/toggle_select_prev: toggle + move to the next / previous entry of the list. "worse" and
      -- "better" follow that order whatever the sorting strategy is ("descending" lists from the bottom up), so
      -- the same keys mark the same matches as in fzf-lua.
      local function toggle_next()
        actions.toggle_selection(prompt_bufnr)
        actions.move_selection_worse(prompt_bufnr)
      end
      local function toggle_prev()
        actions.toggle_selection(prompt_bufnr)
        actions.move_selection_better(prompt_bufnr)
      end
      local key_next = keys.toggle_select or "<Tab>"
      local key_prev = keys.toggle_select_prev or "<S-Tab>"
      map("i", key_next, toggle_next)
      map("n", key_next, toggle_next)
      map("i", key_prev, toggle_prev)
      map("n", key_prev, toggle_prev)

      -- apply_all: replace ALL matches with optional confirmation
      local function do_all()
        local function apply()
          require("replacer.checkpoint").before_apply(cfg, items)
          apply_func(items, new_text, cfg.write_changes, common.session_result(rstate, cfg))
        end
        if cfg.confirm_all or in_normal_mode() then
          ask(messages.fmt(cfg, "confirm_all_short", #items), apply)
          return
        end
        common.session_hold(rstate)
        actions.close(prompt_bufnr)
        apply()
      end
      local key_all = keys.apply_all or "<C-a>"
      map("i", key_all, do_all)
      map("n", key_all, do_all)

      -- replace_and_reopen: apply the entry under cursor, reopen the picker
      -- with the rest. A modifier key by design (see config default) so it
      -- never swallows a character typed into the live query line.
      local function do_reopen()
        local sel = selected_entry()
        if not sel or not sel.value then
          return
        end
        local it = sel.value ---@type RP_Match

        local function apply_and_reopen()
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
              -- Drop the applied match from the full set too, so a later "clear
              -- filters" cannot bring it back.
              rstate.original = common.without(rstate.original, it.id)
              vim.schedule(function()
                run(remaining, new_text, cfg, apply_func, rstate)
              end)
            end
          )
        end

        -- The session goes on in the reopened picker (or ends above).
        if in_normal_mode() then
          ask(messages.fmt(cfg, "confirm_spots", 1, 1), apply_and_reopen)
          return
        end
        common.session_hold(rstate)
        actions.close(prompt_bufnr)
        apply_and_reopen()
      end
      local key_reopen = keys.replace_and_reopen or "<C-r>"
      map("i", key_reopen, do_reopen)
      map("n", key_reopen, do_reopen)

      -- filter: narrow the list via pickers.refine (stacked path/content
      -- clauses). Refreshes the finder in place — the query line, selection
      -- and preview stay. A modifier key by design, like replace_and_reopen.
      local key_filter = keys.filter or "<C-f>"
      local function do_filter()
        if not refine_h then
          notify.warn("result filtering needs pickers.nvim (pickers.refine) — not installed")
          return
        end
        -- A `vim.ui.select` in a float takes the focus, and Telescope closes a
        -- picker that loses it. So the session is held while the prompt is up,
        -- and afterwards a picker that is gone is opened again, with its query.
        local typed = action_state.get_current_line()
        local picker = action_state.get_current_picker(prompt_bufnr)
        local changed = false
        common.session_hold(rstate)
        refine_h:prompt(function()
          changed = true
        end, function()
          local alive = picker
            and vim.api.nvim_buf_is_valid(prompt_bufnr)
            and vim.api.nvim_win_is_valid(picker.prompt_win)
          if changed then
            items = refine_h:apply(rstate.original)
          end
          if not alive then
            rstate.query = typed
            vim.schedule(function()
              run(items, new_text, cfg, apply_func, rstate)
            end)
            return
          end
          rstate.busy = false
          if not changed then
            return
          end
          marked_all = false -- the refreshed list starts without marks
          picker:refresh(
            finders.new_table({ results = items, entry_maker = entry_maker }),
            { reset_prompt = false }
          )
          pcall(function()
            picker.prompt_border:change_title(current_title())
          end)
        end)
      end
      map("i", key_filter, do_filter)
      map("n", key_filter, do_filter)

      -- <M-a>: mark / unmark everything the query shows, as fzf-lua's "toggle-all" does. Not when the key is one
      -- of replacer's own, or one the user's Telescope setup binds.
      local key_mark_all = "<M-a>"
      for _, own in ipairs({ key_next, key_prev, key_all, key_reopen, key_filter }) do
        if key_codes(own) == key_codes("<M-a>") then
          key_mark_all = nil
        end
      end
      local mark_all_modes = {} ---@type string[]  -- where replacer bound it
      if key_mark_all then
        local function toggle_all()
          marked_all = true
          actions.toggle_all(prompt_bufnr)
        end
        for _, mode in ipairs({ "i", "n" }) do
          if not user_binds(mode, key_mark_all) then
            map(mode, key_mark_all, toggle_all)
            mark_all_modes[#mark_all_modes + 1] = mode
          end
        end
      end
      -- a key of the user's own for "toggle all" or "select all" counts the same
      for _, name in ipairs({ "toggle_all", "select_all" }) do
        pcall(function()
          actions[name]:enhance({
            post = function()
              marked_all = true
            end,
          })
        end)
      end

      -- The mouse selects and never writes. Telescope's own maps "select" the entry, here: replace it, on a
      -- double click and on a single click into the preview.
      local function click()
        local pos = vim.fn.getmousepos()
        local shown = action_state.get_current_picker(prompt_bufnr)
        if not shown or not shown.manager or pos.winid ~= shown.results_win or pos.line < 1 then
          return
        end
        -- only a row that holds an entry: Telescope wraps the number of an empty one round to another entry
        local row = pos.line - 1
        if shown.manager:get_entry(shown:get_index(row)) then
          shown:set_selection(row)
        end
      end
      for _, lhs in ipairs(CLICKS) do
        map("i", lhs, click)
        map("n", lhs, click)
      end

      -- Double-escape: 1st <Esc> leaves insert -> Telescope normal mode,
      -- 2nd (normal mode, "quit" key) closes the picker.
      local key_quit = keys.quit or "<Esc>"
      map("i", key_quit, function()
        vim.cmd("stopinsert")
      end)
      map("n", key_quit, actions.close)

      common.register_which_key(prompt_bufnr, {
        { lhs = key_next, desc = "replacer: toggle select + next", modes = { "n", "i" } },
        { lhs = key_prev, desc = "replacer: toggle select + previous", modes = { "n", "i" } },
        { lhs = key_all, desc = "replacer: apply to ALL matches", modes = { "n", "i" } },
        {
          lhs = key_reopen,
          desc = "replacer: apply under cursor, reopen with the rest",
          modes = { "n", "i" },
        },
        {
          lhs = key_filter,
          desc = "replacer: filter results (path / content)",
          modes = { "n", "i" },
        },
        { lhs = key_quit, desc = "replacer: close picker", modes = { "n" } },
      })
      if #mark_all_modes > 0 then
        common.register_which_key(prompt_bufnr, {
          { lhs = "<M-a>", desc = "replacer: toggle all shown", modes = mark_all_modes },
        })
      end

      return true
    end,
  })

  picker:find()
end

return { run = run }
