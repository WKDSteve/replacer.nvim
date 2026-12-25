-- Headless test: a path that goes through a linked folder means the same file
-- as the name of its buffer, in which Neovim resolves the link. What was asked
-- for that buffer (:ReplaceHistory, :ReplaceBatch, :Surround) replaces nothing
-- when the buffer was closed or changed before the answer.
-- Run:  nvim -l TESTS/asked_linked_path_spec.lua

vim.opt.runtimepath:append(vim.fn.getcwd())

local this_file = debug.getinfo(1, "S").source:sub(2):gsub("\\", "/")
local dir = this_file:match("^(.*)/[^/]+$") or "."
for _, name in ipairs({ "lib", "ui" }) do
  if not dofile(dir .. "/resolve_" .. name .. "_nvim.lua")() then
    print("FAIL  cannot locate " .. name .. ".nvim (a runtime dependency of replacer.nvim).")
    os.exit(1)
  end
end

local api, uv = vim.api, vim.uv
local root = vim.fn.tempname():gsub("\\", "/")
vim.fn.mkdir(root .. "/real", "p")
root = uv.fs_realpath(root):gsub("\\", "/")
if not uv.fs_symlink(root .. "/real", root .. "/link", { dir = true, junction = true }) then
  print("n/a  no link can be made here")
  return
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

vim.o.swapfile = false
vim.o.hidden = true
vim.cmd.cd(vim.fn.fnameescape(root))
local run = require("replacer").run
require("replacer.surround").register(run)
require("replacer.batch").register(run)
local history = require("replacer.history")
history.register(run)

-- every question is answered when `answer` is called
local answer
local said = {}
vim.notify = function(msg)
  said[#said + 1] = tostring(msg)
end
require("ui.kit").input = function(o)
  answer = function()
    o.on_submit("*")
  end
end
require("ui.kit").select = function(o)
  answer = function()
    o.on_select(o.items[1], 1)
  end
end
require("ui.kit.confirm").open = function(o)
  answer = function()
    o.on_answer(true)
  end
end

local file, scope, buf, n = nil, nil, nil, 0
---A file of its own, opened by its real name; `scope` is its path through the link.
local function fresh(cmd_setup)
  n = n + 1
  file, scope = ("%s/real/%d.txt"):format(root, n), ("%s/link/%d.txt"):format(root, n)
  vim.fn.writefile({ "foo 1", "foo 2" }, file)
  vim.cmd.edit(vim.fn.fnameescape(file))
  buf, said, answer = api.nvim_get_current_buf(), {}, nil
  require("replacer").setup({ confirm_all = cmd_setup.confirm or false })
end
local function text()
  return uv.fs_stat(file) and table.concat(vim.fn.readfile(file), "|") or "no file"
end

local questions = {
  history = {
    ask = function()
      history.load = function()
        return { { timestamp = 0, old = "foo", new = "bar", scope = scope, all = true } }
      end
      vim.cmd("ReplaceHistory")
    end,
    done = "bar 1|bar 2",
  },
  batch = {
    confirm = true,
    ask = function()
      vim.fn.setreg('"', "foo => bar")
      vim.cmd("ReplaceBatch unnamed " .. scope)
    end,
    done = "bar 1|bar 2",
  },
  surround = {
    -- the delimiter comes before the scope: without one the scope is the configured default
    ask = function()
      require("replacer").setup({ confirm_all = false, default_scope = scope })
      vim.cmd("Surround! foo")
    end,
    done = "*foo* 1|*foo* 2",
    -- without a range it wraps what is there with the answer, a change is no reason to refuse
    not_asked = "buffer changed",
  },
}

local meanwhile = {
  ["buffer closed"] = {
    act = function()
      api.nvim_buf_delete(buf, { force = true })
    end,
    left = "foo 1|foo 2",
    why = "closed or renamed",
  },
  ["buffer closed, file deleted"] = {
    act = function()
      api.nvim_buf_delete(buf, { force = true })
      vim.fn.delete(file)
    end,
    left = "no file",
    why = "closed or renamed",
  },
  ["buffer changed"] = {
    act = function()
      api.nvim_buf_set_lines(buf, 0, 0, false, { "foo 0" })
    end,
    left = "foo 1|foo 2",
    why = "was changed",
  },
}

for name, q in pairs(questions) do
  fresh(q)
  q.ask()
  answer()
  vim.wait(5000, function()
    return text() == q.done
  end, 10)
  check(name .. ": nothing happened meanwhile, replaced", text() == q.done, { text(), said })

  for what, m in pairs(meanwhile) do
    if what ~= q.not_asked then
      fresh(q)
      q.ask()
      m.act()
      answer()
      vim.wait(300, function()
        return text() ~= m.left
      end, 10)
      local label = ("%s, %s: "):format(name, what)
      check(label .. "nothing replaced", text() == m.left, text())
      check(label .. "said", table.concat(said, "|"):find(m.why, 1, true) ~= nil, said)
    end
  end
end

-- another file of the same name is another file
fresh({})
vim.fn.mkdir(root .. "/other", "p")
local same_as = require("replacer.util.file_key").same_as(file)
check("the path through the link is the file", same_as(scope))
check("a file of that name elsewhere is not", not same_as(root .. "/other/" .. n .. ".txt"))
check("a scratch buffer is no file", not require("replacer.util.file_key").same_as("")(file))

-- a path on another computer is compared by its spelling, nothing asks for it
local asked, realpath = {}, uv.fs_realpath
uv.fs_realpath = function(p, ...)
  asked[#asked + 1] = p
  return realpath(p, ...)
end
local on_share = require("replacer.util.file_key").same_as("//server/share/a.txt")
check("a share: the same spelling", on_share("//server/share/a.txt"))
check("a share: another file", not on_share("//server/share/b.txt"))
uv.fs_realpath = realpath
check("a share: not looked at", #asked == 0, asked)

vim.cmd.cd(vim.fn.fnameescape(vim.fs.dirname(root)))
vim.fn.delete(root .. "/link")
vim.fn.delete(root, "rf")
print(("%d passed, %d failed"):format(pass, fail))
os.exit(fail == 0 and 0 or 1)
