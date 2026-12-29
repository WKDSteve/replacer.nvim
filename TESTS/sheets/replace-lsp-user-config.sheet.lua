-- `:Replace ... --lsp` on the INSTALLED config (`config = "user"`) with the real lua_ls (task replacer.nvim/abnahme-
-- prozesse-von-baum-aktion-und-lsp-in-der-echten-confi, the two --lsp points). In a throwaway Lua project with a
-- module and a user of it: with lua_ls attached, the rename of a field goes through the language server and reaches
-- the other file; after the client is stopped, the same kind of line falls back to the plain text replace of the
-- one file. The config loads replacer.nvim from where it installs it, not from this checkout. No
-- `feature` on purpose: the catalog entry `replacer.lsp-rename` is `perf = "user"`. Only where the config is
-- installed (a skip on CI and without an init.lua); a reported skip without lua-language-server.
-- The tree action is in replace-tree-real.sheet.lua; the rename and the fallback on this checkout, with the wording of
-- the result, are in replace-lsp.sheet.lua.
return {
  id = "replacer.lsp-user-config",
  title = "replacer.nvim: :Replace --lsp renames through the real lua_ls, and falls back to text without a server",
  task = "replacer.nvim/abnahme-prozesse-von-baum-aktion-und-lsp-in-der-echten-confi",
  engine = "rpc",
  config = "user",
  sizes = { { rows = 30, cols = 100 } },
  requires = {
    {
      lua = [[vim.fn.executable("lua-language-server") == 1
        or vim.fn.isdirectory(vim.fn.stdpath("data") .. "/mason/packages/lua-language-server") == 1]],
      reason = "lua-language-server is not installed (PATH or mason)",
    },
  },
  steps = {
    {
      wait = "package.loaded['lazy'] ~= nil",
      timeout = 30000,
      note = "the installed config is up",
    },
    {
      lua = [[local root = vim.fs.normalize(vim.fn.tempname()) .. "-proj"
      vim.fn.mkdir(root, "p")
      _G.root = root
      local function put(rel, text)
        local f = assert(io.open(root .. "/" .. rel, "wb"))
        f:write(text)
        f:close()
      end
      put(".luarc.json", "{}\n")
      put("a.lua", "local M = {}\nfunction M.altName() return 1 end\nreturn M\n")
      put("b.lua", "local a = require('a')\nprint(a.altName())\n")
      put("c.lua", "local sameWord = 1\nprint(sameWord)\n")
      vim.cmd.cd(vim.fn.fnameescape(root))
      _G.said = {}
      local orig = vim.notify
      vim.notify = function(msg, ...)
        _G.said[#_G.said + 1] = tostring(msg)
        return orig(msg, ...)
      end
      _G.read = function(rel)
        local f = io.open(root .. "/" .. rel, "rb")
        if not f then return nil end
        local s = f:read("*a")
        f:close()
        return s
      end
      _G.dialog = function()
        for _, w in ipairs(vim.api.nvim_list_wins()) do
          local lines = vim.api.nvim_buf_get_lines(vim.api.nvim_win_get_buf(w), 0, -1, false)
          if table.concat(lines, "\n"):find("Apply ALL", 1, true) then return true end
        end
        return false
      end
      _G.asks_further = function()
        for _, w in ipairs(vim.api.nvim_list_wins()) do
          local lines = vim.api.nvim_buf_get_lines(vim.api.nvim_win_get_buf(w), 0, -1, false)
          if table.concat(lines, " "):find("language server also changes", 1, true) then return true end
        end
        return false
      end
      _G.has = function(rel, text)
        for _, b in ipairs(vim.api.nvim_list_bufs()) do
          if vim.api.nvim_buf_get_name(b):find(rel, 1, true) and vim.api.nvim_buf_is_loaded(b) then
            if table.concat(vim.api.nvim_buf_get_lines(b, 0, -1, false), "\n"):find(text, 1, true) then return true end
          end
        end
        return (_G.read(rel) or ""):find(text, 1, true) ~= nil
      end
      vim.cmd.edit(vim.fn.fnameescape(root .. "/a.lua"))]],
      note = "a throwaway Lua project (a.lua defines altName, b.lua uses it, c.lua stands alone); a.lua open",
    },
    {
      wait = [[#vim.lsp.get_clients({ bufnr = 0, name = "lua_ls" }) > 0]],
      timeout = 60000,
      note = "lua_ls attached to a.lua",
    },
    {
      lua = [[vim.cmd("edit " .. vim.fn.fnameescape(_G.root .. "/b.lua")); vim.cmd("edit " .. vim.fn.fnameescape(_G.root .. "/a.lua"))]],
      note = "b.lua is known to the server",
    },
    {
      lua = [[vim.defer_fn(function() _G.indexed = true end, 4000)]],
      note = "give the server time to index the project",
    },
    { wait = "_G.indexed == true", timeout = 10000 },
    {
      keys = ":Replace altName neuName % --all --lsp<CR>",
      note = "rename the field through the language server",
    },
    { wait = "_G.dialog()", timeout = 15000, note = "it asks once before it applies" },
    { keys = "y", note = "confirm the one spot" },
    {
      -- an installed replacer.nvim without the second question changes a.lua right away
      wait = [[_G.asks_further() or _G.has("a.lua", "neuName")]],
      timeout = 30000,
      note = "it asks about b.lua, which % does not name",
    },
    {
      lua = [[if _G.asks_further() then vim.api.nvim_input("y") end]],
      note = "confirm that, too",
    },
    {
      wait = [[_G.has("a.lua", "neuName")]],
      timeout = 30000,
      note = "the definition is renamed",
    },
    {
      wait = [[_G.has("b.lua", "neuName")]],
      timeout = 30000,
      note = "and so is the use in the OTHER file, which a text replace of % alone would not have touched",
    },
    {
      lua = [[vim.cmd("silent! wa"); for _, c in ipairs(vim.lsp.get_clients()) do c:stop(true) end]],
      note = "save everything, stop every language server",
    },
    { wait = [[#vim.lsp.get_clients() == 0]], timeout = 15000, note = "no server left" },
    { lua = [[_G.said = {}; vim.cmd("edit " .. vim.fn.fnameescape(_G.root .. "/c.lua"))]] },
    {
      keys = ":Replace sameWord otherWord % --all --lsp<CR>",
      note = "the same kind of line without a language server",
    },
    { wait = "_G.dialog()", timeout = 15000, note = "it asks once" },
    { keys = "y", note = "confirm" },
    {
      wait = [[_G.has("c.lua", "local otherWord = 1") and _G.has("c.lua", "print(otherWord)")]],
      timeout = 30000,
      note = "it falls back to the plain text replace of this file",
    },
  },
}
