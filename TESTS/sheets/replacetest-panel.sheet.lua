-- `:ReplaceTest` with real keys (UX live checklist 2026-09-29, T1-7; task
-- ALL/blaetter-fuer-die-ux-live-checkliste-8-bloecke): under `:UI kit-preset hacker` the panel opens themed (ASCII
-- border, a Kit highlight, the preset's black), the cursor is in it, and what is typed into the pattern and the sample
-- line re-highlights the matches at once, without a hand-fired TextChanged (TESTS/bindings_wiring.lua fires one).
local MARKS =
  [[#vim.api.nvim_buf_get_extmarks(0, vim.api.nvim_create_namespace('replacer_regex_test'), 0, -1, {})]]

return {
  id = "replacer.replacetest-panel",
  title = "replacer.nvim: :ReplaceTest under hacker, typing in pattern and sample re-highlights at once",
  task = "ALL/blaetter-fuer-die-ux-live-checkliste-8-bloecke",
  sizes = { { rows = 24, cols = 100 } },
  steps = {
    {
      lua = [[dofile(vim.fn.getcwd() .. "/TESTS/sheets/_helpers.lua")
      _G.sandbox()
      require("ui.bindings.usrcmds").setup()
      if vim.fn.exists(":ReplaceTest") ~= 2 then require("replacer.regex").register() end]],
      note = "ui.nvim's :UI commands, :ReplaceTest",
    },
    { keys = ":UI kit-preset hacker<CR>" },
    { keys = ":ReplaceTest foo foobar<CR>", note = "the panel with a pattern and a sample" },
    {
      wait = "vim.api.nvim_win_get_config(0).relative ~= ''"
        .. " and vim.api.nvim_buf_get_lines(0, 0, 2, false)[2] == 'foobar'",
      timeout = 3000,
      note = "T1-7: the panel is the current window, seeded from the arguments",
    },
    { wait = MARKS .. " == 1", timeout = 3000, note = "one match of foo in the sample" },
    {
      expect = "(function() local b = vim.api.nvim_win_get_config(0).border"
        .. " local first = type(b) == 'table' and b[1] if type(first) == 'table' then first = first[1] end"
        .. " return first == '+' end)()"
        .. " and vim.api.nvim_get_option_value('winhighlight', { win = 0 }):find('Kit', 1, true)",
      note = "T1-7: themed: the ASCII border of hacker and a Kit highlight",
    },
    {
      hl = { text = "bar", bg = "#060a06" },
      note = "T1-7: on the preset's black (the bar of the sample: its foo carries the match highlight)",
    },

    -- typing into the sample
    { keys = "2G", note = "to the sample line" },
    { input = "A foo foo", note = "type two more foo at its end" },
    { wait = "vim.api.nvim_get_mode().mode == 'i'" },
    {
      wait = MARKS .. " == 3",
      timeout = 3000,
      note = "T1-7: while typing, the new matches are highlighted",
    },
    { input = "<Esc>" },
    { wait = "vim.api.nvim_get_mode().mode == 'n'" },

    -- typing into the pattern
    { keys = "1G", note = "to the pattern line" },
    { input = "Abar", note = "the pattern becomes foobar" },
    {
      wait = MARKS .. " == 1",
      timeout = 3000,
      note = "T1-7: the changed pattern matches once, the stale marks are gone",
    },
    { input = "<Esc>" },
    {
      expect = "vim.api.nvim_buf_get_lines(0, 0, 2, false)[1] == 'foobar'"
        .. " and vim.api.nvim_buf_get_lines(0, 0, 2, false)[2] == 'foobar foo foo'",
      note = "T1-7: the panel took every key",
    },
    { keys = "q", note = "q closes the panel" },
    { wait = "vim.api.nvim_win_get_config(0).relative == ''", timeout = 3000 },
  },
}
