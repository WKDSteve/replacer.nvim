-- The marking keys of the real fzf-lua picker go through the list in its order, as in Telescope
-- (replace-telescope-same-marks), also in fzf's bottom-up layout; and a line is shown and searched behind its tabs.
-- A reported skip without fzf-lua or fzf.
return {
  id = "replacer.replace-fzf-same-marks",
  title = "replacer.nvim: fzf marks the matches telescope marks, and searches behind a tab",
  sizes = { { rows = 40, cols = 130 } },
  limits = { wait = 60000 },
  requires = {
    {
      lua = [[dofile("TESTS/sheets/_plugins.lua").has("fzf-lua") and vim.fn.executable("fzf") == 1]],
      reason = "fzf-lua is not installed, or fzf is not on PATH",
    },
  },
  steps = {
    {
      lua = [[dofile("TESTS/sheets/_plugins.lua").add("fzf-lua")
      dofile(vim.fn.getcwd() .. "/TESTS/sheets/_helpers.lua")
      _G.six_matches()
      -- the counter, the rows and the preview are drawn and fzf takes keys
      _G.open = function()
        return _G.rows_with("6/6 (0)") == 1 and _G.rows_with("foo item6") == 2 and vim.fn.mode() == "t"
      end
      require("replacer").setup({ engine = "fzf", deps_popup = false })]],
      note = "one file with six matches",
    },

    { keys = ":Replace foo bar cwd<CR>" },
    { wait = "_G.open()" },
    { input = "<Tab><Tab><S-Tab>" },
    { wait = [[_G.rows_with("6/6 (3)") == 1]] },
    { input = "<CR>" },
    { wait = [[_G.changed() == "1 2 3"]], note = "as telescope marks them" },
    { wait = [[not _G.floating()]] },

    -- terminal-normal mode: the keys do not reach fzf and write nothing
    { lua = [[_G.six_matches()]] },
    { keys = ":Replace foo bar cwd<CR>" },
    { wait = "_G.open()" },
    { input = "<Esc>" },
    { wait = [[vim.fn.mode() == "nt" or vim.fn.mode() == "n"]] },
    { input = "<CR>" },
    { input = "<C-a>" },
    { input = "<C-r>" },
    { steady = 1000, timeout = 8000 },
    { expect = [[_G.changed() == ""]] },
    { input = "<Esc>" },
    { wait = [[not _G.floating()]] },

    -- replacer's own options ask for fzf's bottom-up layout: "down" leads back to the first row there
    {
      lua = [[_G.six_matches()
      require("replacer").setup({ engine = "fzf", fzf = { fzf_opts = { ["--layout"] = "default" } } })]],
      note = "a bottom-up list",
    },
    { keys = ":Replace foo bar cwd<CR>" },
    { wait = "_G.open()" },
    { input = "<Tab><Tab>" },
    { wait = [[_G.rows_with("6/6 (2)") == 1]] },
    { input = "<CR>" },
    { wait = [[_G.changed() == "1 2"]], note = "<Tab> twice: still the first two matches" },
    { wait = [[not _G.floating()]] },

    -- the same layout from the user's fzf-lua setup (its "telescope" profile)
    {
      lua = [[_G.six_matches()
      require("replacer").setup({ engine = "fzf" })
      require("fzf-lua").setup({ "telescope" })]],
      note = "fzf-lua's telescope profile",
    },
    { keys = ":Replace foo bar cwd<CR>" },
    { wait = "_G.open()" },
    { input = "<Tab><Tab>" },
    { wait = [[_G.rows_with("6/6 (2)") == 1]] },
    { input = "<CR>" },
    { wait = [[_G.changed() == "1 2"]], note = "and here too" },
    { wait = [[not _G.floating()]] },

    -- the other places fzf-lua takes a layout from: its setup's "defaults", and the flag switched off
    -- (fzf's own layout is the bottom-up one)
    {
      lua = [[_G.six_matches()
      require("fzf-lua").setup({ defaults = { fzf_opts = { ["--layout"] = "default" } } })]],
      note = "bottom-up through the defaults of the fzf-lua setup",
    },
    { keys = ":Replace foo bar cwd<CR>" },
    { wait = "_G.open()" },
    { input = "<Tab><Tab>" },
    { wait = [[_G.rows_with("6/6 (2)") == 1]] },
    { input = "<CR>" },
    { wait = [[_G.changed() == "1 2"]] },
    { wait = [[not _G.floating()]] },
    {
      lua = [[_G.six_matches()
      require("fzf-lua").setup({ fzf_opts = { ["--layout"] = false } })]],
      note = "no --layout at all",
    },
    { keys = ":Replace foo bar cwd<CR>" },
    { wait = "_G.open()" },
    { input = "<Tab><Tab>" },
    { wait = [[_G.rows_with("6/6 (2)") == 1]] },
    { input = "<CR>" },
    { wait = [[_G.changed() == "1 2"]] },
    { wait = [[not _G.floating()]] },

    -- text behind a tab
    {
      lua = [[require("fzf-lua").setup({})
      _G.sandbox()
      _G.put("t.txt", "foo\talpha\tzebra\nfoo\tbeta\n\tfoo\tgamma\n")]],
      note = "lines with tabs",
    },
    { keys = ":Replace foo bar cwd<CR>" },
    { wait = [[_G.rows_with("3/3 (0)") == 1 and vim.fn.mode() == "t"]] },
    {
      wait = [[_G.rows_with("t.txt:1:1: foo alpha zebra") == 1]],
      note = "the whole line is shown",
    },
    { input = "zebra" },
    { wait = [[_G.rows_with("1/3 (0)") == 1]], note = "and searched" },
    { input = "<CR>" },
    {
      wait = [[_G.get("t.txt") == "bar\talpha\tzebra\nfoo\tbeta\n\tfoo\tgamma\n"]],
      note = "that line, its tabs untouched",
    },
  },
}
