-- "Replace in this file or folder" in the real tree of filetree.nvim, up to the files: the key and the context menu of
-- the tree, the two questions, the real ripgrep, the real telescope picker, the text written. The matches are those of
-- the chosen node only, one rg is started for it and ends, and the editor takes keys while it runs: an `rg` of the
-- sheet stands before the real one on PATH, notes each start and holds it until the sheet lets it go. The process
-- list below this editor is asked too, as a task manager would: one process while the search runs, no rg left after
-- it (an rg started by its full path goes past the stand-in; a first step proves that such a one is found).
-- filetree.nvim, telescope.nvim and plenary.nvim are no dependency: a reported skip where one is missing (CI), so no
-- `feature`. `tree_action_spec.lua` checks the action without a tree.
return {
  id = "replacer.replace-tree-real",
  title = "replacer.nvim: 'Replace in this file or folder' in the real tree of filetree.nvim, on the key and in the menu",
  task = "replacer.nvim/abnahme-prozesse-von-baum-aktion-und-lsp-in-der-echten-confi",
  prompts = "real",
  sizes = { { rows = 40, cols = 130 } },
  limits = { wait = 20000 },
  requires = {
    {
      lua = [[dofile("TESTS/sheets/_plugins.lua").has("filetree.nvim", "telescope.nvim", "plenary.nvim")]],
      reason = "filetree.nvim, telescope.nvim or plenary.nvim is not there",
    },
    {
      lua = [[vim.fn.has("win32") == 0 and vim.fn.executable("rg") == 1 and vim.fn.executable("ps") == 1]],
      reason = "the rg that waits is a shell script (or ripgrep or ps is not installed)",
    },
  },
  steps = {
    {
      lua = [[dofile("TESTS/sheets/_plugins.lua").add("filetree.nvim", "telescope.nvim", "plenary.nvim")
      dofile(vim.fn.getcwd() .. "/TESTS/sheets/_helpers.lua")
      vim.g.have_nerd_font = false
      vim.o.mouse = "a"
      _G.sandbox()
      _G.put("README.md", "needle readme\n")
      _G.put("other/c.txt", "needle other\n")
      _G.put("src/a.txt", "needle one\n")
      _G.put("src/deep/b.txt", "needle two\n")
      _G.texts = function()
        local out = {}
        for _, rel in ipairs({ "README.md", "other/c.txt", "src/a.txt", "src/deep/b.txt" }) do
          out[#out + 1] = vim.trim((_G.get(rel)))
        end
        return table.concat(out, "|")
      end

      -- the rg that notes its start and waits while the file `hold` is there (not longer than this editor lives)
      local bin = vim.fs.normalize(vim.fn.tempname()) .. "-bin"
      _G.real_rg = vim.fn.exepath("rg")
      vim.fn.mkdir(bin, "p")
      _G.hold, _G.log = bin .. "/hold", bin .. "/log"
      vim.fn.writefile({}, _G.log)
      vim.fn.writefile({
        "#!/bin/sh",
        ('echo "$$ $*" >> "%s"'):format(_G.log),
        ('while [ -e "%s" ] && kill -0 %d 2>/dev/null; do sleep 0.05; done'):format(_G.hold, vim.fn.getpid()),
        ('exec "%s" "$@"'):format(_G.real_rg),
      }, bin .. "/rg")
      vim.fn.setfperm(bin .. "/rg", "rwx------")
      vim.env.PATH = bin .. ":" .. vim.env.PATH
      _G.starts = function() return vim.fn.readfile(_G.log) end
      -- the processes below this editor that are an rg, or the one of the stand-in, whose pid is in its log
      _G.rgs = function()
        local held = {}
        for _, line in ipairs(_G.starts()) do
          held[tonumber(line:match("^%d+"))] = true
        end
        local found = {}
        local function walk(pid)
          for _, child in ipairs(vim.api.nvim_get_proc_children(pid)) do
            local proc = vim.api.nvim_get_proc(child)
            if proc and (held[child] or vim.fs.basename(proc.name) == "rg") then
              found[#found + 1] = child
            end
            -- the sleeps of the waiting stand-in bear its name for a moment
            if not held[child] then walk(child) end
          end
        end
        walk(vim.fn.getpid())
        return found
      end

      require("replacer").setup({ engine = "telescope", deps_popup = false, tree = { key = "gR" } })
      vim.cmd.edit("README.md")
      require("ui.contextmenu").setup({ renderer = "kit" })
      require("filetree").setup({
        adapter = "native",
        deps_popup = false,
        native = { watch = false, group_empty_dirs = false, width = 36 },
        features = {
          session = { enabled = false },
          close_on_open = { enabled = false },
          file_watcher = { enabled = false },
          git_status = { enabled = false },
        },
      })
      _G.tree = require("filetree").adapter()
      _G.tree.open_cwd()
      -- the row of the tree that shows `name`, with the cursor on it
      _G.on = function(name)
        vim.api.nvim_set_current_win(_G.tree.get_winid())
        local line = _G.tree.get_node_line(vim.fs.normalize(vim.uv.fs_realpath(_G.root .. "/" .. name)))
        if line then vim.api.nvim_win_set_cursor(0, { line, 0 }) end
        return line ~= nil
      end]],
      note = "a project with a match in each of four files, the real tree beside README.md",
    },
    {
      wait = [[_G.tree.is_open() and _G.on("src")]],
      note = "the tree shows the folder src, the cursor is on it",
    },

    -- the process list finds an rg by its name, the stand-in aside
    { lua = [[_G.probe = vim.system({ _G.real_rg, "x", "-" }, { stdin = true })]] },
    { wait = "#(_G.rgs()) == 1", note = "an rg started by its full path is found" },
    { lua = "_G.probe:kill(9)" },
    { wait = "#(_G.rgs()) == 0" },

    -- the folder, on the key
    { lua = [[vim.fn.writefile({}, _G.hold)]], note = "the next rg waits" },
    { input = "gR" },
    { wait = [[vim.fn.getcmdprompt() == "Replace in src: "]], note = "it asks what to find" },
    { input = "needle<CR>" },
    {
      wait = [[vim.fn.getcmdprompt() == 'Replace "needle" with: ']],
      note = "and what to put there",
    },
    { input = "pin<CR>" },
    { wait = [[#_G.starts() == 1]], note = "rg was started" },
    { lua = [[_G.on("README.md"); _G.was = vim.fn.line(".")]] },
    { input = "k", note = "a key while rg runs" },
    {
      wait = [[vim.fn.line(".") == _G.was - 1]],
      note = "the editor takes it: it does not wait for rg",
    },
    {
      expect = [[vim.uv.fs_stat(_G.hold) ~= nil and _G.rows_with("Select matches") == 0]],
      note = "rg still runs",
    },
    {
      expect = [[(function()
        local found = _G.rgs()
        return #found == 1 and found[1] == tonumber(_G.starts()[1]:match("^%d+"))
      end)()]],
      note = "the process list: this one rg, no other",
    },
    { lua = [[vim.fn.delete(_G.hold)]], note = "rg may go on" },
    { wait = [[_G.rows_with("2 / 2") == 1]], note = "the picker opens with two matches" },
    {
      expect = [[_G.rows_with("src/a.txt:1:1") == 1 and _G.rows_with("src/deep/b.txt:1:1") == 1]],
      note = "those of the folder, the one below it too",
    },
    {
      expect = [[_G.rows_with("needle other") == 0 and _G.rows_with("README.md:1:1") == 0]],
      note = "none from outside it",
    },
    { expect = [[#_G.starts() == 1]], note = "one rg for the whole run" },
    {
      wait = [[vim.uv.kill(tonumber(_G.starts()[1]:match("^%d+")), 0) ~= 0]],
      note = "and it has ended",
    },
    { wait = "#(_G.rgs()) == 0", note = "the process list: no rg is left" },
    { input = "<C-a>" },
    { wait = [[_G.rows_with("Apply replacement to ALL 2 spot(s)?") == 1]] },
    { input = "y" },
    {
      wait = [[_G.texts() == "needle readme|needle other|pin one|pin two"]],
      note = "written in the folder only",
    },

    -- a question given up
    { wait = [[not _G.floating() and _G.on("README.md")]] },
    { input = "gR" },
    { wait = [[vim.fn.getcmdprompt() == "Replace in README.md: "]] },
    { input = "<Esc>" },
    { wait = [[vim.fn.mode() == "n"]] },
    { input = "gR" },
    { wait = [[vim.fn.getcmdprompt() == "Replace in README.md: "]] },
    { input = "needle<CR>" },
    { wait = [[vim.fn.getcmdprompt() == 'Replace "needle" with: ']] },
    { input = "<Esc>" },
    { wait = [[vim.fn.mode() == "n"]] },

    -- a file, on the key, with nothing to put there
    { input = "gR" },
    { wait = [[vim.fn.getcmdprompt() == "Replace in README.md: "]] },
    { input = "needle<CR>" },
    { wait = [[vim.fn.getcmdprompt() == 'Replace "needle" with: ']] },
    { input = "<CR>" },
    {
      wait = [[_G.rows_with("1 / 1") == 1 and _G.rows_with("README.md:1:1") == 1]],
      note = "the match of the file",
    },
    {
      expect = [[#_G.starts() == 2]],
      note = "its rg is the second: the two given up started none",
    },
    { input = "<CR>" },
    {
      wait = [[_G.texts() == "readme|needle other|pin one|pin two"]],
      note = "an empty answer deletes the text",
    },

    -- the context menu
    { wait = [[not _G.floating() and _G.on("other")]] },
    {
      lua = [[local at = vim.fn.screenpos(0, vim.fn.line("."), 4)
      vim.api.nvim_input_mouse("right", "press", "", 0, at.row - 1, at.col - 1)
      vim.api.nvim_input_mouse("right", "release", "", 0, at.row - 1, at.col - 1)]],
      note = "a right click on the folder other",
    },
    {
      wait = [[_G.screen_has("Replace in this file or folder")]],
      note = "the menu offers the action",
    },
    {
      lua = [[for _, win in ipairs(vim.api.nvim_tabpage_list_wins(0)) do
        if vim.api.nvim_win_get_config(win).relative ~= "" then
          for i, line in ipairs(vim.api.nvim_buf_get_lines(vim.api.nvim_win_get_buf(win), 0, -1, false)) do
            if line:find("Replace in this file or folder", 1, true) then
              vim.api.nvim_set_current_win(win)
              vim.api.nvim_win_set_cursor(win, { i, 0 })
            end
          end
        end
      end]],
      note = "down to it: the menu is longer than the screen",
    },
    { wait = [[_G.rows_with("Replace in this file or folder") == 1]] },
    { input = "<CR>" },
    {
      wait = [[vim.fn.getcmdprompt() == "Replace in other: "]],
      note = "it is about the clicked node",
    },
    { input = "needle<CR>" },
    { wait = [[vim.fn.getcmdprompt() == 'Replace "needle" with: ']] },
    { input = "pin<CR>" },
    { wait = [[_G.rows_with("1 / 1") == 1 and _G.rows_with("other/c.txt:1:1") == 1]] },
    { input = "<CR>" },
    { wait = [[_G.texts() == "readme|pin other|pin one|pin two"]], note = "and is written there" },
    { wait = "#(_G.rgs()) == 0", note = "nothing runs on after the last run" },
  },
}
