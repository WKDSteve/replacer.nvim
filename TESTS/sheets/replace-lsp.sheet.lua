-- `:Replace --lsp` with a language server and without one, on this checkout. The server is a small one inside the
-- editor (`cmd` as a function): Neovim's own client talks to it, it answers `textDocument/rename` with an edit for
-- every whole word of the project. With it the rename reaches a file the scope does not name; without it the matches of
-- the scope are replaced as text and the run says how many. That it was the fallback is not said: by design no fallback
-- of --lsp speaks up (lua/replacer/lsp_rename.lua). The real lua_ls is in replace-lsp-user-config.sheet.lua.
return {
  id = "replacer.replace-lsp",
  feature = "replacer.lsp-rename",
  title = "replacer.nvim: :Replace --lsp renames through the attached server, and replaces as text without one",
  task = "replacer.nvim/abnahme-prozesse-von-baum-aktion-und-lsp-in-der-echten-confi",
  sizes = { { rows = 30, cols = 100 } },
  limits = { wait = 20000 },
  steps = {
    {
      lua = [[dofile(vim.fn.getcwd() .. "/TESTS/sheets/_helpers.lua")
      _G.sandbox()
      _G.put("a.txt", "ü altName = 1\n")
      _G.put("b.txt", "use altName, altNames\n")
      _G.put("c.txt", "sameWord\nsameWord\n")
      -- the text of a file as the editor has it: the buffer when it is loaded
      _G.now = function(rel)
        local buf = vim.fn.bufnr(vim.fn.fnamemodify(_G.root .. "/" .. rel, ":p"))
        if buf > 0 and vim.api.nvim_buf_is_loaded(buf) then
          return table.concat(vim.api.nvim_buf_get_lines(buf, 0, -1, false), "|")
        end
        return (_G.get(rel):gsub("\n$", ""):gsub("\n", "|"))
      end

      local function rename(params)
        local buf = require("lib.nvim.uri").to_buf(params.textDocument.uri)
        local line = vim.api.nvim_buf_get_lines(buf, params.position.line, params.position.line + 1, false)[1]
        local at = vim.str_byteindex(line, "utf-16", params.position.character)
        local word = line:sub(at + 1):match("^[%w_]+")
        local changes = {}
        for _, rel in ipairs({ "a.txt", "b.txt", "c.txt" }) do
          local edits = {}
          for l, text in ipairs(vim.split(_G.get(rel), "\n")) do
            for from, to in text:gmatch("()%f[%w_]" .. word .. "%f[^%w_]()") do
              edits[#edits + 1] = {
                newText = params.newName,
                range = {
                  start = { line = l - 1, character = vim.str_utfindex(text, "utf-16", from - 1) },
                  ["end"] = { line = l - 1, character = vim.str_utfindex(text, "utf-16", to - 1) },
                },
              }
            end
          end
          if #edits > 0 then changes[require("lib.nvim.uri").from_fname(_G.root .. "/" .. rel)] = edits end
        end
        return { changes = changes }
      end
      _G.asked = 0
      _G.serve = function()
        return vim.lsp.start({
          name = "words",
          root_dir = _G.root,
          cmd = function(dispatchers)
            local closing = false
            local id = 0
            return {
              request = function(method, params, callback)
                id = id + 1
                local result = {}
                if method == "initialize" then
                  result = { capabilities = { renameProvider = true, positionEncoding = "utf-16" } }
                elseif method == "textDocument/rename" then
                  _G.asked = _G.asked + 1
                  result = rename(params)
                end
                vim.schedule(function() callback(nil, result) end)
                return true, id
              end,
              notify = function(method)
                if method == "exit" then dispatchers.on_exit(0, 0) end
                return true
              end,
              is_closing = function() return closing end,
              terminate = function() closing = true; dispatchers.on_exit(0, 0) end,
            }
          end,
        })
      end
      vim.cmd.edit("a.txt")
      _G.serve()]],
      note = "three files and a server that knows the words in them; a.txt open",
    },
    {
      wait = [[#vim.lsp.get_clients({ bufnr = 0, name = "words" }) == 1]],
      note = "the server is attached",
    },
    { wait = [[vim.lsp.get_clients({ bufnr = 0 })[1].initialized == true]] },

    { keys = ":Replace altName neuName % --all --lsp<CR>" },
    {
      wait = [[_G.rows_with("Apply ALL 1 spot(s) across 1 file(s)?") == 1]],
      note = "it asks about the one match of a.txt",
    },
    { input = "y" },
    { wait = [[_G.now("a.txt") == "ü neuName = 1"]], note = "renamed behind the ü" },
    {
      wait = [[_G.now("b.txt") == "use neuName, altNames"]],
      note = "and in b.txt, which % does not name: a rename, not a text replace; altNames is another word",
    },
    { expect = [[_G.asked == 1]], note = "the server was asked" },
    {
      wait = [[_G.noted("1 spot(s) in 2 file(s)")]],
      note = "the result, with the file of the rename",
    },
    {
      expect = [[_G.get("a.txt") == "ü neuName = 1\n" and _G.get("b.txt") == "use neuName, altNames\n"]],
      note = "both files are written, b.txt was not open",
    },

    {
      lua = [[for _, c in ipairs(vim.lsp.get_clients()) do c:stop(true) end
      vim.cmd.edit("c.txt")
      _G.notes = {}]],
      note = "no server any more",
    },
    { wait = [[#vim.lsp.get_clients() == 0]] },
    { keys = ":Replace sameWord otherWord % --all --lsp<CR>" },
    { wait = [[_G.rows_with("Apply ALL 2 spot(s) across 1 file(s)?") == 1]] },
    { input = "y" },
    {
      wait = [[_G.get("c.txt") == "otherWord\notherWord\n"]],
      note = "replaced as text and written",
    },
    { wait = [[_G.noted("2 spot(s) in 1 file(s)")]], note = "and the run says so" },
    {
      expect = "_G.asked == 1",
      note = "no server was asked",
    },
    {
      -- not the number of messages: a slow search also reports its progress
      lua = [[for _, said in ipairs(_G.notes) do
        for _, word in ipairs({ "lsp", "server", "rename", "fall", "instead" }) do
          assert(not said:lower():find(word, 1, true), "the run speaks of the fallback: " .. said)
        end
      end]],
      note = "and no message speaks of a server or of a fallback",
    },
  },
}
