-- Headless test for replacer.pickers.{fzf,telescope}'s real run() logic --
-- candidate/entry building, action-table wiring (default/apply-all/reopen/
-- filter), and the fzf-lua key-notation translator -- with the *actual*
-- picker backend stubbed at package.loaded instead of skipped outright.
-- Run:  nvim -l TESTS/pickers_backends.lua
--
-- Earlier rounds excluded both files entirely: "both run() functions
-- hard-require an actual picker backend (fzf-lua / telescope.nvim)" (see
-- refine_wiring.lua's header and TESTS/README.md). That premise doesn't
-- hold: `pcall(require, "fzf-lua")` / `pcall(require, "telescope")` only
-- need *something* truthy in package.loaded, not a real plugin, and the
-- one call each adapter makes into the actual rendering UI --
-- `fzf.fzf_exec(source, opts)` / `picker:find()` -- is the *last* thing
-- run() does. Everything before it (candidate/entry-maker construction,
-- id-tag mapping, the action closures apply_func actually gets called
-- through, the fzf key-notation translator, the telescope previewer's
-- highlight math) is this plugin's own logic, not telescope's/fzf-lua's,
-- and runs to completion once that one rendering call is replaced with a
-- capture stub -- no live floating window, no real keypress loop, nothing
-- that matches the campaign's "needs a live backend actually rendering"
-- carve-out.
--
-- ui.kit.confirm is stubbed too (answers synchronously via `answer_with`),
-- the same pattern TESTS/init_dispatch.lua's confirm_all section already
-- uses -- so this suite never needs ui.nvim's real confirm surface, only
-- lib.nvim (replacer.util.notify / lib.nvim.bindings.keymap / lib.nvim.window
-- are still real, hard, unstubbed dependencies of pickers/fzf.lua).

vim.opt.runtimepath:append(vim.fn.getcwd())

local this_file = debug.getinfo(1, "S").source:sub(2):gsub("\\", "/")
local add_lib_nvim = dofile((this_file:match("^(.*)/[^/]+$") or ".") .. "/resolve_lib_nvim.lua")
if not add_lib_nvim() then
  print("FAIL  cannot locate lib.nvim (a runtime dependency of replacer.nvim).")
  print("      Set $LIB_NVIM_PATH, or check it out next to this repo.")
  os.exit(1)
end
local add_ui_nvim = dofile((this_file:match("^(.*)/[^/]+$") or ".") .. "/resolve_ui_nvim.lua")
if not add_ui_nvim() then
  print("FAIL  cannot locate ui.nvim (a runtime dependency of replacer.nvim).")
  print("      Set $UI_NVIM_PATH, or check it out next to this repo.")
  os.exit(1)
end

-- Stub ui.kit.confirm BEFORE the adapters are ever require()d: both bind it
-- to a local upvalue at load time (`local confirm = require("ui.kit.confirm")`),
-- so patching the real module's `.open` field afterward would never be seen.
local answer_with
package.loaded["ui.kit.confirm"] = {
  open = function(opts)
    opts.on_answer(answer_with)
  end,
}

-- Deliberately block pickers.refine so every filter action in this suite
-- exercises the "not installed" warning path (common.new_refine() returns
-- nil) -- deterministically, regardless of whether pickers.nvim happens to
-- be on the runtimepath. common.new_refine() re-resolves this via a fresh
-- pcall(require, ...) on every call (not a load-time upvalue), so this can't
-- be set once and forgotten the way ui.kit.confirm above is -- but it also
-- means blocking it here is enough; no per-call re-stubbing needed. Without
-- this, running this suite with pickers.nvim actually on rtp (a real sibling
-- checkout, same as CI's own pickers.nvim job) would make refine_h non-nil,
-- and the filter action would call the real (unstubbed) vim.ui.select,
-- which blocks on stdin forever in headless mode -- refine_wiring.lua is
-- the suite that covers the "present" path, with vim.ui stubbed for it.
package.loaded["pickers.refine"] = nil
package.preload["pickers.refine"] = function()
  error("pickers.refine deliberately blocked in TESTS/pickers_backends.lua")
end

local pass, fail = 0, 0
local function check(name, cond, extra)
  if cond then
    pass = pass + 1
    print("PASS  " .. name)
  else
    fail = fail + 1
    print("FAIL  " .. name .. (extra and ("  -> " .. tostring(extra)) or ""))
  end
end

local tmp = vim.fn.tempname()
vim.fn.mkdir(tmp, "p")

local function write_file(path, content)
  local fh = assert(io.open(path, "w"))
  fh:write(content)
  fh:close()
end

--------------------------------------------------------------------------------
-- 1) replacer.pickers.fzf: candidate lines, id mapping, actions wiring
--------------------------------------------------------------------------------
do
  local fzf_calls = {}
  package.loaded["fzf-lua"] = {
    fzf_exec = function(source, opts)
      fzf_calls[#fzf_calls + 1] = { source = source, opts = opts }
    end,
  }
  -- Deliberately NOT stubbing fzf-lua.previewer / .providers.grep / .utils:
  -- their absence is a real scenario (fzf-lua's core module without those
  -- exact submodules on the path) and exercises run()'s own "optional
  -- enhancement missing" fallback (ctor/grep_fn stay nil, last_query stays
  -- unescaped).
  package.loaded["fzf-lua.previewer"] = nil
  package.loaded["fzf-lua.providers.grep"] = nil
  package.loaded["fzf-lua.utils"] = nil

  local fzfp = require("replacer.pickers.fzf")

  local file_a = tmp .. "/a.txt"
  local items = {
    { id = 1, path = file_a, lnum = 1, col0 = 0, old = "foo", line = "foo bar" },
    { id = 2, path = file_a, lnum = 2, col0 = 4, old = "foo", line = "baz foo" },
  }

  local applied = {}
  local function apply_func(chosen, new_text, write_changes, on_result)
    applied[#applied + 1] = { chosen = chosen, new_text = new_text, write_changes = write_changes }
    if on_result then
      on_result(1, #chosen)
    end
  end

  local base_cfg = { keymaps = {}, write_changes = true, literal = true, confirm_all = false }

  fzfp.run("foo", items, "bar", base_cfg, apply_func)
  check("fzf.run: calls fzf_exec exactly once", #fzf_calls == 1, #fzf_calls)

  local call1 = fzf_calls[1]
  check(
    "fzf.run: candidate line carries path:line:col + text",
    call1.source[1]:find(":1:1: foo bar", 1, true) ~= nil,
    call1.source[1]
  )
  check(
    "fzf.run: candidate carries a hidden \\tIDn tag",
    call1.source[1]:find("\tID1", 1, true) ~= nil and call1.source[2]:find("\tID2", 1, true) ~= nil,
    vim.inspect(call1.source)
  )
  check(
    "fzf.run: winopts.preview.hidden defaults to false (visible)",
    call1.opts.winopts.preview.hidden == false
  )

  -- default action: single selection resolves through idmap -> apply_func
  call1.opts.actions["default"]({ call1.source[1] })
  check(
    "fzf.actions.default: single selection applies the matching item",
    #applied == 1 and #applied[1].chosen == 1 and applied[1].chosen[1].id == 1,
    vim.inspect(applied)
  )

  -- default action: multi-selection resolves both
  call1.opts.actions["default"]({ call1.source[1], call1.source[2] })
  check(
    "fzf.actions.default: multi-selection applies every matching item",
    #applied == 2 and #applied[2].chosen == 2,
    vim.inspect(applied)
  )

  -- default action: an unresolvable id is silently skipped, no spurious call
  call1.opts.actions["default"]({ "nothing\tIDoes-not-exist" })
  check("fzf.actions.default: unresolvable id -> no apply_func call", #applied == 2)

  -- apply_all ("<C-a>" -> "ctrl-a" via to_fzf_key), confirm_all = false
  check(
    "fzf.actions: ctrl-a key present (to_fzf_key translated <C-a>)",
    call1.opts.actions["ctrl-a"] ~= nil
  )
  call1.opts.actions["ctrl-a"]()
  check(
    "fzf.actions.apply_all (confirm_all=false): applies every item directly",
    #applied == 3 and #applied[3].chosen == 2,
    vim.inspect(applied[3])
  )

  -- replace_and_reopen ("<C-r>" -> "ctrl-r"): applies the one item, then
  -- schedules a fresh run() with the rest.
  -- the key notes the row under the cursor, then accepts: fzf-lua runs the default action
  call1.opts.actions["ctrl-r"].fn({ call1.source[1] })
  call1.opts.actions["default"]({ call1.source[1] })
  check(
    "fzf.actions.reopen: applies the single selected item",
    #applied == 4 and applied[4].chosen[1].id == 1
  )
  vim.wait(200, function()
    return #fzf_calls >= 2
  end, 10)
  check("fzf.actions.reopen: schedules a fresh fzf_exec call", #fzf_calls == 2, #fzf_calls)
  if #fzf_calls == 2 then
    check(
      "fzf.actions.reopen: the reopened call carries only the remaining item",
      #fzf_calls[2].source == 1 and fzf_calls[2].source[1]:find("\tID2", 1, true) ~= nil,
      vim.inspect(fzf_calls[2].source)
    )
  end
end

--------------------------------------------------------------------------------
-- --checkpoint also holds for the picker's apply-all and a marked apply, not only for the ! form
--------------------------------------------------------------------------------
do
  local fzf_calls = {}
  package.loaded["fzf-lua"] = {
    fzf_exec = function(source, opts)
      fzf_calls[#fzf_calls + 1] = { source = source, opts = opts }
    end,
  }
  local snapshots = {}
  package.loaded["replacer.checkpoint"] = {
    before_apply = function(cfg, items)
      if cfg.checkpoint then
        snapshots[#snapshots + 1] = #items
      end
    end,
  }
  local fzfp = require("replacer.pickers.fzf")
  local items = {
    { id = 1, path = tmp .. "/a.txt", lnum = 1, col0 = 0, old = "foo", line = "foo" },
    { id = 2, path = tmp .. "/b.txt", lnum = 1, col0 = 0, old = "foo", line = "foo" },
  }
  for _, confirm_all in ipairs({ false, true }) do
    snapshots = {}
    fzfp.run(
      "foo",
      items,
      "bar",
      { keymaps = {}, write_changes = true, confirm_all = confirm_all, checkpoint = true },
      function() end
    )
    local call = fzf_calls[#fzf_calls]
    answer_with = true
    call.opts.actions["ctrl-a"]()
    call.opts.actions["default"]({ call.source[1], call.source[2] })
    call.opts.actions["default"]({ call.source[1] })
    check(
      "fzf checkpoint (confirm_all="
        .. tostring(confirm_all)
        .. "): apply-all and marked apply, not a single one",
      #snapshots == 2 and snapshots[1] == 2 and snapshots[2] == 2,
      vim.inspect(snapshots)
    )
  end
  package.loaded["replacer.checkpoint"] = nil
end

--------------------------------------------------------------------------------
-- 2) replacer.pickers.fzf: apply_all with confirm_all = true (real
--    ui.kit.confirm stub, both No and Yes), and the filter guard when
--    pickers.nvim is not on the runtimepath (deliberately not resolved in
--    this suite -- refine_wiring.lua already covers the present case).
--------------------------------------------------------------------------------
do
  local fzf_calls = {}
  package.loaded["fzf-lua"] = {
    fzf_exec = function(source, opts)
      fzf_calls[#fzf_calls + 1] = { source = source, opts = opts }
    end,
  }
  local fzfp = require("replacer.pickers.fzf")

  local items = {
    { id = 1, path = tmp .. "/a.txt", lnum = 1, col0 = 0, old = "foo", line = "foo bar" },
  }
  local applied = {}
  local function apply_func(chosen)
    applied[#applied + 1] = chosen
  end

  fzfp.run(
    "foo",
    items,
    "bar",
    { keymaps = {}, write_changes = true, confirm_all = true },
    apply_func
  )
  local call = fzf_calls[#fzf_calls]

  answer_with = false
  call.opts.actions["ctrl-a"]()
  check("fzf.actions.apply_all (confirm_all=true, answer=No): does not apply", #applied == 0)

  answer_with = true
  call.opts.actions["ctrl-a"]()
  check(
    "fzf.actions.apply_all (confirm_all=true, answer=Yes): applies through the real confirm flow",
    #applied == 1 and #applied[1] == 1
  )

  -- filter: pickers.nvim absent in this suite -> refine_h is nil -> warns
  -- instead of erroring.
  local notify = require("replacer.util.notify")
  local warnings = {}
  local orig_warn = notify.warn
  notify.warn = function(msg)
    warnings[#warnings + 1] = msg
  end
  call.opts.actions["ctrl-f"]()
  notify.warn = orig_warn
  check(
    "fzf.actions.filter: warns (not errors) when pickers.nvim is unavailable",
    #warnings == 1 and warnings[1]:find("pickers.nvim", 1, true) ~= nil,
    vim.inspect(warnings)
  )
end

--------------------------------------------------------------------------------
-- 3) replacer.pickers.fzf: to_fzf_key translation via custom keymaps, and
--    winopts.preview.hidden is preserved (not clobbered) when cfg.fzf sets it.
--------------------------------------------------------------------------------
do
  local fzf_calls = {}
  package.loaded["fzf-lua"] = {
    fzf_exec = function(source, opts)
      fzf_calls[#fzf_calls + 1] = { source = source, opts = opts }
    end,
  }
  local fzfp = require("replacer.pickers.fzf")

  local items = { { id = 1, path = tmp .. "/a.txt", lnum = 1, col0 = 0, old = "x", line = "x" } }
  local cfg = {
    keymaps = {
      apply_all = "<M-a>",
      replace_and_reopen = "<CR>",
      toggle_select = "<C-t>",
      toggle_select_prev = "<C-o>",
    },
    write_changes = true,
    fzf = { winopts = { preview = { hidden = true } } },
  }
  fzfp.run("x", items, "y", cfg, function() end)
  local call = fzf_calls[#fzf_calls]

  check("to_fzf_key: <M-a> -> alt-a", call.opts.actions["alt-a"] ~= nil)
  check(
    "to_fzf_key: bare <CR> hits the 'cr' -> 'enter' special case, not the generic gsub",
    call.opts.actions["enter"] ~= nil
  )
  -- fzf-lua builds `--bind` from `keymap.fzf` and overwrites `fzf_opts["--bind"]`
  local fzf_keys = (call.opts.keymap or {}).fzf or {}
  check(
    "fzf.run: remapped selection keys reach fzf through keymap.fzf",
    fzf_keys["ctrl-t"] == "toggle+down" and fzf_keys["ctrl-o"] == "toggle+up",
    vim.inspect(call.opts.keymap)
  )
  check(
    "fzf.run: cfg.fzf.winopts.preview.hidden overrides the default (stays true)",
    call.opts.winopts.preview.hidden == true
  )

  -- The previewer names the span of the match: fzf-lua alone marks what was typed into fzf, or one character.
  local Base = {}
  Base.__index = Base
  function Base:extend()
    return setmetatable({ super = self }, self)
  end
  function Base.parse_entry(_, entry_str)
    return { path = entry_str:match("^[^:]+"), line = 1, col = 1 }
  end
  package.loaded["fzf-lua.previewer"] = {
    builtin = {
      buffer_or_file = function()
        return Base
      end,
    },
  }
  local span_items =
    { { id = 7, path = tmp .. "/a.txt", lnum = 3, col0 = 4, old = "needle", line = "the needle" } }
  fzfp.run("needle", span_items, "y", { write_changes = true }, function() end)
  local span_call = fzf_calls[#fzf_calls]
  local previewer = span_call.opts.previewer._ctor()
  local entry = previewer:parse_entry(span_call.source[1])
  check(
    "fzf preview: the entry carries the whole match and its highlight group",
    entry.end_line == 3 and entry.end_col == 11 and entry.hlgroup == "ReplacerTarget",
    vim.inspect(entry)
  )
  check("fzf preview: the official previewer's own fields stay", entry.line == 1 and entry.col == 1)
  package.loaded["fzf-lua.previewer"] = nil

  -- on_create: real wiring (terminal-mode <Esc>, nice_quit, which-key labels)
  -- against the actual current window/buffer -- no floating window of its
  -- own, so this is safe to run for real rather than stub away.
  local ok_create = pcall(call.opts.winopts.on_create)
  check("fzf.run: winopts.on_create runs against the real current window without error", ok_create)
end

--------------------------------------------------------------------------------
-- 4) replacer.pickers.telescope: entry_maker, previewer highlight math,
--    and every attach_mappings action -- with telescope's own submodules
--    stubbed (this plugin's wiring, not telescope's rendering, is under
--    test) instead of a live floating picker.
--------------------------------------------------------------------------------
-- The stubbed keys of the Telescope sections are pressed as in the insert mode of its prompt; a headless script
-- itself is in normal mode, where every write asks.
local stub_mode = "i"
vim.api.nvim_get_mode = function()
  return { mode = stub_mode, blocking = false }
end

do
  local picker_calls = {}
  local action_counts = { closed = 0, toggled = 0, moved_next = 0, moved_prev = 0 }
  local captured_default_action

  package.loaded["telescope"] = {}
  package.loaded["telescope.pickers"] = {
    new = function(_theme_opts, spec)
      local picker_obj = {
        __spec = spec,
        prompt_border = { change_title = function() end },
      }
      picker_obj.find = function(self)
        local maps = {}
        local map = function(mode, key, fn)
          maps[key] = maps[key] or {}
          maps[key][mode] = fn
        end
        spec.attach_mappings(9999, map)
        self.__maps = maps
      end
      picker_calls[#picker_calls + 1] = picker_obj
      return picker_obj
    end,
  }
  package.loaded["telescope.finders"] = {
    new_table = function(o)
      return { __results = o.results, __entry_maker = o.entry_maker }
    end,
  }
  local preview_buf = vim.api.nvim_create_buf(false, true)
  package.loaded["telescope.previewers"] = {
    new_buffer_previewer = function(o)
      return { state = { bufnr = preview_buf }, define_preview = o.define_preview }
    end,
  }
  package.loaded["telescope.config"] = {
    values = {
      generic_sorter = function()
        return {}
      end,
    },
  }
  package.loaded["telescope.actions"] = {
    select_default = {
      replace = function(_, fn)
        captured_default_action = fn
      end,
    },
    close = function()
      action_counts.closed = action_counts.closed + 1
    end,
    toggle_selection = function()
      action_counts.toggled = action_counts.toggled + 1
    end,
    move_selection_worse = function()
      action_counts.moved_next = action_counts.moved_next + 1
    end,
    move_selection_better = function()
      action_counts.moved_prev = action_counts.moved_prev + 1
    end,
  }
  -- Like Telescope: the picker knows its own selection, and one global entry
  -- is shared by all pickers (left over from the last one until this one has
  -- selected something).
  local fake_selected_entry, fake_global_entry
  local fake_multi = {}
  package.loaded["telescope.actions.state"] = {
    get_selected_entry = function()
      return fake_selected_entry or fake_global_entry
    end,
    get_current_picker = function()
      return {
        get_selection = function()
          return fake_selected_entry
        end,
        get_multi_selection = function()
          return fake_multi
        end,
      }
    end,
  }

  local telescopep = require("replacer.pickers.telescope")

  local preview_file = tmp .. "/preview.txt"
  write_file(preview_file, "line 1\nline 2\nline 3\n")

  local item1 = { id = 1, path = preview_file, lnum = 2, col0 = 0, old = "line", line = "line 2" }
  local item2 = { id = 2, path = preview_file, lnum = 3, col0 = 0, old = "line", line = "line 3" }
  local items = { item1, item2 }

  local applied = {}
  local function apply_func(chosen, _, _, on_result)
    applied[#applied + 1] = chosen
    on_result(1, #chosen)
  end

  telescopep.run(items, "new", { keymaps = {}, write_changes = true, _old_len = 4 }, apply_func)
  check("telescope.run: creates exactly one picker", #picker_calls == 1, #picker_calls)
  local p1 = picker_calls[1]

  -- entry_maker
  local entry = p1.__spec.finder.__entry_maker(item1)
  check(
    "telescope.entry_maker: display/ordinal/value are populated",
    entry.value == item1
      and entry.display:find("line 2", 1, true) ~= nil
      and entry.ordinal == vim.fn.fnamemodify(item1.path, ":.") .. ":2:1: line 2"
      and entry.filename == item1.path
      and entry.lnum == 2
      and entry.col == 1
      and entry.text == "line 2",
    vim.inspect(entry)
  )

  -- previewer: no selection
  local prev = p1.__spec.previewer
  prev.define_preview(prev, nil)
  local lines_nosel = vim.api.nvim_buf_get_lines(preview_buf, 0, -1, false)
  check("telescope.previewer: no selection -> '[no selection]'", lines_nosel[1] == "[no selection]")

  -- previewer: real selection, cfg._old_len > 0 -> extmark highlight
  local pns = vim.api.nvim_create_namespace("replacer_preview")
  prev.define_preview(prev, { value = item1 })
  local marks = vim.api.nvim_buf_get_extmarks(preview_buf, pns, 0, -1, {})
  check(
    "telescope.previewer: cfg._old_len > 0 -> highlight extmark is set",
    #marks == 1,
    vim.inspect(marks)
  )

  -- apply_selected_or_one: no selection -> no-op
  fake_selected_entry = nil
  captured_default_action()
  check("telescope.apply_selected_or_one: nil selection -> no apply_func call", #applied == 0)

  -- a key before the results are listed: the global entry is the last picker's
  fake_global_entry = { value = { id = 1, path = tmp .. "/other.txt", lnum = 1, col0 = 0 } }
  captured_default_action()
  check("telescope <CR>: an entry of the previous picker is not applied", #applied == 0)
  p1.__maps["<C-r>"]["i"]()
  check("telescope <C-r>: an entry of the previous picker is not applied", #applied == 0)
  check("telescope: ... and the picker stays open", action_counts.closed == 0)

  -- apply_selected_or_one: single selection (empty multi-selection)
  fake_selected_entry = { value = item1 }
  captured_default_action()
  check(
    "telescope.apply_selected_or_one: single selection applies exactly that item",
    #applied == 1 and #applied[1] == 1 and applied[1][1].id == 1,
    vim.inspect(applied)
  )

  -- apply_selected_or_one: multi-selection applies every selected entry
  fake_multi = { { value = item1 }, { value = item2 } }
  captured_default_action()
  check(
    "telescope.apply_selected_or_one: multi-selection applies every selected item",
    #applied == 2 and #applied[2] == 2,
    vim.inspect(applied[2])
  )

  -- toggle_select / toggle_select_prev (default <Tab>/<S-Tab>)
  p1.__maps["<Tab>"]["i"]()
  check(
    "telescope.toggle_select: toggles and moves to the next entry of the list",
    action_counts.toggled == 1 and action_counts.moved_next == 1
  )
  p1.__maps["<S-Tab>"]["i"]()
  check(
    "telescope.toggle_select_prev: toggles and moves to the previous entry of the list",
    action_counts.toggled == 2 and action_counts.moved_prev == 1
  )

  -- apply_all (<C-a>): confirm_all falsy -> applies directly
  p1.__maps["<C-a>"]["i"]()
  check(
    "telescope.apply_all (confirm_all unset): applies every item directly",
    #applied == 3 and #applied[3] == 2
  )

  -- filter (<C-f>): pickers.nvim absent in this suite -> warns
  local notify = require("replacer.util.notify")
  local warnings = {}
  local orig_warn = notify.warn
  notify.warn = function(msg)
    warnings[#warnings + 1] = msg
  end
  p1.__maps["<C-f>"]["i"]()
  notify.warn = orig_warn
  check(
    "telescope.filter: warns (not errors) when pickers.nvim is unavailable",
    #warnings == 1 and warnings[1]:find("pickers.nvim", 1, true) ~= nil,
    vim.inspect(warnings)
  )

  -- replace_and_reopen (<C-r>): applies the selected item, then schedules a
  -- fresh run() (a fresh picker) with the rest.
  fake_selected_entry = { value = item1 }
  p1.__maps["<C-r>"]["i"]()
  check(
    "telescope.replace_and_reopen: applies the single selected item",
    #applied == 4 and #applied[4] == 1 and applied[4][1].id == 1
  )
  vim.wait(200, function()
    return #picker_calls >= 2
  end, 10)
  check("telescope.replace_and_reopen: schedules a fresh picker", #picker_calls == 2, #picker_calls)
  if #picker_calls == 2 then
    check(
      "telescope.replace_and_reopen: the reopened picker carries only the remaining item",
      #picker_calls[2].__spec.finder.__results == 1
        and picker_calls[2].__spec.finder.__results[1].id == 2,
      vim.inspect(picker_calls[2].__spec.finder.__results)
    )
  end
end

--------------------------------------------------------------------------------
-- 5) replacer.pickers.telescope: apply_all with confirm_all = true (the
--    real ui.kit.confirm stub, both No and Yes) -- isolated from section 4
--    so its picker/action counters stay simple.
--------------------------------------------------------------------------------
do
  local picker_calls = {}
  package.loaded["telescope"] = {}
  package.loaded["telescope.pickers"] = {
    new = function(_theme_opts, spec)
      local picker_obj = { __spec = spec, prompt_border = { change_title = function() end } }
      picker_obj.find = function(self)
        local maps = {}
        spec.attach_mappings(9999, function(mode, key, fn)
          maps[key] = maps[key] or {}
          maps[key][mode] = fn
        end)
        self.__maps = maps
      end
      picker_calls[#picker_calls + 1] = picker_obj
      return picker_obj
    end,
  }
  package.loaded["telescope.finders"] = {
    new_table = function(o)
      return { __results = o.results, __entry_maker = o.entry_maker }
    end,
  }
  package.loaded["telescope.previewers"] = {
    new_buffer_previewer = function(o)
      return {
        state = { bufnr = vim.api.nvim_create_buf(false, true) },
        define_preview = o.define_preview,
      }
    end,
  }
  package.loaded["telescope.config"] = {
    values = {
      generic_sorter = function()
        return {}
      end,
    },
  }
  package.loaded["telescope.actions"] = {
    select_default = { replace = function() end },
    close = function() end,
    toggle_selection = function() end,
    move_selection_worse = function() end,
    move_selection_better = function() end,
  }
  package.loaded["telescope.actions.state"] = {
    get_selected_entry = function()
      return nil
    end,
    get_current_picker = function()
      return nil
    end,
  }

  -- Already require()d in section 4 -- run() re-resolves telescope.pickers
  -- etc. via pcall(require, ...) on every call, so the fresh stubs set above
  -- take effect without needing to reload this module itself.
  local telescopep = require("replacer.pickers.telescope")

  local items = { { id = 1, path = tmp .. "/a.txt", lnum = 1, col0 = 0, old = "x", line = "x" } }
  local applied = {}
  telescopep.run(
    items,
    "y",
    { keymaps = {}, write_changes = true, confirm_all = true },
    function(chosen)
      applied[#applied + 1] = chosen
    end
  )
  local p1 = picker_calls[1]

  answer_with = false
  p1.__maps["<C-a>"]["i"]()
  check("telescope.apply_all (confirm_all=true, answer=No): does not apply", #applied == 0)

  answer_with = true
  local snapshots = {}
  local real_checkpoint = package.loaded["replacer.checkpoint"]
  package.loaded["replacer.checkpoint"] = {
    before_apply = function(_, chosen)
      snapshots[#snapshots + 1] = #chosen
    end,
  }
  p1.__maps["<C-a>"]["i"]()
  package.loaded["replacer.checkpoint"] = real_checkpoint
  check(
    "telescope.apply_all: asks for the checkpoint before it applies",
    #snapshots == 1,
    vim.inspect(snapshots)
  )
  check(
    "telescope.apply_all (confirm_all=true, answer=Yes): applies through the real confirm flow",
    #applied == 1 and #applied[1] == 1
  )

  -- the same keys in Telescope's normal mode ask also with confirm_all off
  stub_mode = "n"
  telescopep.run(
    items,
    "y",
    { keymaps = {}, write_changes = true, confirm_all = false },
    function(chosen)
      applied[#applied + 1] = chosen
    end
  )
  local p2 = picker_calls[#picker_calls]
  answer_with = false
  p2.__maps["<C-a>"]["n"]()
  check("telescope normal mode: <C-a> asks, answer=No applies nothing", #applied == 1, #applied)
  stub_mode = "i"
end

--------------------------------------------------------------------------------
-- 6) replacer.pickers.fzf: session end signal (rstate.on_close) -- what
--    --confirm-per-file's "Only some" waits for before it asks about the next
--    file. It fires once the window is gone AND whatever the action started
--    (apply, confirm, reopen) is over; never while a picker of the session is
--    still open.
--------------------------------------------------------------------------------
do
  local fzf_calls = {}
  package.loaded["fzf-lua"] = {
    fzf_exec = function(source, opts)
      fzf_calls[#fzf_calls + 1] = { source = source, opts = opts }
    end,
  }
  local fzfp = require("replacer.pickers.fzf")

  local items = {
    { id = 1, path = tmp .. "/a.txt", lnum = 1, col0 = 0, old = "foo", line = "foo" },
    { id = 2, path = tmp .. "/a.txt", lnum = 2, col0 = 0, old = "foo", line = "foo" },
  }
  local pending = {}
  local function slow_apply(_chosen, _new, _write, on_result)
    pending[#pending + 1] = on_result
  end
  local cfg = { keymaps = {}, write_changes = true, confirm_all = false }

  local function settle()
    vim.wait(50, function()
      return false
    end, 5)
  end

  -- without on_close nothing is hooked (the plain picker path is unchanged)
  fzfp.run("foo", items, "bar", cfg, slow_apply)
  check(
    "fzf session: no on_close given -> winopts.on_close stays unset",
    fzf_calls[#fzf_calls].opts.winopts.on_close == nil
  )

  -- quit: window closes, no action runs
  local closes = 0
  local function on_close()
    closes = closes + 1
  end
  fzfp.run("foo", items, "bar", cfg, slow_apply, { on_close = on_close })
  local c = fzf_calls[#fzf_calls]
  c.opts.winopts.on_close()
  settle()
  check("fzf session: quit -> on_close fires once", closes == 1, closes)

  -- default action: window closes first, then the apply; ends when it settles
  closes = 0
  fzfp.run("foo", items, "bar", cfg, slow_apply, { on_close = on_close })
  c = fzf_calls[#fzf_calls]
  c.opts.winopts.on_close()
  c.opts.actions["default"]({ c.source[1] })
  settle()
  check("fzf session: apply still running -> on_close not yet fired", closes == 0, closes)
  pending[#pending](1, 1)
  settle()
  check("fzf session: apply settled -> on_close fires once", closes == 1, closes)

  -- replace_and_reopen: the session goes on in the reopened picker
  closes = 0
  fzfp.run("foo", items, "bar", cfg, slow_apply, { on_close = on_close })
  c = fzf_calls[#fzf_calls]
  local n_before = #fzf_calls
  c.opts.winopts.on_close()
  c.opts.actions["ctrl-r"].fn({ c.source[1] })
  c.opts.actions["default"]({ c.source[1] })
  pending[#pending](1, 1)
  vim.wait(200, function()
    return #fzf_calls > n_before
  end, 5)
  settle()
  check("fzf session: reopen -> a second picker opens", #fzf_calls == n_before + 1)
  check("fzf session: reopen -> on_close not fired while it is open", closes == 0, closes)
  fzf_calls[#fzf_calls].opts.winopts.on_close()
  settle()
  check("fzf session: the reopened picker closes -> on_close fires once", closes == 1, closes)

  -- the apply asked something and was told no: the session is over, and says why
  local told
  fzfp.run("foo", items, "bar", cfg, slow_apply, {
    on_close = function(cancelled)
      told = cancelled
    end,
  })
  c = fzf_calls[#fzf_calls]
  n_before = #fzf_calls
  c.opts.winopts.on_close()
  c.opts.actions["ctrl-r"].fn({ c.source[1] })
  c.opts.actions["default"]({ c.source[1] })
  pending[#pending](0, 0, true)
  settle()
  check(
    "fzf session: reopen, cancelled -> no second picker, on_close hears of it",
    told == true and #fzf_calls == n_before,
    { told, #fzf_calls - n_before }
  )

  -- apply_all behind a confirm that is answered No
  closes = 0
  answer_with = false
  fzfp.run(
    "foo",
    items,
    "bar",
    { keymaps = {}, write_changes = true, confirm_all = true },
    slow_apply,
    { on_close = on_close }
  )
  c = fzf_calls[#fzf_calls]
  c.opts.winopts.on_close()
  c.opts.actions["ctrl-a"]()
  settle()
  check("fzf session: confirm answered No -> on_close fires once", closes == 1, closes)

  -- the quit key closes the window directly (nice_quit): WinClosed covers it
  closes = 0
  fzfp.run("foo", items, "bar", cfg, slow_apply, { on_close = on_close })
  c = fzf_calls[#fzf_calls]
  vim.cmd("split")
  local win = vim.api.nvim_get_current_win()
  c.opts.winopts.on_create()
  vim.api.nvim_win_close(win, true)
  settle()
  check("fzf session: window closed directly -> on_close fires once", closes == 1, closes)
end

--------------------------------------------------------------------------------
-- 7) replacer.pickers.telescope: session end signal (rstate.on_close), with a
--    real prompt buffer that the stubbed actions.close wipes the way
--    Telescope does (on a later tick).
--------------------------------------------------------------------------------
do
  local picker_calls = {}
  local default_action
  package.loaded["telescope"] = {}
  package.loaded["telescope.pickers"] = {
    new = function(_theme_opts, spec)
      local picker_obj = { __spec = spec, prompt_border = { change_title = function() end } }
      picker_obj.find = function(self)
        local maps = {}
        self.__buf = vim.api.nvim_create_buf(false, true)
        spec.attach_mappings(self.__buf, function(mode, key, fn)
          maps[key] = maps[key] or {}
          maps[key][mode] = fn
        end)
        self.__maps = maps
      end
      picker_calls[#picker_calls + 1] = picker_obj
      return picker_obj
    end,
  }
  package.loaded["telescope.finders"] = {
    new_table = function(o)
      return { __results = o.results, __entry_maker = o.entry_maker }
    end,
  }
  package.loaded["telescope.previewers"] = {
    new_buffer_previewer = function(o)
      return {
        state = { bufnr = vim.api.nvim_create_buf(false, true) },
        define_preview = o.define_preview,
      }
    end,
  }
  package.loaded["telescope.config"] = {
    values = {
      generic_sorter = function()
        return {}
      end,
    },
  }
  package.loaded["telescope.actions"] = {
    select_default = {
      replace = function(_, fn)
        default_action = fn
      end,
    },
    -- Like Telescope's layout:unmount(): the windows close at once, the
    -- prompt buffer is deleted on a later tick (vim.schedule) -- so its
    -- BufWipeout lands after anything the action itself scheduled, e.g. a
    -- replace_and_reopen's run().
    close = function(bufnr)
      vim.schedule(function()
        pcall(vim.api.nvim_buf_delete, bufnr, { force = true })
      end)
    end,
    toggle_selection = function() end,
    move_selection_worse = function() end,
    move_selection_better = function() end,
  }
  local selected
  package.loaded["telescope.actions.state"] = {
    get_current_picker = function()
      return {
        get_selection = function()
          return selected
        end,
        get_multi_selection = function()
          return {}
        end,
      }
    end,
  }
  local telescopep = require("replacer.pickers.telescope")

  local items = {
    { id = 1, path = tmp .. "/a.txt", lnum = 1, col0 = 0, old = "x", line = "x" },
    { id = 2, path = tmp .. "/a.txt", lnum = 2, col0 = 0, old = "x", line = "x" },
  }
  local pending = {}
  local function slow_apply(_chosen, _new, _write, on_result)
    pending[#pending + 1] = on_result
  end
  local cfg = { keymaps = {}, write_changes = true, confirm_all = false }
  local closes = 0
  local function on_close()
    closes = closes + 1
  end
  local function settle()
    vim.wait(50, function()
      return false
    end, 5)
  end

  -- quit key (normal mode) -> actions.close -> prompt buffer wiped
  telescopep.run(items, "y", cfg, slow_apply, { on_close = on_close })
  local p = picker_calls[#picker_calls]
  p.__maps["<Esc>"]["n"](p.__buf)
  settle()
  check("telescope session: quit -> on_close fires once", closes == 1, closes)

  -- <CR> on one entry: ends when its apply settles
  closes = 0
  telescopep.run(items, "y", cfg, slow_apply, { on_close = on_close })
  selected = { value = items[1] }
  default_action()
  settle()
  check("telescope session: apply still running -> on_close not yet fired", closes == 0, closes)
  pending[#pending](1, 1)
  settle()
  check("telescope session: apply settled -> on_close fires once", closes == 1, closes)

  -- replace_and_reopen: the session goes on in the reopened picker
  closes = 0
  telescopep.run(items, "y", cfg, slow_apply, { on_close = on_close })
  p = picker_calls[#picker_calls]
  local n_before = #picker_calls
  selected = { value = items[1] }
  p.__maps["<C-r>"]["i"]()
  pending[#pending](1, 1)
  vim.wait(200, function()
    return #picker_calls > n_before
  end, 5)
  settle()
  check("telescope session: reopen -> a second picker opens", #picker_calls == n_before + 1)
  check("telescope session: reopen -> on_close not fired while it is open", closes == 0, closes)
  p = picker_calls[#picker_calls]
  p.__maps["<Esc>"]["n"](p.__buf)
  settle()
  check("telescope session: the reopened picker closes -> on_close fires once", closes == 1, closes)

  -- the apply asked something and was told no: the session is over, and says why
  local told
  telescopep.run(items, "y", cfg, slow_apply, {
    on_close = function(cancelled)
      told = cancelled
    end,
  })
  p = picker_calls[#picker_calls]
  n_before = #picker_calls
  p.__maps["<C-r>"]["i"]()
  pending[#pending](0, 0, true)
  settle()
  check(
    "telescope session: reopen, cancelled -> no second picker, on_close hears of it",
    told == true and #picker_calls == n_before,
    { told, #picker_calls - n_before }
  )
end

--------------------------------------------------------------------------------
-- <C-r> with marked rows: the row under the cursor, not the first marked one
--------------------------------------------------------------------------------
do
  local applied = {}
  local function apply_func(chosen, _, _, on_result)
    applied[#applied + 1] = chosen
    if on_result then
      on_result(1, #chosen)
    end
  end
  local items = {}
  for i = 1, 3 do
    items[i] =
      { id = i, path = tmp .. "/a.txt", lnum = i, col0 = 0, old = "foo", line = "foo " .. i }
  end
  local call
  package.loaded["fzf-lua"] = {
    fzf_exec = function(source, opts)
      call = { source = source, opts = opts }
    end,
  }
  local fzfp = require("replacer.pickers.fzf")
  fzfp.run("foo", items, "bar", { keymaps = {}, confirm_all = false }, apply_func)
  local reopen = call.opts.actions["ctrl-r"]
  if type(reopen) == "table" then
    reopen.fn({ call.source[3] }) -- the cursor's row
    call.opts.actions["default"]({ call.source[3] }) -- the marks are dropped before the accept
  else
    reopen({ call.source[1] })
  end
  check(
    "fzf.reopen with marks: applies the row under the cursor",
    #applied == 1 and #applied[1] == 1 and applied[1][1].id == 3,
    vim.inspect(applied)
  )
  vim.wait(100)
end

--------------------------------------------------------------------------------
-- <M-a> then <CR>: asks before it writes every match
--------------------------------------------------------------------------------
do
  local applied = {}
  local function apply_func(chosen, _, _, on_result)
    applied[#applied + 1] = chosen
    if on_result then
      on_result(1, #chosen)
    end
  end
  local items = {}
  for i = 1, 3 do
    items[i] =
      { id = i, path = tmp .. "/a.txt", lnum = i, col0 = 0, old = "foo", line = "foo " .. i }
  end
  local call
  package.loaded["fzf-lua"] = {
    fzf_exec = function(source, opts)
      call = { source = source, opts = opts }
    end,
  }
  local fzfp = require("replacer.pickers.fzf")
  fzfp.run("foo", items, "bar", { keymaps = {}, confirm_all = true }, apply_func)
  local all = { call.source[1], call.source[2], call.source[3] }
  answer_with = false
  call.opts.actions["default"](all)
  check("fzf.default, every row: asks, and no writes nothing", #applied == 0, vim.inspect(applied))
  answer_with = true
  call.opts.actions["default"](all)
  check("fzf.default, every row: yes applies them", #applied == 1 and #applied[1] == 3)
  answer_with = false
  call.opts.actions["default"]({ all[1], all[2] })
  check("fzf.default, two of three marked by hand: no question", #applied == 2 and #applied[2] == 2)
  local alt_a = call.opts.actions["alt-a"]
  check("fzf.actions: alt-a keeps toggle-all and notes it", alt_a and alt_a.prefix == "toggle-all")
  if alt_a then
    alt_a.fn()
    call.opts.actions["default"]({ all[1], all[2] })
    check("fzf.default after alt-a, a part of the list: asks too", #applied == 2, #applied)
  end
  answer_with = nil

  fzfp.run("foo", items, "bar", { keymaps = {}, confirm_all = false }, apply_func)
  local before = #applied
  call.opts.actions["default"](all)
  check("fzf.default, confirm_all off: no question", #applied == before + 1)
  fzfp.run(
    "foo",
    items,
    "bar",
    { keymaps = {}, fzf = { keymap = { fzf = { ["alt-a"] = "ignore" } } } },
    apply_func
  )
  check(
    "fzf.actions: alt-a bound to something else is left alone",
    call.opts.actions["alt-a"] == nil
  )
end

--------------------------------------------------------------------------------
-- <CR> while the query matches nothing: the marked rows are not on screen
--------------------------------------------------------------------------------
do
  local applied = {}
  local function apply_func(chosen, _, _, on_result)
    applied[#applied + 1] = chosen
    if on_result then
      on_result(1, #chosen)
    end
  end
  local items = {}
  for i = 1, 3 do
    items[i] =
      { id = i, path = tmp .. "/a.txt", lnum = i, col0 = 0, old = "foo", line = "foo " .. i }
  end
  local call
  package.loaded["fzf-lua"] = {
    fzf_exec = function(source, opts)
      call = { source = source, opts = opts }
    end,
  }
  local fzfp = require("replacer.pickers.fzf")
  fzfp.run("foo", items, "bar", { keymaps = {}, confirm_all = false }, apply_func)
  local system, asked = vim.system, nil
  local code = 1
  ---@diagnostic disable-next-line: duplicate-set-field
  vim.system = function(cmd)
    asked = cmd
    return {
      wait = function()
        return { code = code }
      end,
    }
  end
  call.opts.actions["default"]({ call.source[1] }, { last_query = "zzzz" })
  check("fzf.default, query matches nothing: writes nothing", #applied == 0, vim.inspect(applied))
  check("fzf.default: fzf itself is asked", asked ~= nil and vim.tbl_contains(asked, "--filter"))
  code = 0
  call.opts.actions["default"]({ call.source[1] }, { last_query = "foo" })
  check("fzf.default, query matches a row: writes as before", #applied == 1)
  vim.system = system
end

--------------------------------------------------------------------------------
-- <C-r> when the note of the cursor's row does not arrive: no marked row is written
--------------------------------------------------------------------------------
do
  local applied = {}
  local function apply_func(chosen)
    for _, it in ipairs(chosen) do
      applied[#applied + 1] = it.id
    end
  end
  local items = {}
  for i = 1, 3 do
    items[i] =
      { id = i, path = tmp .. "/a.txt", lnum = i, col0 = 0, old = "foo", line = "foo " .. i }
  end
  local call
  package.loaded["fzf-lua"] = {
    fzf_exec = function(source, opts)
      call = { source = source, opts = opts }
    end,
  }
  local fzfp = require("replacer.pickers.fzf")

  -- What fzf does with the key: the marks of rows 1 and 2 stay unless the chain clears them, then `accept`
  -- hands over the marks, or the cursor's row (3) when there are none. "deselect-all" leaves a hidden mark.
  local function accepted(hidden_marks)
    local chain = call.opts.actions["ctrl-r"].postfix
    local cleared = chain:find("clear-selection", 1, true) ~= nil
      or (not hidden_marks and chain:find("deselect-all", 1, true) ~= nil)
    return cleared and { call.source[3] } or { call.source[1], call.source[2] }
  end
  for _, hidden in ipairs({ false, true }) do
    fzfp.run("foo", items, "bar", { keymaps = {}, confirm_all = false }, apply_func)
    applied = {}
    call.opts.actions["default"](accepted(hidden)) -- the note never came
    check(
      "fzf.reopen without its note"
        .. (hidden and ", marks hidden" or "")
        .. ": writes no marked row",
      vim.deep_equal(applied, { 3 }),
      vim.inspect(applied)
    )
  end

  for name, rows in pairs({
    ["another row"] = { 1 },
    ["several rows"] = { 1, 3 },
    ["no row"] = {},
  }) do
    fzfp.run("foo", items, "bar", { keymaps = {}, confirm_all = false }, apply_func)
    applied = {}
    call.opts.actions["ctrl-r"].fn({ call.source[3] })
    call.opts.actions["default"](vim.tbl_map(function(i)
      return call.source[i]
    end, rows))
    check(
      "fzf.reopen, fzf accepts " .. name .. " than noted: writes nothing",
      #applied == 0,
      vim.inspect(applied)
    )
  end

  fzfp.run("foo", items, "bar", { keymaps = {}, fzf = { fzf_bin = "/usr/bin/sk" } }, apply_func)
  check(
    "fzf.reopen with skim: its own action to drop the marks",
    call.opts.actions["ctrl-r"].postfix == "+deselect-all+accept",
    call.opts.actions["ctrl-r"].postfix
  )
  vim.wait(100)
end

print(string.format("\n=== %d passed, %d failed ===", pass, fail))
if fail > 0 then
  vim.cmd("cquit 1")
end
