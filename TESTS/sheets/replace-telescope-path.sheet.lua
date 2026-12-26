-- The real telescope picker searches the text its rows show: the path relative to the working directory, not the
-- absolute one, and a line behind its tabs; <C-q> and <M-q> fill the quickfix list. A reported skip without
-- telescope.nvim or plenary.nvim.
return {
  id = "replacer.replace-telescope-path",
  title = "replacer.nvim: telescope searches the shown path, <C-q> fills the quickfix list",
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
      note = "one file with six matches, below a directory whose name ends in -proj",
    },

    { keys = ":Replace foo bar cwd<CR>" },
    { wait = [[_G.rows_with("6 / 6") == 1]] },
    { input = "proj" },
    { wait = [[_G.rows_with("0 / 6") == 1]], note = "the absolute path is not searched" },
    { input = "<C-u>" },
    { input = "<BS><BS><BS><BS>" },
    { wait = [[_G.rows_with("6 / 6") == 1]] },
    { input = "a.txt:3" },
    { wait = [[_G.rows_with("1 / 6") == 1]], note = "the path and line, as the row shows them" },
    { input = "<CR>" },
    { wait = [[_G.changed() == "3"]] },
    { wait = [[not _G.floating()]] },

    { lua = [[_G.six_matches(); _G.ended = 0; vim.v.errmsg = ""; vim.fn.setqflist({})]] },
    { keys = ":Replace foo bar cwd<CR>" },
    { wait = [[_G.rows_with("6 / 6") == 1]] },
    { input = "<C-q>" },
    { wait = [[_G.ended == 1]] },
    { expect = [[vim.v.errmsg == ""]], note = "no E731" },
    {
      expect = [[_G.qf() == "a.txt:1 a.txt:2 a.txt:3 a.txt:4 a.txt:5 a.txt:6"]],
      note = "a quickfix entry per match",
    },
    {
      expect = [[vim.fn.getqflist()[1].col == 1 and vim.fn.getqflist()[1].text == "foo item1"]],
      note = "with its column and its line",
    },
    { expect = [[_G.changed() == ""]], note = "nothing is replaced" },

    -- <M-q>: the marked ones
    { lua = [[vim.cmd.cclose()]] },
    { lua = [[_G.six_matches(); _G.ended = 0; vim.v.errmsg = ""; vim.fn.setqflist({})]] },
    { keys = ":Replace foo bar cwd<CR>" },
    { wait = [[_G.rows_with("6 / 6") == 1]] },
    { input = "<Tab><Tab>" },
    { wait = [[_G.rows_with("*a.txt") == 2]] },
    { input = "<M-q>" },
    { wait = [[_G.ended == 1]] },
    { expect = [[vim.v.errmsg == "" and _G.qf() == "a.txt:1 a.txt:2"]] },
    { expect = [[_G.changed() == ""]] },

    -- <C-v>, Telescope's own "open in a split": it opens the file, at the match
    { lua = [[vim.cmd.cclose(); _G.six_matches(); _G.ended = 0; vim.v.errmsg = ""]] },
    { keys = ":Replace foo bar cwd<CR>" },
    { wait = [[_G.rows_with("6 / 6") == 1]] },
    { input = "<C-v>" },
    { wait = [[_G.ended == 1]] },
    {
      expect = [[vim.v.errmsg == "" and vim.fs.basename(vim.api.nvim_buf_get_name(0)) == "a.txt"]],
    },
    { expect = [[_G.changed() == ""]], note = "nothing is replaced" },

    -- a line behind its tab is searched
    {
      lua = [[_G.sandbox()
      _G.put("t.txt", "foo\talpha\tzebra\nfoo\tbeta\n")]],
      note = "lines with tabs",
    },
    { keys = ":Replace foo bar cwd<CR>" },
    { wait = [[_G.rows_with("2 / 2") == 1]] },
    { input = "alpha zebra" },
    { wait = [[_G.rows_with("1 / 2") == 1]], note = "a space finds the tab, as in fzf-lua" },
    { input = "<CR>" },
    { wait = [[_G.get("t.txt") == "bar\talpha\tzebra\nfoo\tbeta\n"]] },
  },
}
