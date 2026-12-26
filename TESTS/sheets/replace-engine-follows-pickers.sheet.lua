-- `engine = "auto"` opens the picker pickers.nvim is set to, with the real plugins installed: telescope when it says
-- telescope, fzf-lua when it says fzf, and replacer's own order (fzf-lua first) when it says "auto" or names an
-- engine replacer has no picker for. A reported skip without one of the plugins.
return {
  id = "replacer.replace-engine-follows-pickers",
  title = "replacer.nvim: engine auto follows the picker pickers.nvim is set to",
  sizes = { { rows = 40, cols = 130 } },
  limits = { wait = 60000 },
  requires = {
    {
      lua = [[dofile("TESTS/sheets/_plugins.lua").has("fzf-lua", "telescope.nvim", "plenary.nvim", "pickers.nvim")
        and vim.fn.executable("fzf") == 1]],
      reason = "fzf-lua, fzf, telescope.nvim, plenary.nvim or pickers.nvim is not there",
    },
  },
  steps = {
    {
      lua = [[dofile("TESTS/sheets/_plugins.lua").add("fzf-lua", "telescope.nvim", "plenary.nvim", "pickers.nvim")
      dofile(vim.fn.getcwd() .. "/TESTS/sheets/_helpers.lua")
      _G.six_matches()
      _G.pickers = function(engine)
        require("pickers.config").reset()
        require("pickers.config").apply({ engine = engine })
      end
      _G.telescope_up = function()
        return vim.bo.filetype == "TelescopePrompt" and _G.rows_with("6 / 6") == 1
      end
      _G.fzf_up = function()
        return _G.rows_with("6/6 (0)") == 1 and _G.rows_with("6 foo item6") == 1 and vim.fn.mode() == "t"
      end
      require("replacer").setup({ deps_popup = false })
      _G.pickers("telescope")]],
      note = "replacer on engine auto, pickers.nvim set to telescope",
    },
    { keys = ":Replace foo bar cwd<CR>" },
    { wait = "_G.telescope_up()", note = "telescope" },
    { input = "<Esc><Esc>" },
    { wait = [[not _G.floating()]] },

    { lua = [[_G.pickers("fzf")]] },
    { keys = ":Replace foo bar cwd<CR>" },
    { wait = "_G.fzf_up()", note = "fzf-lua" },
    { input = "<Esc><Esc>" },
    { wait = [[not _G.floating()]] },

    { lua = [[_G.pickers("auto")]], note = "no choice made" },
    { keys = ":Replace foo bar cwd<CR>" },
    { wait = "_G.fzf_up()", note = "replacer's own order" },
    { input = "<Esc><Esc>" },
    { wait = [[not _G.floating()]] },

    { lua = [[_G.pickers("snacks")]], note = "an engine replacer has no picker for" },
    { keys = ":Replace foo bar cwd<CR>" },
    { wait = "_G.fzf_up()" },
    { input = "<Esc><Esc>" },
    { wait = [[not _G.floating()]] },

    {
      lua = [[_G.pickers("telescope")
      require("replacer").setup({ engine = "fzf" })]],
      note = "replacer's own engine option wins",
    },
    { keys = ":Replace foo bar cwd<CR>" },
    { wait = "_G.fzf_up()" },
    { input = "<Esc><Esc>" },
    { wait = [[not _G.floating()]] },
    { expect = [[_G.changed() == ""]] },
  },
}
