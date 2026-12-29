-- `<M-a>` (fzf-lua's "toggle-all") then `<CR>` in the real fzf-lua picker writes every match at once: with
-- `confirm_all` it asks first, with the dialog of `<C-a>`. A reported skip without fzf-lua or fzf.
-- The query is one that matches a row after each of its keys: on "no match" fzf-lua has fzf run a command to empty the
-- preview, and fzf 0.44 can hang for good on a key that arrives meanwhile (junegunn/fzf#3516).
return {
  id = "replacer.replace-fzf-mark-all",
  title = "replacer.nvim: fzf <M-a> then <CR> asks before it writes everything",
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
    { input = "<M-a>" },
    { wait = [[_G.rows_with("6/6 (6)") == 1]] },
    { input = "<CR>" },
    {
      wait = [[_G.rows_with("Apply ALL 6 spot(s) across 1 file(s)?") == 1]],
      note = "<M-a> then <CR> asks first",
    },
    { expect = [[_G.changed() == ""]], note = "nothing written yet" },
    { input = "<CR>", note = "the default answer" },
    { wait = [[not _G.floating()]] },
    { steady = 500, timeout = 5000 },
    { expect = [[_G.changed() == ""]], note = "the default is to cancel" },
    { expect = [[_G.noted("cancelled") and _G.ended == 1]], note = "and the run ends once" },
    { keys = ":Replace foo bar cwd<CR>" },
    {
      wait = [[_G.rows_with("6/6 (0)") == 1 and _G.rows_with("6 foo item6") == 1 and vim.fn.mode() == "t"]],
      note = "list and preview",
    },
    { input = "<M-a>" },
    { wait = [[_G.rows_with("6/6 (6)") == 1]] },
    { input = "<CR>" },
    { wait = [[_G.rows_with("Apply ALL 6 spot(s)") == 1]] },
    { input = "y" },
    {
      wait = [[_G.changed() == "1 2 3 4 5 6"]],
      note = "yes: all of them",
    },
    { wait = [[not _G.floating()]] },
    { lua = [[_G.six_matches()]], note = "a fresh project" },
    { keys = ":Replace foo bar cwd<CR>" },
    {
      wait = [[_G.rows_with("6/6 (0)") == 1 and _G.rows_with("6 foo item6") == 1 and vim.fn.mode() == "t"]],
      note = "list and preview",
    },
    { input = "2 | 3" },
    { wait = [[_G.rows_with("2/6 (0)") == 1]] },
    { input = "<M-a>" },
    { wait = [[_G.rows_with("2/6 (2)") == 1]] },
    { input = "<CR>" },
    {
      wait = [[_G.rows_with("Apply 2 marked spot(s) across 1 file(s)?") == 1]],
      note = "<M-a> over what a query shows asks too",
    },
    { input = "n" },
    { wait = [[not _G.floating()]] },
    { expect = [[_G.changed() == ""]], note = "n: nothing is written" },
    { keys = ":Replace foo bar cwd<CR>" },
    {
      wait = [[_G.rows_with("6/6 (0)") == 1 and _G.rows_with("6 foo item6") == 1 and vim.fn.mode() == "t"]],
      note = "list and preview",
    },
    { input = "<Tab><Tab>" },
    { wait = [[_G.rows_with("6/6 (2)") == 1]] },
    { input = "<CR>" },
    {
      wait = [[_G.changed() == "1 2"]],
      note = "marking one by one does not ask",
    },
    { wait = [[not _G.floating()]] },
    { lua = [[_G.six_matches()]], note = "a fresh project" },
    { lua = [[require("replacer").setup({ confirm_all = false })]] },
    { keys = ":Replace foo bar cwd<CR>" },
    {
      wait = [[_G.rows_with("6/6 (0)") == 1 and _G.rows_with("6 foo item6") == 1 and vim.fn.mode() == "t"]],
      note = "list and preview",
    },
    { input = "<M-a>" },
    { wait = [[_G.rows_with("6/6 (6)") == 1]] },
    { input = "<CR>" },
    {
      wait = [[_G.changed() == "1 2 3 4 5 6"]],
      note = "confirm_all off: no question, as with <C-a>",
    },
  },
}
