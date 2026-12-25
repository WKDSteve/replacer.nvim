-- `<C-f>` in the real telescope picker when `vim.ui.select` is a float (here ui.nvim's `vim_ui`): the float takes
-- the focus, Telescope closes a picker that loses it, so the filter has to open the picker again. Also checked: the
-- files stay as they are while filtering, and the run ends exactly once (`User ReplacerDone`). Needs telescope.nvim,
-- plenary.nvim and pickers.nvim (`pickers.refine`): a reported skip without them.
return {
  id = "replacer.replace-picker-filter",
  title = "replacer.nvim: <C-f> with a floating vim.ui.select filters and keeps a picker",
  sizes = { { rows = 40, cols = 130 } },
  limits = { wait = 20000 },
  requires = {
    {
      lua = [[dofile("TESTS/sheets/_plugins.lua").has("telescope.nvim", "plenary.nvim", "pickers.nvim")]],
      reason = "telescope.nvim, plenary.nvim or pickers.nvim is not installed",
    },
  },
  steps = {
    {
      lua = [[dofile("TESTS/sheets/_plugins.lua").add("telescope.nvim", "plenary.nvim", "pickers.nvim")
      dofile(vim.fn.getcwd() .. "/TESTS/sheets/_helpers.lua")
      require("ui.vim_ui").enable()
      _G.picker_project()
      _G.before = _G.files()
      _G.ended = 0
      vim.api.nvim_create_autocmd("User", {
        pattern = "ReplacerDone",
        callback = function()
          _G.ended = _G.ended + 1
        end,
      })
      require("replacer").setup({ engine = "telescope", deps_popup = false })]],
      note = "three files with five matches, vim.ui through the kit",
    },

    { keys = ":Replace foo bar cwd<CR>" },
    { wait = [[_G.rows_with("5 / 5") == 1]] },
    { input = "<C-f>" },
    { wait = [[_G.rows_with("content contains") >= 1]], note = "the filter menu is a float" },
    { input = "<CR>", note = "the first entry: content contains" },
    { wait = [[_G.rows_with("content contains (/") >= 1]] },
    { steady = 300, timeout = 5000 },
    { input = "zucchini<CR>" },
    {
      wait = [[_G.rows_with("content~zucchini (2/5)") == 1 and _G.rows_with("2 / 2") == 1]],
      note = "a picker with the filtered list",
    },
    {
      expect = [[_G.files() == _G.before and _G.ended == 0]],
      note = "nothing written, the run goes on",
    },
    { input = "<Esc><Esc>" },
    { wait = [[not _G.floating() and _G.ended == 1]], note = "closing it ends the run" },
    { steady = 500, timeout = 5000 },
    { expect = [[_G.ended == 1]], note = "exactly once" },

    { lua = "_G.ended = 0" },
    { keys = ":Replace foo bar cwd<CR>" },
    { wait = [[_G.rows_with("5 / 5") == 1]] },
    { input = "walnut" },
    { wait = [[_G.rows_with("1 / 5") == 1]] },
    { input = "<C-f>" },
    { wait = [[_G.rows_with("content contains") >= 1]] },
    { input = "<Esc>", note = "cancel the menu" },
    {
      wait = [[_G.rows_with("1 / 5") == 1 and _G.rows_with("> walnut") == 1]],
      note = "a picker with the list and the query as before",
    },
    { expect = [[_G.files() == _G.before and _G.ended == 0]] },
    { steady = 500, timeout = 5000 },
    { input = "<CR>" },
    {
      wait = [[_G.files() == "one/foo quince/bar walnut|ü foo zucchini foo/x|last/foo kumquat"]],
      note = "<CR> writes the entry the query leaves",
    },
    { wait = [[_G.ended == 1]] },
    { steady = 500, timeout = 5000 },
    { expect = [[_G.ended == 1 and not _G.floating()]] },

    -- A vim.ui that opens no window, as Neovim's own command line does: the picker never loses the focus and is
    -- filtered where it stands.
    {
      lua = [[vim.ui.select = function(items, _, on_choice)
        on_choice(items[1])
      end
      vim.ui.input = function(_, on_confirm)
        on_confirm("zucchini")
      end
      _G.picker_project(); _G.before = _G.files(); _G.ended = 0]],
      note = "a fresh project, vim.ui without a window",
    },
    { keys = ":Replace foo bar cwd<CR>" },
    { wait = [[_G.rows_with("5 / 5") == 1]] },
    { input = "foo" },
    { wait = [[_G.rows_with("> foo") == 1]] },
    { input = "<C-f>" },
    {
      wait = [[_G.rows_with("content~zucchini (2/5)") == 1 and _G.rows_with("2 / 2") == 1 and _G.rows_with("> foo") == 1]],
      note = "filtered, the query stays",
    },
    { expect = [[_G.files() == _G.before and _G.ended == 0]] },
    { input = "<Esc><Esc>" },
    { wait = [[not _G.floating() and _G.ended == 1]] },
  },
}
