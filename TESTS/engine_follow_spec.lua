-- Which picker a run opens (replacer.pickers.engine): an explicit `engine`, else the one pickers.nvim is set to,
-- else fzf-lua before telescope. Every plugin is a stand-in here, so the cases hold on a machine without any of
-- them; the real ones are in the sheet replace-engine-follows-pickers.
-- Run:  nvim -l TESTS/engine_follow_spec.lua

vim.opt.runtimepath:append(vim.fn.getcwd())

local this_file = debug.getinfo(1, "S").source:sub(2):gsub("\\", "/")
local add_lib_nvim = dofile((this_file:match("^(.*)/[^/]+$") or ".") .. "/resolve_lib_nvim.lua")
if not add_lib_nvim() then
  print("FAIL  cannot locate lib.nvim (a runtime dependency of replacer.nvim).")
  os.exit(1)
end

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

-- What is installed, and what pickers.nvim says: nil = not installed.
local installed = {}
local pickers_engine ---@type string|nil
local native_fallback ---@type string|nil

local NAMES = { "fzf-lua", "telescope", "pickers.config", "pickers.engines" }

local function stand_in()
  for _, name in ipairs(NAMES) do
    package.loaded[name] = nil
    package.preload[name] = function()
      error(name .. " is not installed here")
    end
  end
  for name in pairs(installed) do
    package.loaded[name] = {}
  end
  if pickers_engine then
    package.loaded["pickers.config"] = {
      get = function()
        return { engine = pickers_engine }
      end,
    }
    package.loaded["pickers.engines"] = {
      probe = function()
        return {}, native_fallback
      end,
    }
  end
end

local engine = require("replacer.pickers.engine")

---@param setting string replacer's `engine`
---@param pickers string|nil pickers.nvim's `engine`, nil: not installed
---@param have string[] the picker plugins that are installed
---@param fallback? string what pickers.nvim's "native" hands the rest to
---@return string|nil picker
---@return string|nil source
local function resolve(setting, pickers, have, fallback)
  installed, pickers_engine, native_fallback = {}, pickers, fallback
  for _, name in ipairs(have) do
    installed[name] = true
  end
  stand_in()
  return engine.resolve({ engine = setting })
end

local BOTH = { "fzf-lua", "telescope" }

---@param name string
---@param want string|nil
---@param source string|nil
---@param got string|nil
---@param got_source string|nil
local function is(name, want, source, got, got_source)
  check(
    name,
    got == want and got_source == source,
    ("got %s from %s"):format(tostring(got), tostring(got_source))
  )
end

is("pickers: telescope", "telescope", "pickers", resolve("auto", "telescope", BOTH))
is("pickers: fzf", "fzf", "pickers", resolve("auto", "fzf", BOTH))
is("pickers: auto is no choice", "fzf", "installed", resolve("auto", "auto", BOTH))
is("pickers: snacks has no picker here", "fzf", "installed", resolve("auto", "snacks", BOTH))
is(
  "pickers: native counts its fallback",
  "telescope",
  "pickers",
  resolve("auto", "native", BOTH, "telescope")
)
is(
  "pickers: native without a fallback",
  "fzf",
  "installed",
  resolve("auto", "native", BOTH, "native")
)
is("pickers: not installed", "fzf", "installed", resolve("auto", nil, BOTH))
is(
  "pickers: not installed, telescope only",
  "telescope",
  "installed",
  resolve("auto", nil, { "telescope" })
)
is(
  "pickers: names one that is not installed",
  "fzf",
  "installed",
  resolve("auto", "telescope", { "fzf-lua" })
)
is("replacer's own engine wins", "fzf", "config", resolve("fzf", "telescope", BOTH))
is("replacer's own engine wins too", "telescope", "config", resolve("telescope", "fzf", BOTH))
is("nothing installed", nil, nil, resolve("auto", "telescope", {}))

-- the run itself opens that picker
do
  local opened = {}
  package.loaded["replacer.pickers.fzf"] = {
    run = function()
      opened[#opened + 1] = "fzf"
    end,
  }
  package.loaded["replacer.pickers.telescope"] = {
    run = function()
      opened[#opened + 1] = "telescope"
    end,
  }
  local dispatch = require("replacer.dispatch")
  local items = { { id = 1, path = "a.txt", lnum = 1, col0 = 0, old = "x", line = "x" } }
  for _, pickers in ipairs({ "telescope", "fzf" }) do
    installed, pickers_engine = { ["fzf-lua"] = true, telescope = true }, pickers
    stand_in()
    dispatch.dispatch({ old = "x", new = "y" }, { engine = "auto" }, false, items, function() end)
  end
  check(
    "a run opens the picker pickers.nvim is set to",
    table.concat(opened, " ") == "telescope fzf",
    table.concat(opened, " ")
  )
end

-- :checkhealth names the picker a run opens, and who chose it
do
  local lines = {} ---@type string[]
  local function record(msg)
    lines[#lines + 1] = tostring(msg)
  end
  local real_health = vim.health
  vim.health = { start = record, ok = record, warn = record, error = record, info = record } --[[@as table]]
  local health = require("replacer.health")
  local function line_of(pickers)
    installed, pickers_engine = { ["fzf-lua"] = true, telescope = true }, pickers
    stand_in()
    lines = {}
    health.check()
    for _, line in ipairs(lines) do
      if line:find("Picker engine", 1, true) then
        return line
      end
    end
  end
  local followed, own = line_of("telescope"), line_of("auto")
  vim.health = real_health
  check(
    "health: the followed setting",
    followed == "Picker engine: auto (resolves to telescope, as pickers.nvim is set)",
    followed
  )
  check("health: replacer's own order", own == "Picker engine: auto (resolves to fzf-lua)", own)
end

print(string.format("\n%d passed, %d failed", pass, fail))
if fail > 0 then
  vim.cmd("cquit 1")
end
