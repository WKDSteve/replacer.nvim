-- `<C-r>` in the real fzf-lua picker when its silent step (the note of the cursor's row) does not arrive: the accept
-- after it must not write the marked rows, also not the ones the query hides. The step is made to fail by taking away
-- what fzf-lua's helper process calls back into (`fzf-lua.shell.get_func`). A reported skip without fzf-lua or fzf.
return {
  id = "replacer.replace-fzf-reopen-failed",
  title = "replacer.nvim: fzf <C-r> writes no marked row when its note of the cursor does not arrive",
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
    { input = "<Tab><Tab>", note = "mark two rows, the cursor is on the third" },
    { wait = [[_G.rows_with("6/6 (2)") == 1]] },
    { steady = 1500, timeout = 10000 },
    {
      lua = [[local shell = require("fzf-lua.shell")
      _G.get_func = _G.get_func or shell.get_func
      shell.get_func = function()
        error("the silent step does not arrive")
      end]],
      note = "from here on the helper process gets no answer",
    },
    { input = "<C-r>" },
    { wait = [[not _G.floating() and _G.ended == 1]], note = "the picker does not come back" },
    {
      expect = [[_G.changed() == "3"]],
      note = "no marked row is written, only the one under the cursor",
    },

    {
      lua = [[require("fzf-lua.shell").get_func = _G.get_func; _G.six_matches()]],
      note = "a fresh project",
    },
    { keys = ":Replace foo bar cwd<CR>" },
    {
      wait = [[_G.rows_with("6/6 (0)") == 1 and _G.rows_with("6 foo item6") == 1 and vim.fn.mode() == "t"]],
    },
    { input = "<Tab><Tab>" },
    { wait = [[_G.rows_with("6/6 (2)") == 1]] },
    { input = "item5", note = "a query that hides the marks" },
    { wait = [[_G.rows_with("1/6 (2)") == 1]] },
    { steady = 1500, timeout = 10000 },
    {
      lua = [[local shell = require("fzf-lua.shell")
      _G.get_func = _G.get_func or shell.get_func
      shell.get_func = function()
        error("the silent step does not arrive")
      end]],
      note = "from here on the helper process gets no answer",
    },
    { input = "<C-r>" },
    { wait = [[not _G.floating() and _G.ended == 1]] },
    { expect = [[_G.changed() == "5"]], note = "nor a mark the query hides" },
  },
}
