-- TESTS/tree_drive.lua -- replacer.nvim in the real own tree of filetree.nvim: the action "Replace in this file
-- or folder" on a key of the tree and in its context menu, and what it asks and runs on a file node and on a
-- folder node.
--
-- Not a spec of the suite (no `_spec` in the name): filetree.nvim is no dependency of replacer.nvim, and the
-- state of a sibling checkout must not decide about this suite. It runs on filetree.nvim's bench
-- `TESTS/native_drive.lua`, which sets up the editor and quits it:
--
--   FILETREE_NVIM_DIR=<checkout> nvim --clean --headless -u NONE -l TESTS/tree_drive.lua
--
-- `require("replacer").run` is replaced by a recorder: the question here is whether the tree reaches it with
-- the words the person gave and the path of the node, not what a replacement does to the files (that is the
-- suite's, `TESTS/tree_action_spec.lua` and the sheets).

---@diagnostic disable: need-check-nil, duplicate-set-field

local here = vim.fn.fnamemodify(debug.getinfo(1, "S").source:sub(2), ":p:h"):gsub("\\", "/")
local plugin = vim.fs.dirname(here)
vim.opt.rtp:prepend(plugin)

local filetree = (vim.env.FILETREE_NVIM_DIR or ""):gsub("\\", "/")
if filetree == "" or not vim.uv.fs_stat(filetree .. "/TESTS/native_drive.lua") then
  io.stdout:write("  n/a  $FILETREE_NVIM_DIR names no filetree.nvim: nothing was run\n")
  vim.cmd("cq")
  return
end
-- the bench looks for lib.nvim and ui.nvim next to filetree.nvim, or where these name them
for _, dep in ipairs({ "lib.nvim", "ui.nvim" }) do
  local var = dep:upper():gsub("%.", "_") .. "_DIR"
  local sibling = vim.fs.dirname(plugin) .. "/" .. dep
  if (vim.env[var] or "") == "" and vim.uv.fs_stat(sibling .. "/lua") then
    vim.env[var] = sibling
  end
end
-- nothing of the person's own setup: state and caches go to a temp folder
local scratch = vim.fn.tempname():gsub("\\", "/")
vim.fn.mkdir(scratch, "p")
for _, var in ipairs({ "XDG_STATE_HOME", "XDG_DATA_HOME", "XDG_CACHE_HOME" }) do
  vim.env[var] = scratch
end

local KEY = "gR"
local LABEL = "Replace in this file or folder"
local calls = {} ---@type string[]
local replacer

local T = dofile(filetree .. "/TESTS/native_drive.lua")({
  name = "tree_drive (replacer.nvim)",
  files = { "README.md", "lua/init.lua", "lua/mod/a.lua", "lua/mod/b.lua" },
  before_setup = function(T)
    T.mkfile("lua/mod/a.lua", { "local foo = 1", "return foo" })
    replacer = require("replacer")
    replacer.setup({ deps_popup = false, tree = { key = KEY } })
    -- the recorder: one line per run, the scope relative to the project
    replacer.run = function(old, new, scope)
      local rel = T.norm(scope):sub(#T.dir + 2)
      calls[#calls + 1] = ("%s -> %s in %s"):format(old, new, rel)
    end
  end,
})

---The runs since index `from`.
local function since(from)
  return vim.list_slice(calls, from)
end

---The prompts of the inputs asked since index `from` of `T.asked`.
local function prompts(from)
  local out = {}
  for i = from, #T.asked do
    out[#out + 1] = T.asked[i].prompt
  end
  return out
end

-- ── the entry ────────────────────────────────────────────────────────────────
local registry_ok, registry = pcall(require, "lib.nvim.tree.registry")
if not (registry_ok and type(registry.get) == "function") then
  T.na("this lib.nvim has no tree registry: the action of replacer.nvim was not run")
  vim.fn.delete(scratch, "rf")
  T.finish()
  return
end
T.ok("the action is registered", registry.get("action", "replacer.replace") ~= nil)

-- ── on the key, on a file ────────────────────────────────────────────────────
local mark, asked, from = T.mark(), #T.asked + 1, #calls + 1
T.answer("input", "foo")
T.answer("input", "bar")
T.on("lua/mod/a.lua")
T.feed(KEY)
T.ok(
  KEY .. " on a file runs a replacement",
  T.wait(function()
    return #calls >= from
  end)
)
T.eq(
  "... with the words given and the file as the scope",
  since(from),
  { "foo -> bar in lua/mod/a.lua" }
)
T.eq(
  "... after asking what and by what",
  prompts(asked),
  { "Replace in a.lua: ", 'Replace "foo" with: ' }
)
T.eq("... without a warning", T.loud(mark), {})

-- ── on the key, on a folder ──────────────────────────────────────────────────
from = #calls + 1
T.answer("input", "foo")
T.answer("input", "")
T.on("lua/mod")
T.feed(KEY)
T.ok(
  KEY .. " on a folder runs a replacement",
  T.wait(function()
    return #calls >= from
  end)
)
T.eq(
  "... in the folder, and an empty replacement is a deletion",
  since(from),
  { "foo ->  in lua/mod" }
)

-- ── a question given up ──────────────────────────────────────────────────────
from = #calls + 1
T.answer("input", false)
T.on("lua/mod/b.lua")
T.feed(KEY)
T.settle()
T.eq("a cancelled search text runs nothing", since(from), {})
T.answer("input", "foo")
T.answer("input", false)
T.feed(KEY)
T.settle()
T.eq("... and a cancelled replacement neither", since(from), {})

-- ── the context menu ─────────────────────────────────────────────────────────
require("ui.contextmenu").setup({ renderer = "kit" })
local tree_win = T.adapter.get_winid()
local function pointer(win, line)
  vim.fn.getmousepos = function()
    return {
      winid = win,
      line = line,
      column = 4,
      screenrow = vim.fn.screenpos(win, line, 1).row,
      screencol = 4,
    }
  end
end
local function menu_entry(label)
  for _, float in ipairs(T.floats()) do
    for i, text in ipairs(float.lines) do
      if text:find(label, 1, true) then
        return float.win, i
      end
    end
  end
  return nil, nil
end

T.tree()
pointer(tree_win, T.adapter.get_node_line(T.on("README.md")))
T.feed("<RightMouse>")
local win, entry_line = menu_entry(LABEL)
T.ok("the menu of a file offers the replacement", win ~= nil)
if win then
  from = #calls + 1
  T.answer("input", "old")
  T.answer("input", "new")
  vim.api.nvim_win_set_cursor(win, { entry_line, 0 })
  T.feed("<CR>")
  T.ok(
    "... the entry can be picked",
    T.wait(function()
      return #calls >= from
    end)
  )
  T.eq("... and runs on the clicked node", since(from), { "old -> new in README.md" })
end
T.close_floats()

-- ── leaving ──────────────────────────────────────────────────────────────────
require("replacer.integrations.tree").unregister()
T.eq("after unregister the action is gone", registry.get("action", "replacer.replace"), nil)
T.eq("no dialog nobody expected", T.unanswered, 0)
vim.fn.delete(scratch, "rf")
T.finish()
