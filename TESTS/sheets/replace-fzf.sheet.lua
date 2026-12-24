-- `:Replace` in the real fzf-lua with the real fzf, as a user drives it: the matches and the preview on the screen, the
-- query, and every key of the picker with what it writes to the files. `pickers_backends.lua` checks the same adapter
-- against a stand-in; here fzf runs in its terminal window, draws and reads the keys. fzf-lua is no dependency: a
-- reported skip where it is not installed (CI), so no `feature`. The preview's own keys are in replace-fzf-keys.
-- A key goes in only once the preview is drawn: fzf-lua says so in a message when the picker closes under a preview
-- that is still starting, and that message would hold the editor at a prompt.
-- fzf's counter comes before its rows, so what a row shows is waited for as well. The waits are long because fzf may get
-- no time for many seconds on a machine at full load. Which row fzf's pointer is on is read from the marks (`*`, set by
-- replacer): fzf draws the pointer as `>` or as a bar on every row.
return {
  id = "replacer.replace-fzf",
  title = "replacer.nvim: :Replace in the real fzf-lua picker: list, preview, query and every key",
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
      _G.picker_project()
      _G.before = _G.files()
      -- the first line of a file, with the line number the preview puts before it
      _G.previewed = function()
        return _G.rows_with("1 one") + _G.rows_with("1 ü foo") + _G.rows_with("1 last") == 1
      end
      require("replacer").setup({ engine = "fzf", deps_popup = false })]],
      note = "three files with five matches",
    },

    { keys = ":Replace foo bar cwd<CR>" },
    {
      wait = [[_G.rows_with("5/5 (0)") == 1 and _G.previewed()]],
      note = "fzf is drawn, its counter names five matches",
    },
    {
      wait = [[_G.rows_with("a.txt:2:1:") == 1 and _G.rows_with("a.txt:3:1:") == 1 and _G.rows_with("c.txt:2:1:") == 1]],
      note = "a row per match, with file, line and column",
    },
    {
      wait = [[_G.rows_with(": ü foo zucchini foo") == 2]],
      note = "two rows for the line that holds two",
    },
    { expect = [[_G.rows_with("ID") == 0]], note = "the key of a row is not shown" },

    { input = "kumquat", note = "the query is typed into fzf" },
    {
      wait = [[_G.rows_with("1/5 (0)") == 1 and _G.rows_with("a.txt:") == 0]],
      note = "one row is left",
    },
    { wait = [[_G.rows_with("1 last") == 1]], note = "the preview shows the file of that row" },
    { input = "<Esc>" },
    {
      wait = [[vim.fn.mode() == "nt" or vim.fn.mode() == "n"]],
      note = "the first <Esc> leaves the terminal's insert mode",
    },
    { expect = [[_G.floating()]], note = "the picker stays" },
    { input = "<Esc>" },
    { wait = [[not _G.floating()]], note = "the second closes it" },
    { expect = [[_G.files() == _G.before]], note = "and nothing is written" },

    { keys = ":Replace foo bar cwd<CR>" },
    { wait = [[_G.rows_with("5/5 (0)") == 1 and _G.previewed()]] },
    { input = "quince" },
    { wait = [[_G.rows_with("1/5 (0)") == 1 and _G.rows_with("2 foo quince") == 1]] },
    {
      hl = { row = 7, col = 62, cols = 3, group = "ReplacerTarget" },
      note = "the match in the preview is colored",
    },
    { input = "<CR>" },
    {
      wait = [[_G.files() == "one/bar quince/foo walnut|ü foo zucchini foo/x|last/foo kumquat"]],
      note = "<CR> replaces that one match",
    },
    { wait = [[not _G.floating()]] },

    { keys = ":Replace foo bar cwd<CR>" },
    { wait = [[_G.rows_with("4/4 (0)") == 1 and _G.previewed()]] },
    { input = "zucchini" },
    { wait = [[_G.rows_with("2/4 (0)") == 1 and _G.rows_with("1 ü foo zucchini foo") == 1]] },
    {
      hl = { row = 6, col = 64, cols = 3, group = "ReplacerTarget" },
      note = "the match behind the ü is marked",
    },
    {
      wait = [[vim.fn.screenattr(6, 68) ~= vim.fn.screenattr(6, 64) and vim.fn.screenattr(6, 67) == vim.fn.screenattr(6, 68)]],
      note = "the word typed into fzf is not, nor the space after the match",
    },
    { input = "<Tab><Tab>", note = "mark both matches of one line" },
    { wait = [[_G.rows_with("2/4 (2)") == 1]] },
    { input = "<CR>" },
    {
      wait = [[_G.files() == "one/bar quince/foo walnut|ü bar zucchini bar/x|last/foo kumquat"]],
      note = "<CR> replaces the marked ones",
    },
    { wait = [[not _G.floating()]] },

    { keys = ":Replace foo bar cwd<CR>" },
    { wait = [[_G.rows_with("2/2 (0)") == 1 and _G.previewed()]] },
    { input = "kumquat" },
    { wait = [[_G.rows_with("1/2 (0)") == 1 and _G.rows_with("1 last") == 1]] },
    { input = "<C-r>" },
    {
      wait = [[_G.files() == "one/bar quince/foo walnut|ü bar zucchini bar/x|last/bar kumquat"]],
      note = "<C-r> replaces it at once",
    },
    {
      wait = [[_G.rows_with("1/1 (0)") == 1 and _G.rows_with("a.txt:3:1:") == 1 and _G.previewed()]],
      note = "and reopens with the rest",
    },
    { input = "<Esc><Esc>" },
    { wait = [[not _G.floating()]] },

    { lua = [[_G.picker_project(); _G.before = _G.files()]], note = "a fresh project" },
    { keys = ":Replace foo bar cwd<CR>" },
    { wait = [[_G.rows_with("5/5 (0)") == 1 and _G.previewed()]] },
    { input = "<C-a>" },
    {
      wait = [[_G.rows_with("Apply ALL 5 spot(s) across 3 file(s)?") == 1]],
      note = "<C-a> asks first",
    },
    { input = "n" },
    { wait = [[not _G.floating()]] },
    { expect = [[_G.files() == _G.before]], note = "n: nothing is written" },

    {
      lua = [[require("replacer").setup({ keymaps = { toggle_select = "<C-t>", toggle_select_prev = "<C-o>" } })]],
      note = "other keys for the selection",
    },
    { keys = ":Replace foo bar cwd<CR>" },
    { wait = [[_G.rows_with("5/5 (0)") == 1 and _G.previewed()]] },
    { input = "zucchini" },
    { wait = [[_G.rows_with("2/5 (0)") == 1 and _G.rows_with("1 ü foo") == 1]] },
    { input = "<C-t>" },
    {
      wait = [[_G.rows_with("2/5 (1)") == 1 and _G.rows_with("*b.txt:1:4:") == 1]],
      note = "<C-t> marks the first row",
    },
    { input = "<C-o>" },
    {
      wait = [[_G.rows_with("2/5 (2)") == 1 and _G.rows_with("*b.txt:1:17:") == 1]],
      note = "<C-o> marks the second: <C-t> had moved down",
    },
    { input = "<CR>" },
    {
      wait = [[_G.files() == "one/foo quince/foo walnut|ü bar zucchini bar/x|last/foo kumquat"]],
      note = "both are replaced",
    },
    { wait = [[not _G.floating()]] },

    { keys = ":Replace foo bar cwd<CR>" },
    { wait = [[_G.rows_with("3/3 (0)") == 1 and _G.previewed()]] },
    { input = "<C-a>" },
    { wait = [[_G.rows_with("Apply ALL 3 spot(s) across 2 file(s)?") == 1]] },
    { input = "y" },
    {
      wait = [[_G.files() == "one/bar quince/bar walnut|ü bar zucchini bar/x|last/bar kumquat"]],
      note = "y: all of them",
    },
    { wait = [[_G.noted("3 spot(s) in 2 file(s)")]], note = "and the result says how many" },
  },
}
