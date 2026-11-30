-- The preview keys of `:Replace` with the fzf-lua backend (UX live checklist 2026-09-29, T6-1..T6-3; task
-- ALL/blatt-replace-fzf-keys-fuer-t6-optional), on the installed config (`config = "user"`: fzf-lua and the fzf binary
-- only come from there). docs/BINDINGS.md names them; they belong to fzf-lua's builtin previewer, not to replacer:
-- * T6-1: `<S-Down>` scrolls the preview a page down
-- * T6-2: `<F3>` toggles the preview's line wrap
-- * T6-3: `<F1>` opens fzf-lua's cheatsheet of the active keys
-- The installed config sets `engine = "telescope"`, so the sheet asks for fzf-lua with `--engine=fzf`.
-- The sheet works in a throwaway directory and closes the picker without applying anything. A skip on CI and where
-- there is no installed config or no fzf-lua in it.
local PREVIEW = [[(function()
  for _, w in ipairs(vim.api.nvim_list_wins()) do
    local b = vim.api.nvim_win_get_buf(w)
    if vim.api.nvim_win_get_config(w).relative ~= '' and vim.bo[b].buftype ~= 'terminal'
      and table.concat(vim.api.nvim_buf_get_lines(b, 0, 3, false), '\n'):find('needle line 1', 1, true) then
      return w
    end
  end
end)()]]

return {
  id = "replacer.replace-fzf-keys",
  title = "replacer.nvim: :Replace with fzf-lua, S-Down pages the preview, F3 wraps it, F1 shows the keys",
  task = "ALL/blatt-replace-fzf-keys-fuer-t6-optional",
  config = "user",
  sizes = { { rows = 40, cols = 140 } },
  requires = {
    {
      lua = [[vim.fn.isdirectory(vim.fn.stdpath("data") .. "/lazy/fzf-lua") == 1 and vim.fn.executable("fzf") == 1]],
      reason = "the installed config has no fzf-lua, or fzf is not on PATH",
    },
  },
  steps = {
    {
      wait = "package.loaded['lazy'] ~= nil",
      timeout = 60000,
      note = "the installed config started",
    },
    { steady = 2000, timeout = 60000, note = "VeryLazy and the deferred loads are over" },
    {
      lua = [[local dir = vim.fs.normalize(vim.fn.tempname()) .. "-fzfkeys"
      vim.fn.mkdir(dir, "p")
      local lines = {}
      for i = 1, 300 do
        lines[i] = "needle line " .. i .. " " .. string.rep("long-text-", 30)
      end
      vim.fn.writefile(lines, dir .. "/haystack.txt")
      vim.cmd.cd(vim.fn.fnameescape(dir))
      _G.preview = function() return ]] .. PREVIEW .. [[ end]],
      note = "a throwaway directory with one file of 300 long matching lines",
    },
    {
      input = ":Replace needle pin cwd --engine=fzf<CR>",
      note = ":Replace over the directory, on fzf-lua (the installed config pins telescope)",
    },
    {
      wait = "_G.preview() ~= nil",
      timeout = 30000,
      note = "fzf-lua's picker with the builtin preview of the file",
    },
    { steady = 1000, timeout = 10000 },

    -- T6-1
    { lua = "_G.top = vim.fn.getwininfo(_G.preview())[1].topline" },
    { input = "<S-Down>", note = "<S-Down> in the picker" },
    {
      wait = "vim.fn.getwininfo(_G.preview())[1].topline > _G.top",
      timeout = 5000,
      note = "T6-1: the preview scrolled down",
    },

    -- T6-2
    { lua = "_G.wrap = vim.wo[_G.preview()].wrap" },
    { input = "<F3>", note = "<F3>" },
    {
      wait = "_G.preview() ~= nil and vim.wo[_G.preview()].wrap ~= _G.wrap",
      timeout = 5000,
      note = "T6-2: the preview's line wrap flipped",
    },

    -- T6-3
    { input = "<F1>", note = "<F1>" },
    {
      wait = [[(function()
        for _, w in ipairs(vim.api.nvim_list_wins()) do
          local text = table.concat(vim.api.nvim_buf_get_lines(vim.api.nvim_win_get_buf(w), 0, -1, false), "\n")
          if text:find("preview-page-down", 1, true) and text:find("toggle-preview-wrap", 1, true) then
            return true
          end
        end
        return false
      end)()]],
      timeout = 5000,
      note = "T6-3: the cheatsheet lists the keys, these two among them",
    },
    { input = "<F1>", note = "close the cheatsheet" },
    { steady = 500, timeout = 5000 },
    {
      input = "<Esc><Esc>",
      note = "close the picker, nothing applied (double <Esc> in fzf's terminal, docs/BINDINGS.md)",
    },
    {
      wait = "_G.preview() == nil",
      timeout = 10000,
      note = "the picker is gone",
    },
    {
      expect = "vim.fn.readfile('haystack.txt')[1]:find('needle line 1', 1, true) ~= nil",
      note = "the file is untouched",
    },
  },
}
