-- Headless test: `--type`, `--glob` and `--exclude` also hold for a file that is named as the scope. ripgrep itself
-- searches such a file whatever they say.
-- Run:  nvim -l TESTS/named_file_filters_spec.lua

vim.opt.runtimepath:append(vim.fn.getcwd())

local this_file = debug.getinfo(1, "S").source:sub(2):gsub("\\", "/")
local dir = this_file:match("^(.*)/[^/]+$") or "."
for _, dep in ipairs({ "resolve_lib_nvim", "resolve_ui_nvim" }) do
  if not dofile(dir .. "/" .. dep .. ".lua")() then
    print("FAIL  cannot locate a runtime dependency of replacer.nvim (" .. dep .. ").")
    os.exit(1)
  end
end

local rg = require("replacer.rg")

local pass, fail = 0, 0
local function check(name, cond, extra)
  if cond then
    pass = pass + 1
    print("PASS  " .. name)
  else
    fail = fail + 1
    print("FAIL  " .. name .. (extra and ("  -> " .. tostring(extra)) or ""))
  end
end

local root = vim.fn.tempname()
vim.fn.mkdir(root, "p")
local md, lua_file = root .. "/a.md", root .. "/b.lua"
vim.fn.writefile({ "needle" }, md)
vim.fn.writefile({ "needle" }, lua_file)

local function hits(engine, roots, over)
  local cfg = vim.tbl_extend("force", {
    literal = true,
    search_engine = engine,
    hidden = true,
    file_types = {},
    globs = {},
    exclude = {},
  }, over)
  local sync = rg.collect("needle", roots, cfg)
  local async
  rg.collect_async("needle", roots, cfg, function(items)
    async = items
  end)
  vim.wait(10000, function()
    return async ~= nil
  end)
  local streamed
  rg.collect_streaming("needle", roots, cfg, function() end, function(items)
    streamed = items
  end)
  vim.wait(10000, function()
    return streamed ~= nil
  end)
  local names = {}
  for _, list in ipairs({ sync, async or {}, streamed or {} }) do
    local found = {}
    for _, it in ipairs(list) do
      found[#found + 1] = vim.fn.fnamemodify(it.path, ":t")
    end
    table.sort(found)
    names[#names + 1] = table.concat(found, ",")
  end
  return table.concat(names, "|")
end

local engines = { "vimgrep" }
if vim.fn.executable("rg") == 1 then
  engines[#engines + 1] = "ripgrep"
else
  print("n/a  rg is not installed: only the native backend is checked")
end

for _, engine in ipairs(engines) do
  local cases = {
    { "no filter", {}, "a.md,b.lua" },
    { "--type", { file_types = { "lua" } }, "b.lua" },
    { "--glob", { globs = { "*.lua" } }, "b.lua" },
    { "--exclude", { exclude = { "*.md" } }, "b.lua" },
    { "nothing passes", { globs = { "*.txt" } }, "" },
  }
  for _, case in ipairs(cases) do
    local got = hits(engine, { md, lua_file }, case[2])
    local want = table.concat({ case[3], case[3], case[3] }, "|")
    check(engine .. ": named files, " .. case[1], got == want, got)
  end
  -- one unsaved buffer is searched in memory: the filters hold there too
  vim.cmd.edit(vim.fn.fnameescape(md))
  vim.api.nvim_buf_set_lines(0, 0, -1, false, { "needle edited" })
  local got = hits(engine, { md }, { globs = { "*.lua" } })
  check(engine .. ": a filtered modified buffer is left out", got == "||", got)
  vim.cmd("bwipeout!")
end

vim.fn.delete(root, "rf")

-- a directory exclude holds for a file named below that directory, a filter holds for a buffer that was never saved,
-- and a filter rg cannot answer leaves out rather than in
do
  local proj = vim.fn.tempname()
  vim.fn.mkdir(proj .. "/build", "p")
  vim.fn.mkdir(proj .. "/node_modules/x", "p")
  for _, f in ipairs({ "/build/x.lua", "/node_modules/x/y.lua", "/keep.lua" }) do
    vim.fn.writefile({ "needle" }, proj .. f)
  end
  local back = vim.fn.getcwd()
  vim.fn.chdir(proj)
  local files = { proj .. "/build/x.lua", proj .. "/node_modules/x/y.lua", proj .. "/keep.lua" }
  for _, engine in ipairs(engines) do
    for _, ex in ipairs({
      { "build/", "node_*" },
      { "build*", "node_modules" },
      { "build", "node_*/" },
    }) do
      local got = hits(engine, files, { exclude = ex })
      check(
        engine .. ": --exclude " .. table.concat(ex, " ") .. " holds for named files",
        got == "keep.lua|keep.lua|keep.lua",
        got
      )
    end
    -- the same files named through a link to the project, as `/var` and `/private/var` are on macOS
    local link = vim.fn.tempname()
    if (vim.uv or vim.loop).fs_symlink(proj, link, { dir = true, junction = true }) then
      local named = { link .. "/build/x.lua", link .. "/node_modules/x/y.lua", link .. "/keep.lua" }
      local got = hits(engine, named, { exclude = { "build/", "node_*" } })
      check(
        engine .. ": excludes hold for files named through a link",
        got == "keep.lua|keep.lua|keep.lua",
        got
      );
      (vim.uv or vim.loop).fs_unlink(link);
      (vim.uv or vim.loop).fs_rmdir(link)
    else
      print("n/a  no directory link can be made here")
    end
    for _, case in ipairs({
      { "--exclude of its directory", { exclude = { "build/" } }, "build/new.lua" },
      { "--glob", { globs = { "*.txt" } }, "new.lua" },
      { "--type", { file_types = { "markdown" } }, "new.lua" },
    }) do
      vim.cmd.edit(vim.fn.fnameescape(proj .. "/" .. case[3]))
      vim.api.nvim_buf_set_lines(0, 0, -1, false, { "needle" })
      local got = hits(engine, { proj .. "/" .. case[3] }, case[2])
      check(engine .. ": a never saved buffer is left out by " .. case[1], got == "||", got)
      vim.cmd("bwipeout!")
    end
    vim.cmd.edit(vim.fn.fnameescape(proj .. "/new.lua"))
    vim.api.nvim_buf_set_lines(0, 0, -1, false, { "needle" })
    local got = hits(engine, { proj .. "/new.lua" }, { globs = { "*.lua" } })
    check(
      engine .. ": a never saved buffer that passes is searched",
      got == "new.lua|new.lua|new.lua",
      got
    )
    vim.cmd("bwipeout!")
  end
  if vim.fn.executable("rg") == 1 then
    local cfg = {
      literal = true,
      search_engine = "ripgrep",
      hidden = true,
      file_types = {},
      globs = { "*.txt" },
      exclude = {},
    }
    -- the listing fails for another reason than an unreadable path, the search itself would still work
    local real = vim.system
    vim.system = function(args, ...)
      if args[2] == "--files" then
        return {
          wait = function()
            return { code = 2, stdout = "", stderr = "rg: something else went wrong" }
          end,
        }
      end
      return real(args, ...)
    end
    local items, err = rg.collect("needle", { proj .. "/keep.lua" }, cfg)
    check(
      "ripgrep: an unanswered filter replaces nothing and says so",
      #items == 0 and err ~= nil,
      vim.inspect(err)
    )
    local done, aerr
    rg.collect_async("needle", { proj .. "/keep.lua" }, cfg, function(i, e)
      done, aerr = i or {}, e
    end)
    vim.wait(10000, function()
      return done ~= nil
    end)
    check(
      "ripgrep: the same when asynchronous",
      done and #done == 0 and aerr ~= nil,
      vim.inspect(aerr)
    )
    local ended, serr, batches = false, nil, 0
    rg.collect_streaming("needle", { proj .. "/keep.lua" }, cfg, function()
      batches = batches + 1
    end, function(_, e)
      ended, serr = true, e
    end)
    vim.wait(10000, function()
      return ended
    end)
    check("ripgrep: the same when streaming", batches == 0 and serr ~= nil, vim.inspect(serr))
    vim.system = real
  end
  vim.fn.chdir(back)
  vim.fn.delete(proj, "rf")
end

-- symlinks: a named link is kept by the filter like a file, also with a broken link beside it
do
  local uv = vim.uv or vim.loop
  local linkdir = vim.fn.tempname()
  vim.fn.mkdir(linkdir, "p")
  vim.fn.writefile({ "needle" }, linkdir .. "/real.lua")
  if uv.fs_symlink(linkdir .. "/real.lua", linkdir .. "/link.lua") then
    uv.fs_symlink(linkdir .. "/gone.lua", linkdir .. "/broken.lua")
    for _, engine in ipairs(engines) do
      local got = hits(engine, { linkdir .. "/link.lua" }, { file_types = { "lua" } })
      check(engine .. ": a named symlink passes --type", got == "link.lua|link.lua|link.lua", got)
      got = hits(engine, { linkdir .. "/link.lua" }, { globs = { "*.txt" } })
      check(engine .. ": a named symlink is left out by --glob", got == "||", got)
    end
  else
    print("n/a  no right to create symlinks here")
  end
  vim.fn.delete(linkdir, "rf")
end

print(string.format("\n%d passed, %d failed", pass, fail))
os.exit(fail == 0 and 0 or 1)
