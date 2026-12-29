-- `<CR>` in the real fzf-lua picker while the query matches nothing: rows marked before are not on screen and are
-- not written. A reported skip without fzf-lua or fzf.
return {
  id = "replacer.replace-fzf-hidden-marks",
  title = "replacer.nvim: fzf <CR> writes no mark the query hides completely",
  sizes = { { rows = 40, cols = 130 } },
  limits = { wait = 20000 },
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
      require("replacer").setup({ engine = "fzf", deps_popup = false })]],
      note = "one file with six matches",
    },
    { keys = ":Replace foo bar cwd<CR>" },
    {
      wait = [[_G.rows_with("6/6 (0)") == 1 and _G.rows_with("6 foo item6") == 1 and vim.fn.mode() == "t"]],
      note = "list and preview",
    },
    { input = "<Tab>" },
    { wait = [[_G.rows_with("6/6 (1)") == 1]] },
    -- one key, and then the emptied preview: fzf 0.44 can hang on a key typed before that (replace-fzf-mark-all)
    { input = "z" },
    { wait = [[_G.rows_with("0/6 (1)") == 1 and _G.rows_with("6 foo item6") == 0]] },
    { input = "<CR>" },
    { wait = [[not _G.floating()]] },
    {
      wait = [[_G.noted("1 marked spot(s) hidden by the query, nothing replaced") and _G.ended == 1]],
      note = "it says why, and the run ends",
    },
    { expect = [[_G.changed() == ""]], note = "the hidden mark is not written" },
    { keys = ":Replace foo bar cwd<CR>" },
    {
      wait = [[_G.rows_with("6/6 (0)") == 1 and _G.rows_with("6 foo item6") == 1 and vim.fn.mode() == "t"]],
      note = "list and preview",
    },
    { input = "<Tab>" },
    { wait = [[_G.rows_with("6/6 (1)") == 1]] },
    { input = "item3" },
    { wait = [[_G.rows_with("1/6 (1)") == 1]] },
    { input = "<CR>" },
    {
      wait = [[_G.changed() == "1"]],
      note = "a query that matches another row: the hidden mark is written, as before",
    },
  },
}
