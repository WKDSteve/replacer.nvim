-- `:Replace` in the real telescope.nvim, as a user drives it: the matches and the preview on the screen, the query, and
-- every key of the picker with what it writes to the files. `pickers_backends.lua` checks the same adapter against a
-- stand-in; here telescope draws, reads the keys and closes itself. telescope.nvim and plenary.nvim are no dependency:
-- a reported skip where they are not installed (CI), so no `feature`.
return {
  id = "replacer.replace-telescope",
  title = "replacer.nvim: :Replace in the real telescope picker: list, preview, query and every key",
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
      _G.picker_project()
      _G.before = _G.files()
      require("replacer").setup({ engine = "telescope", deps_popup = false })]],
      note = "three files with five matches",
    },

    { keys = ":Replace foo bar cwd<CR>" },
    {
      wait = [[_G.rows_with("5 / 5") == 1]],
      note = "the picker is drawn, its counter names five matches",
    },
    {
      expect = [[_G.rows_with("a.txt:2:1") == 1 and _G.rows_with("a.txt:3:1") == 1 and _G.rows_with("c.txt:2:1") == 1]],
      note = "a row per match, with file, line and column",
    },
    {
      expect = [[_G.rows_with("— ü foo zucchini foo") == 2]],
      note = "two rows for the line that holds two",
    },

    { input = "kumquat", note = "the query is typed into the picker" },
    {
      wait = [[_G.rows_with("1 / 5") == 1 and _G.rows_with("a.txt:") == 0]],
      note = "one row is left",
    },
    { wait = [[_G.rows_with("  last") == 1]], note = "the preview shows the file of that row" },
    { input = "<Esc>" },
    {
      wait = [[vim.fn.mode() == "n" and _G.floating()]],
      note = "the first <Esc> leaves insert, the picker stays",
    },
    { input = "<Esc>" },
    { wait = [[not _G.floating()]], note = "the second closes it" },
    { expect = [[_G.files() == _G.before]], note = "and nothing is written" },

    { keys = ":Replace foo bar cwd<CR>" },
    { wait = [[_G.rows_with("5 / 5") == 1]] },
    { input = "quince" },
    { wait = [[_G.rows_with("1 / 5") == 1 and _G.rows_with("  one") == 1]] },
    {
      hl = { text = "a.txt:2:1", group = "TelescopeSelection" },
      note = "the row under the cursor",
    },
    {
      hl = { text = "foo", group = "ReplacerTarget" },
      note = "the match in the preview is colored",
    },
    {
      lua = [[_G.target = nil
      for _, win in ipairs(vim.api.nvim_tabpage_list_wins(0)) do
        local buf = vim.api.nvim_win_get_buf(win)
        if vim.api.nvim_buf_get_lines(buf, 0, 1, false)[1]:find("one", 1, true) then
          local ns = vim.api.nvim_get_namespaces().replacer_preview
          local m = vim.api.nvim_buf_get_extmarks(buf, ns, 0, -1, { details = true })[1]
          _G.target = vim.api.nvim_buf_get_text(buf, m[2], m[3], m[2], m[4].end_col, {})[1]
          local at = vim.fn.screenpos(win, m[2] + 1, m[3] + 1)
          _G.marked = vim.fn.screenattr(at.row, at.col) ~= vim.fn.screenattr(at.row, at.col + 3)
        end
      end]],
    },
    { expect = [[_G.target == "foo" and _G.marked]], note = "the preview marks exactly the match" },
    { input = "<CR>" },
    {
      wait = [[_G.files() == "one/bar quince/foo walnut|ü foo zucchini foo/x|last/foo kumquat"]],
      note = "<CR> replaces that one match",
    },
    { wait = [[not _G.floating()]] },

    { keys = ":Replace foo bar cwd<CR>" },
    { wait = [[_G.rows_with("4 / 4") == 1]] },
    { input = "zucchini" },
    { wait = [[_G.rows_with("2 / 4") == 1]] },
    { input = "<Tab><Tab>", note = "mark both matches of one line" },
    { wait = [[_G.rows_with("*") == 2]], note = "both rows carry the marker" },
    { input = "<CR>" },
    {
      wait = [[_G.files() == "one/bar quince/foo walnut|ü bar zucchini bar/x|last/foo kumquat"]],
      note = "<CR> replaces the marked ones",
    },

    { keys = ":Replace foo bar cwd<CR>" },
    { wait = [[_G.rows_with("2 / 2") == 1]] },
    { input = "kumquat" },
    { wait = [[_G.rows_with("1 / 2") == 1]] },
    { input = "<C-r>" },
    {
      wait = [[_G.files() == "one/bar quince/foo walnut|ü bar zucchini bar/x|last/bar kumquat"]],
      note = "<C-r> replaces it at once",
    },
    {
      wait = [[_G.rows_with("1 / 1") == 1 and _G.rows_with("a.txt:3:1") == 1]],
      note = "and reopens with the rest",
    },
    { input = "<Esc><Esc>" },
    { wait = [[not _G.floating()]] },

    { lua = [[_G.picker_project(); _G.before = _G.files()]], note = "a fresh project" },
    { keys = ":Replace foo bar cwd<CR>" },
    { wait = [[_G.rows_with("5 / 5") == 1]] },
    { input = "<C-a>" },
    {
      wait = [[_G.rows_with("Apply replacement to ALL 5 spot(s)?") == 1]],
      note = "<C-a> asks first",
    },
    { input = "n" },
    { wait = [[not _G.floating()]] },
    { expect = [[_G.files() == _G.before]], note = "n: nothing is written" },
    { keys = ":Replace foo bar cwd<CR>" },
    { wait = [[_G.rows_with("5 / 5") == 1]] },
    { input = "<C-a>" },
    { wait = [[_G.rows_with("Apply replacement to ALL 5 spot(s)?") == 1]] },
    { input = "y" },
    {
      wait = [[_G.files() == "one/bar quince/bar walnut|ü bar zucchini bar/x|last/bar kumquat"]],
      note = "y: all of them",
    },
    { wait = [[_G.noted("5 spot(s) in 3 file(s)")]], note = "and the result says how many" },
  },
}
