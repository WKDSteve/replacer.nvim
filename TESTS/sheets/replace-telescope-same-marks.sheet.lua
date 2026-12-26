-- The marking keys of the real telescope picker write what the same keys write in fzf-lua (replace-fzf-same-marks):
-- <Tab> and <S-Tab> go through the list in its order, <M-a> marks everything the query shows and <CR> then asks, as
-- it does when every row is marked. A reported skip without telescope.nvim or plenary.nvim.
return {
  id = "replacer.replace-telescope-same-marks",
  title = "replacer.nvim: telescope marks with <Tab>, <S-Tab> and <M-a> like fzf-lua",
  sizes = { { rows = 40, cols = 130 } },
  limits = { wait = 20000 },
  requires = {
    {
      lua = [[dofile("TESTS/sheets/_plugins.lua").has("telescope.nvim", "plenary.nvim")]],
      reason = "telescope.nvim or plenary.nvim is not installed",
    },
  },
  steps = {
    {
      lua = [[dofile("TESTS/sheets/_plugins.lua").add("telescope.nvim", "plenary.nvim")
      dofile(vim.fn.getcwd() .. "/TESTS/sheets/_helpers.lua")
      _G.six_matches()
      _G.open = function()
        return _G.rows_with("6 / 6") == 1
      end
      require("replacer").setup({ engine = "telescope", deps_popup = false })]],
      note = "one file with six matches",
    },

    { keys = ":Replace foo bar cwd<CR>" },
    { wait = "_G.open()" },
    { input = "<Tab><Tab>" },
    { wait = [[_G.rows_with("*a.txt") == 2]] },
    { input = "<CR>" },
    {
      wait = [[_G.changed() == "1 2"]],
      note = "<Tab> twice: the first two matches, as in fzf-lua",
    },
    { wait = [[not _G.floating()]] },

    { lua = [[_G.six_matches()]] },
    { keys = ":Replace foo bar cwd<CR>" },
    { wait = "_G.open()" },
    { input = "<Tab><Tab><S-Tab>" },
    { wait = [[_G.rows_with("*a.txt") == 3]] },
    { input = "<CR>" },
    { wait = [[_G.changed() == "1 2 3"]], note = "<S-Tab> marks and goes back" },
    { wait = [[not _G.floating()]] },

    -- <M-a> over everything
    { lua = [[_G.six_matches(); _G.ended = 0]] },
    { keys = ":Replace foo bar cwd<CR>" },
    { wait = "_G.open()" },
    { input = "<M-a>" },
    { wait = [[_G.rows_with("*a.txt") == 6]], note = "every row is marked" },
    { input = "<CR>" },
    { wait = [[_G.rows_with("Apply ALL 6 spot(s) across 1 file(s)?") == 1]], note = "<CR> asks" },
    { expect = [[_G.changed() == ""]] },
    { input = "<CR>", note = "the default answer" },
    { wait = [[not _G.floating() and _G.ended == 1]] },
    { expect = [[_G.changed() == "" and _G.noted("cancelled")]], note = "is No" },
    { keys = ":Replace foo bar cwd<CR>" },
    { wait = "_G.open()" },
    { input = "<M-a><M-a>" },
    { wait = [[_G.rows_with("*a.txt") == 0]], note = "a second <M-a> takes the marks off" },
    { input = "<M-a>" },
    { wait = [[_G.rows_with("*a.txt") == 6]] },
    { input = "<CR>" },
    { wait = [[_G.rows_with("Apply ALL 6 spot(s)") == 1]] },
    { input = "y" },
    { wait = [[_G.changed() == "1 2 3 4 5 6"]], note = "y: all of them" },
    { wait = [[not _G.floating()]] },

    -- every row marked by hand asks too
    { lua = [[_G.six_matches()]] },
    { keys = ":Replace foo bar cwd<CR>" },
    { wait = "_G.open()" },
    { input = "<Tab><Tab><Tab><Tab><Tab><Tab>" },
    { wait = [[_G.rows_with("*a.txt") == 6]] },
    { input = "<CR>" },
    { wait = [[_G.rows_with("Apply ALL 6 spot(s) across 1 file(s)?") == 1]] },
    { input = "n" },
    { wait = [[not _G.floating()]] },
    { expect = [[_G.changed() == ""]] },

    -- <M-a> over what a query shows
    { lua = [[_G.picker_project(); _G.before = _G.files()]] },
    { keys = ":Replace foo bar cwd<CR>" },
    { wait = [[_G.rows_with("5 / 5") == 1]] },
    { input = "zucchini" },
    { wait = [[_G.rows_with("2 / 5") == 1]] },
    { input = "<M-a>" },
    { wait = [[_G.rows_with("*b.txt") == 2]] },
    { input = "<CR>" },
    { wait = [[_G.rows_with("Apply 2 marked spot(s) across 1 file(s)?") == 1]] },
    { input = "n" },
    { wait = [[not _G.floating()]] },
    { expect = [[_G.files() == _G.before]] },

    -- more matches than the list draws (telescope keeps 250 rows): <M-a> reaches all of them, as in fzf-lua
    {
      lua = [[_G.sandbox()
      local lines = {}
      for i = 1, 300 do
        lines[i] = "foo item" .. i
      end
      _G.put("a.txt", table.concat(lines, "\n") .. "\n")]],
      note = "300 matches",
    },
    { keys = ":Replace foo bar cwd<CR>" },
    { wait = [[_G.rows_with("300 / 300") == 1]] },
    { input = "<M-a>" },
    { input = "<CR>" },
    { wait = [[_G.rows_with("Apply ALL 300 spot(s) across 1 file(s)?") == 1]] },
    { input = "n" },
    { wait = [[not _G.floating()]] },

    -- confirm_all off: no question, as with <C-a>
    { lua = [[_G.six_matches(); require("replacer").setup({ confirm_all = false })]] },
    { keys = ":Replace foo bar cwd<CR>" },
    { wait = "_G.open()" },
    { input = "<M-a>" },
    { wait = [[_G.rows_with("*a.txt") == 6]] },
    { input = "<CR>" },
    { wait = [[_G.changed() == "1 2 3 4 5 6"]] },
    { wait = [[not _G.floating()]] },

    -- <M-a> given to one of replacer's own actions stays that action
    {
      lua = [[_G.six_matches()
      require("replacer").setup({ confirm_all = true, keymaps = { apply_all = "<M-a>" } })]],
      note = "apply_all on <M-a>",
    },
    { keys = ":Replace foo bar cwd<CR>" },
    { wait = "_G.open()" },
    { input = "<M-a>" },
    { wait = [[_G.rows_with("Apply replacement to ALL 6 spot(s)?") == 1]] },
    { input = "n" },
    { wait = [[not _G.floating()]] },

    -- a key of the user's own Telescope setup: theirs on <M-a>, and their "toggle all" asks like <M-a>
    {
      lua = [[_G.six_matches()
      require("replacer").setup({ keymaps = { apply_all = "<C-a>" } })
      _G.own = 0
      require("telescope").setup({
        defaults = {
          mappings = {
            i = {
              ["<A-a>"] = function()
                _G.own = _G.own + 1
              end,
              ["<C-y>"] = require("telescope.actions").toggle_all,
              ["<C-b>"] = require("telescope.actions").select_all,
            },
          },
        },
      })]],
      note = "the user binds <A-a>, toggle_all and select_all",
    },
    { keys = ":Replace foo bar cwd<CR>" },
    { wait = "_G.open()" },
    { input = "<M-a>" },
    { wait = "_G.own == 1", note = "the user's key runs" },
    { expect = [[_G.rows_with("*a.txt") == 0]], note = "and nothing was marked" },
    { input = "item" },
    { input = "3" },
    { wait = [[_G.rows_with("1 / 6") == 1]] },
    { input = "<BS>" },
    { wait = [[_G.rows_with("6 / 6") == 1]] },
    { input = "<Esc><Esc>" },
    { wait = [[not _G.floating()]] },
    { lua = [[_G.picker_project(); _G.before = _G.files()]] },
    { keys = ":Replace foo bar cwd<CR>" },
    { wait = [[_G.rows_with("5 / 5") == 1]] },
    { input = "zucchini" },
    { wait = [[_G.rows_with("2 / 5") == 1]] },
    { input = "<C-y>" },
    { wait = [[_G.rows_with("*b.txt") == 2]] },
    { input = "<CR>" },
    {
      wait = [[_G.rows_with("Apply 2 marked spot(s) across 1 file(s)?") == 1]],
      note = "not every row of the list: it asks because all of them were marked at once",
    },
    { input = "n" },
    { wait = [[not _G.floating()]] },
    { expect = [[_G.files() == _G.before]] },

    -- and their "select all"
    { keys = ":Replace foo bar cwd<CR>" },
    { wait = [[_G.rows_with("5 / 5") == 1]] },
    { input = "zucchini" },
    { wait = [[_G.rows_with("2 / 5") == 1]] },
    { input = "<C-b>" },
    { wait = [[_G.rows_with("*b.txt") == 2]] },
    { input = "<CR>" },
    { wait = [[_G.rows_with("Apply 2 marked spot(s) across 1 file(s)?") == 1]] },
    { input = "n" },
    { wait = [[not _G.floating()]] },
    { expect = [[_G.files() == _G.before]] },
  },
}
