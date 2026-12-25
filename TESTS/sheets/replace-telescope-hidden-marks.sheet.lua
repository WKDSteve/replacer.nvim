-- `<CR>` in the real telescope picker while the query matches nothing and rows are marked: nothing is written, and a
-- message says why. A reported skip without telescope.nvim or plenary.nvim.
return {
  id = "replacer.replace-telescope-hidden-marks",
  title = "replacer.nvim: telescope says why <CR> does nothing when the query hides the marks",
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
      require("replacer").setup({ engine = "telescope", deps_popup = false })]],
      note = "one file with six matches",
    },
    { keys = ":Replace foo bar cwd<CR>" },
    { wait = [[_G.rows_with("6 / 6") == 1]] },
    { input = "<Tab>" },
    { wait = [[_G.rows_with("*a.txt") == 1]] },
    { input = "zzzz" },
    { wait = [[_G.rows_with("0 / 6") == 1]] },
    { input = "<CR>" },
    {
      wait = [[_G.noted("1 marked spot(s) hidden by the query, nothing replaced")]],
      note = "it says why",
    },
    { expect = [[_G.changed() == ""]], note = "nothing is written" },
    { expect = [[_G.floating() and _G.ended == 0]], note = "the picker stays" },
    { input = "<Esc><Esc>" },
    { wait = [[not _G.floating() and _G.ended == 1]] },
  },
}
