-- Headless test: :ReplaceFNames takes along the buffers that were opened
-- through a link to the folder of the renamed file.
--
-- Windows leaves the link in the name of the buffer. Elsewhere Neovim resolves
-- it, unless the link was not there yet when the buffer got its name: so the
-- buffers are made first and the link afterwards, and no name is made up here.
-- Run:  nvim -l TESTS/link_named_rename_spec.lua

vim.opt.runtimepath:append(vim.fn.getcwd())

local this_file = debug.getinfo(1, "S").source:sub(2):gsub("\\", "/")
local dir = this_file:match("^(.*)/[^/]+$") or "."
for _, name in ipairs({ "lib", "ui" }) do
  if not dofile(dir .. "/resolve_" .. name .. "_nvim.lua")() then
    print("FAIL  cannot locate " .. name .. ".nvim (a runtime dependency of replacer.nvim).")
    os.exit(1)
  end
end

local pass, fail = 0, 0
local function check(name, cond, extra)
  if cond then
    pass = pass + 1
    print("PASS  " .. name)
  else
    fail = fail + 1
    print("FAIL  " .. name .. (extra ~= nil and ("  -> " .. vim.inspect(extra)) or ""))
  end
end

local api, uv = vim.api, vim.uv
local entry_key = require("lib.nvim.fs.entry_key")
local fnames = require("replacer.fnames")
vim.o.swapfile = false
vim.o.hidden = true

local root, real, link

--- Which entry the name of a buffer is, whatever leads to it.
---@param buf integer
---@return string
local function entry(buf)
  return entry_key(api.nvim_buf_get_name(buf))
end

---@param buf integer
---@return string
local function text(buf)
  return table.concat(api.nvim_buf_get_lines(buf, 0, -1, false), "\n")
end

---@param buf integer
---@param line string
local function edit(buf, line)
  api.nvim_buf_set_lines(buf, 0, -1, false, { line })
end

--- Buffers for these paths below `root`, those through the link with the link
--- in their name.
---@param tails string[]
---@return integer[]|nil
local function open(tails)
  local bufs = {}
  for i, tail in ipairs(tails) do
    bufs[i] = vim.fn.bufadd(root .. tail)
    vim.bo[bufs[i]].buflisted = true
    -- Neovim 0.13 raises E812 when it reads a file by a name that leads elsewhere by now: the buffer is loaded before
    -- the link is there, and gets the text of the file below.
    vim.fn.bufload(bufs[i])
  end
  local made, why = uv.fs_symlink(real, link, { dir = true, junction = true })
  if not made then
    print("n/a  this system lets the account make no link to a folder: " .. tostring(why))
    return nil
  end
  for i, buf in ipairs(bufs) do
    api.nvim_buf_set_lines(buf, 0, -1, false, vim.fn.readfile(root .. tails[i]))
    vim.bo[buf].modified = false
  end
  return bufs
end

---@param body fun()
local function case(body)
  root = vim.fn.tempname()
  vim.fn.mkdir(root .. "/real/old/sub", "p")
  root = uv.fs_realpath(root):gsub("\\", "/")
  real, link = root .. "/real", root .. "/link"
  vim.fn.writefile({ "disk" }, real .. "/a.txt")
  vim.fn.writefile({ "deep" }, real .. "/old/sub/d.txt")
  local ok, err = pcall(body)
  if not ok then
    check("a case ran to its end", false, err)
  end
  vim.cmd("silent! %bwipeout!")
  if not uv.fs_unlink(link) then
    uv.fs_rmdir(link)
  end
  vim.fn.delete(root, "rf")
end

--- Rename, and what was asked of Neovim meanwhile: the names as they were given.
---@param from string
---@param to string
---@param is_dir boolean|nil
---@return integer renamed, string[] errors, table<integer, string> given
local function rename(from, to, is_dir)
  local given, set_name = {}, api.nvim_buf_set_name
  api.nvim_buf_set_name = function(buf, name)
    given[buf] = name:gsub("\\", "/")
    return set_name(buf, name)
  end
  local ok, renamed, errors = pcall(fnames.apply, {
    { old_path = from, new_path = to, is_dir = is_dir == true },
  })
  api.nvim_buf_set_name = set_name
  assert(ok, renamed)
  return renamed, errors, given
end

for _, by in ipairs({ "/real", "/link" }) do
  case(function()
    local bufs = open({ "/link/a.txt", "/link/old/sub/d.txt" })
    if not bufs then
      return
    end
    local _, errors, given = rename(root .. by .. "/a.txt", root .. by .. "/b.txt")
    check("file by " .. by .. ": nothing to report", #errors == 0, errors)
    check(
      "file by " .. by .. ": the buffer follows",
      entry(bufs[1]) == real .. "/b.txt",
      entry(bufs[1])
    )
    check(
      "file by " .. by .. ": it keeps the way it was opened",
      given[bufs[1]] == link .. "/b.txt",
      given
    )
    _, errors, given = rename(root .. by .. "/old", root .. by .. "/new", true)
    check("folder by " .. by .. ": nothing to report", #errors == 0, errors)
    check(
      "folder by " .. by .. ": the buffer follows",
      entry(bufs[2]) == real .. "/new/sub/d.txt",
      entry(bufs[2])
    )
    check(
      "folder by " .. by .. ": it keeps the way it was opened",
      given[bufs[2]] == link .. "/new/sub/d.txt",
      given
    )
    edit(bufs[1], "saved")
    api.nvim_buf_call(bufs[1], function()
      vim.cmd("silent write")
    end)
    check(
      "file by " .. by .. ": :w writes the new file, not the old one again",
      vim.fn.readfile(real .. "/b.txt")[1] == "saved" and not uv.fs_lstat(real .. "/a.txt")
    )
  end)
end

case(function()
  local bufs = open({ "/link/a.txt", "/link/old/sub/d.txt" })
  if not bufs then
    return
  end
  edit(bufs[1], "unsaved")
  edit(bufs[2], "unsaved")
  rename(real .. "/a.txt", real .. "/b.txt")
  rename(real .. "/old", real .. "/new", true)
  check("unsaved: the file has its new name", entry(bufs[1]) == real .. "/b.txt", entry(bufs[1]))
  check(
    "unsaved: so has the one in the folder",
    entry(bufs[2]) == real .. "/new/sub/d.txt",
    entry(bufs[2])
  )
  for _, buf in ipairs(bufs) do
    check("unsaved: the text stays, unsaved", text(buf) == "unsaved" and vim.bo[buf].modified)
  end
  check("unsaved: nothing was written", vim.fn.readfile(real .. "/b.txt")[1] == "disk")
end)

-- Two buffers of one file: Neovim refuses the second one the new name (E95).
-- Where it does not, both have followed.
for _, dirty in ipairs({ 1, 2 }) do
  for _, folder in ipairs({ false, true }) do
    case(function()
      local tail = folder and "/old/sub/d.txt" or "/a.txt"
      local bufs = open({ "/real" .. tail, "/link" .. tail })
      if not bufs then
        return
      end
      if bufs[1] == bufs[2] then
        print("n/a  Neovim made one buffer of the two names")
        return
      end
      local what = ("two buffers, %s, unsaved is %d: "):format(folder and "folder" or "file", dirty)
      edit(bufs[dirty], "unsaved")
      local before = text(bufs[3 - dirty])
      local _, errors = rename(
        real .. (folder and "/old" or "/a.txt"),
        real .. (folder and "/new" or "/b.txt"),
        folder
      )
      local want = real .. (folder and "/new/sub/d.txt" or "/b.txt")
      local other = bufs[3 - dirty]
      check(
        what .. "it has the new name, its text, and is unsaved",
        entry(bufs[dirty]) == want
          and text(bufs[dirty]) == "unsaved"
          and vim.bo[bufs[dirty]].modified,
        entry(bufs[dirty])
      )
      check(
        what .. "the other one is still there",
        api.nvim_buf_is_valid(other) and text(other) == before
      )
      check(
        what .. "it has followed, or is named",
        entry(other) == want
          or (errors[1] or ""):find("buffer " .. other .. " keeps the old name", 1, true) ~= nil,
        errors
      )
    end)
  end
end

case(function()
  local bufs = open({ "/real/a.txt", "/link/a.txt" })
  if not bufs or bufs[1] == bufs[2] then
    return
  end
  edit(bufs[1], "one")
  edit(bufs[2], "two")
  local _, errors = rename(real .. "/a.txt", real .. "/b.txt")
  check(
    "both unsaved: no text is lost",
    text(bufs[1]) == "one"
      and text(bufs[2]) == "two"
      and vim.bo[bufs[1]].modified
      and vim.bo[bufs[2]].modified
  )
  check(
    "both unsaved: it is said",
    entry(bufs[1]) == entry(bufs[2])
      or (errors[1] or ""):find("and its unsaved changes", 1, true) ~= nil,
    errors
  )
end)

case(function()
  local bufs = open({ "/link/a.txt", "/link/old/sub/d.txt" })
  if not bufs then
    return
  end
  local before = { api.nvim_buf_get_name(bufs[1]), api.nvim_buf_get_name(bufs[2]) }
  vim.fn.writefile({ "there" }, real .. "/there.txt")
  local renamed = rename(real .. "/a.txt", real .. "/there.txt")
    + rename(real .. "/a.txt", real .. "/no/such/folder.txt")
    + rename(real .. "/old", real .. "/no/such/folder", true)
  check("failed: nothing was renamed", renamed == 0, renamed)
  check(
    "failed: no buffer has another name",
    vim.deep_equal(before, { api.nvim_buf_get_name(bufs[1]), api.nvim_buf_get_name(bufs[2]) })
  )
end)

case(function()
  if not uv.fs_symlink(real .. "/a.txt", real .. "/ln.txt") then
    print("n/a  this system lets the account make no link to a file")
    return
  end
  local bufs = open({ "/real/a.txt" })
  if not bufs then
    return
  end
  local before = api.nvim_buf_get_name(bufs[1])
  rename(real .. "/ln.txt", real .. "/ln2.txt")
  check(
    "a renamed link: the file it leads to keeps its buffer",
    api.nvim_buf_get_name(bufs[1]) == before,
    api.nvim_buf_get_name(bufs[1])
  )
end)

print(("%d passed, %d failed"):format(pass, fail))
os.exit(fail == 0 and 0 or 1)
