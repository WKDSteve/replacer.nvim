-- What writes in the real telescope picker without being asked for: a click and a double click only select a row, and
-- in Telescope's normal mode <CR>, <C-r> and <C-a> ask first (fzf-lua writes nothing there). A reported skip without
-- telescope.nvim or plenary.nvim.

-- the screen cell of the row that holds `text` in the window of filetype `ft`, "<col,row>" as nvim_input takes it
local CELL = [[function(ft, text)
  for _, win in ipairs(vim.api.nvim_tabpage_list_wins(0)) do
    local buf = vim.api.nvim_win_get_buf(win)
    if vim.bo[buf].filetype == ft then
      for i, line in ipairs(vim.api.nvim_buf_get_lines(buf, 0, -1, false)) do
        if line:find(text, 1, true) then
          local at = vim.fn.screenpos(win, i, 1)
          return ("<%d,%d>"):format(at.col + 3, at.row - 1)
        end
      end
    end
  end
  error("no row with " .. text)
end]]

return {
  id = "replacer.replace-telescope-no-surprise",
  title = "replacer.nvim: telescope writes nothing on a click, and asks in normal mode",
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
      _G.cell = ]] .. CELL .. [[

      _G.mouse = function(keys, ft, text)
        local at = _G.cell(ft, text)
        for _, key in ipairs(keys) do
          vim.api.nvim_input(key .. at)
        end
      end
      require("replacer").setup({ engine = "telescope", deps_popup = false })]],
      note = "one file with six matches",
    },

    -- a double click on a row
    { keys = ":Replace foo bar cwd<CR>" },
    { wait = [[_G.rows_with("6 / 6") == 1]] },
    {
      lua = [[_G.mouse({ "<LeftMouse>", "<LeftRelease>", "<2-LeftMouse>", "<LeftRelease>" }, "TelescopeResults", "a.txt:3:1")]],
      note = "a double click on the third row",
    },
    { steady = 500, timeout = 5000 },
    {
      expect = [[_G.changed() == "" and _G.floating() and _G.ended == 0]],
      note = "nothing written, the picker stays",
    },
    { expect = [[_G.rows_with("> a.txt:3:1") == 1]], note = "the click selected the row" },

    -- a single click into the preview
    {
      lua = [[local shown
      for _, win in ipairs(vim.api.nvim_tabpage_list_wins(0)) do
        local buf = vim.api.nvim_win_get_buf(win)
        if (vim.api.nvim_buf_get_lines(buf, 0, 1, false)[1] or ""):find("foo item", 1, true)
          and vim.bo[buf].filetype ~= "TelescopeResults" then
          shown = win
        end
      end
      local at = vim.fn.screenpos(assert(shown, "no preview"), 1, 1)
      for _, key in ipairs({ "<LeftMouse>", "<LeftRelease>", "<2-LeftMouse>", "<LeftRelease>" }) do
        vim.api.nvim_input(("%s<%d,%d>"):format(key, at.col + 2, at.row - 1))
      end]],
      note = "a click and a double click into the preview",
    },
    { steady = 500, timeout = 5000 },
    {
      expect = [[_G.changed() == "" and _G.floating() and _G.ended == 0]],
      note = "nothing written either",
    },

    -- a click on an empty row of the list (Telescope would wrap its number round to another entry)
    {
      lua = [[for _, win in ipairs(vim.api.nvim_tabpage_list_wins(0)) do
        local buf = vim.api.nvim_win_get_buf(win)
        if vim.bo[buf].filetype == "TelescopeResults" then
          local row = vim.fn.line("w0", win)
          assert(vim.api.nvim_buf_get_lines(buf, row - 1, row, false)[1]:match("^%s*$"), "no empty row")
          local at = vim.fn.screenpos(win, row, 1)
          for _, key in ipairs({ "<LeftMouse>", "<LeftRelease>" }) do
            vim.api.nvim_input(("%s<%d,%d>"):format(key, at.col + 2, at.row - 1))
          end
        end
      end]],
      note = "a click above the entries",
    },
    { steady = 500, timeout = 5000 },
    { expect = [[_G.rows_with("> a.txt:3:1") == 1]], note = "the selection stays" },
    { input = "<CR>" },
    {
      wait = [[_G.changed() == "3"]],
      note = "<CR> in insert mode writes the row the click selected",
    },
    { wait = [[not _G.floating() and _G.ended == 1]] },

    -- normal mode: <CR>
    { lua = [[_G.six_matches()]], note = "a fresh project" },
    { keys = ":Replace foo bar cwd<CR>" },
    { wait = [[_G.rows_with("6 / 6") == 1]] },
    { input = "<Esc>" },
    { wait = [[vim.fn.mode() == "n" and _G.floating()]] },
    { input = "<CR>" },
    { wait = [[_G.rows_with("Apply 1 spot(s) across 1 file(s)?") == 1]], note = "<CR> asks" },
    { expect = [[_G.changed() == ""]] },
    { input = "<CR>", note = "the default answer" },
    { wait = [[not _G.floating() and _G.ended == 1]] },
    { expect = [[_G.changed() == "" and _G.noted("cancelled")]], note = "is No" },

    -- normal mode: <C-r>
    { keys = ":Replace foo bar cwd<CR>" },
    { wait = [[_G.rows_with("6 / 6") == 1]] },
    { input = "<Esc>" },
    { wait = [[vim.fn.mode() == "n" and _G.floating()]] },
    { input = "<C-r>" },
    { wait = [[_G.rows_with("Apply 1 spot(s) across 1 file(s)?") == 1]], note = "<C-r> asks" },
    { expect = [[_G.changed() == ""]] },
    { input = "y" },
    { wait = [[_G.changed() == "1"]], note = "y: that one" },
    { wait = [[_G.rows_with("5 / 5") == 1]], note = "and the picker comes back with the rest" },
    { input = "<Esc><Esc>" },
    { wait = [[not _G.floating() and _G.ended == 2]] },

    -- normal mode: <C-a>, also with confirm_all off
    {
      lua = [[_G.six_matches(); _G.ended = 0; require("replacer").setup({ confirm_all = false })]],
    },
    { keys = ":Replace foo bar cwd<CR>" },
    { wait = [[_G.rows_with("6 / 6") == 1]] },
    { input = "<Esc>" },
    { wait = [[vim.fn.mode() == "n" and _G.floating()]] },
    { input = "<C-a>" },
    { wait = [[_G.rows_with("Apply replacement to ALL 6 spot(s)?") == 1]], note = "<C-a> asks" },
    { input = "n" },
    { wait = [[not _G.floating() and _G.ended == 1]] },
    { expect = [[_G.changed() == ""]] },

    -- normal mode: <CR> on marks
    { keys = ":Replace foo bar cwd<CR>" },
    { wait = [[_G.rows_with("6 / 6") == 1]] },
    { input = "<Tab><Tab>" },
    { wait = [[_G.rows_with("*a.txt") == 2]] },
    { input = "<Esc>" },
    { wait = [[vim.fn.mode() == "n" and _G.floating()]] },
    { input = "<CR>" },
    { wait = [[_G.rows_with("Apply 2 marked spot(s) across 1 file(s)?") == 1]] },
    { input = "y" },
    { wait = [[_G.changed() == "1 2"]], note = "y: the marked ones" },
  },
}
