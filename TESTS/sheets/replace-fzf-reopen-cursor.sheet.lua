-- `<C-r>` in the real fzf-lua picker while rows are marked: it replaces the row under the cursor, as the docs say,
-- not the first marked one (fzf hands an action the marked rows). A reported skip without fzf-lua or fzf.
return {
  id = "replacer.replace-fzf-reopen-cursor",
  title = "replacer.nvim: fzf <C-r> takes the row under the cursor, marks or not",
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
    { input = "<Tab>", note = "mark the first row, the cursor moves on" },
    { wait = [[_G.rows_with("6/6 (1)") == 1]] },
    { input = "<Down><Down>" },
    { wait = [[_G.rows_with("> a.txt:4:1:") == 1 or _G.rows_with("a.txt:4:1:") == 1]] },
    { steady = 500, timeout = 5000 },
    { input = "<C-r>" },
    {
      wait = [[_G.changed() == "4"]],
      note = "the row under the cursor is replaced, not the marked one",
    },
    {
      wait = [[_G.rows_with("5/5 (0)") == 1 and _G.rows_with("6 foo item6") == 1]],
      note = "reopened with the rest, without marks",
    },
    { steady = 500, timeout = 5000 },
    { input = "<C-r>" },
    {
      wait = [[_G.changed() == "1 4"]],
      note = "without a mark the row under the cursor as before",
    },
    { wait = [[_G.rows_with("4/4 (0)") == 1 and _G.rows_with("6 foo item6") == 1]] },
    { input = "<Tab>" },
    { wait = [[_G.rows_with("4/4 (1)") == 1]] },
    -- one key, and then the emptied preview: fzf 0.44 can hang on a key typed before that (replace-fzf-mark-all)
    { input = "z" },
    { wait = [[_G.rows_with("0/4 (1)") == 1 and _G.rows_with("6 foo item6") == 0]] },
    { steady = 1500, timeout = 10000 },
    { input = "<C-r>" },
    { wait = [[not _G.floating()]] },
    { steady = 500, timeout = 5000 },
    {
      expect = [[_G.changed() == "1 4" and _G.ended == 1]],
      note = "no row under the cursor: nothing is written",
    },
  },
}
