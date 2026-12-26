-- Headless test: the blocking subprocess calls outside the search itself have a time limit, and a
-- call that was cut short (limit, signal) never counts as an answer: a list of files or types that
-- may be incomplete searches nothing, and a query check that did not finish writes nothing.
-- Run:  nvim -l TESTS/subprocess_limits_spec.lua

vim.opt.runtimepath:append(vim.fn.getcwd())

local this_file = debug.getinfo(1, "S").source:sub(2):gsub("\\", "/")
local dir = this_file:match("^(.*)/[^/]+$") or "."
for _, dep in ipairs({ "resolve_lib_nvim", "resolve_ui_nvim" }) do
  if not dofile(dir .. "/" .. dep .. ".lua")() then
    print("FAIL  cannot locate a runtime dependency of replacer.nvim (" .. dep .. ").")
    os.exit(1)
  end
end

local warnings = {}
package.loaded["replacer.util.notify"] = {
  info = function() end,
  error = function() end,
  warn = function(msg)
    warnings[#warnings + 1] = msg
  end,
}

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

local real_system = vim.system

--- Replace vim.system for commands that carry `flag`: `answer(opts)` is what `:wait()` returns.
local function fake(flag, answer)
  vim.system = function(args, opts, on_exit)
    if not vim.tbl_contains(args, flag) then
      return real_system(args, opts, on_exit)
    end
    return {
      wait = function()
        return answer(opts or {})
      end,
    }
  end
end

--- A call that hits its limit. Without a limit it would end by itself, with the whole answer: so
--- a missing limit shows as a success here.
local function times_out(stdout)
  return function(opts)
    if opts.timeout then
      return { code = 124, signal = 15, stdout = "", stderr = "" }
    end
    return { code = 0, signal = 0, stdout = stdout, stderr = "" }
  end
end

--- Ended by a signal, as POSIX reports it: exit code 0 and the output up to that point.
local function killed(stdout)
  return function()
    return { code = 0, signal = 9, stdout = stdout, stderr = "" }
  end
end

-- 1) `--type`/`--glob` on a named file (rg --files) and on a never saved one (rg --type-list)
if vim.fn.executable("rg") == 1 then
  local rg = require("replacer.rg")
  local root = vim.fn.tempname()
  vim.fn.mkdir(root, "p")
  local on_disk = root .. "/b.lua"
  vim.fn.writefile({ "needle" }, on_disk)

  local unsaved = root .. "/new.lua"
  local buf = vim.api.nvim_create_buf(true, false)
  vim.api.nvim_buf_set_name(buf, unsaved)
  vim.api.nvim_buf_set_lines(buf, 0, -1, false, { "needle" })
  vim.bo[buf].modified = true

  local function search(path, over)
    local cfg = vim.tbl_extend("force", {
      literal = true,
      search_engine = "ripgrep",
      hidden = true,
      file_types = {},
      globs = {},
      exclude = {},
    }, over)
    local got
    rg.collect_async("needle", { path }, cfg, function(items, err)
      got = { items = items, err = err }
    end)
    vim.wait(10000, function()
      return got ~= nil
    end, 20)
    return got or {}
  end

  local function refused(name, got, why)
    check(
      name .. ": is an error that says why",
      got.err ~= nil and tostring(got.err.cause):find(why, 1, true) ~= nil,
      vim.inspect(got)
    )
    check(name .. ": has no matches", got.items == nil, vim.inspect(got.items))
  end

  local globs = { globs = { "*.lua" } }
  fake("--files", times_out(on_disk .. "\n"))
  refused("rg --files at its limit", search(on_disk, globs), "rg --files did not finish within")
  fake("--files", killed(on_disk .. "\n"))
  refused("rg --files killed", search(on_disk, globs), "ended by signal 9")
  fake("--files", function()
    return nil
  end)
  refused("rg --files that never ends", search(on_disk, globs), "did not finish within")

  local types = { file_types = { "lua" } }
  fake("--type-list", times_out("lua: *.lua\n"))
  refused(
    "rg --type-list at its limit",
    search(unsaved, types),
    "rg --type-list did not finish within"
  )
  fake("--type-list", killed("lua: *.lua\n"))
  refused("rg --type-list killed", search(unsaved, types), "ended by signal 9")

  vim.system = real_system
  vim.api.nvim_buf_delete(buf, { force = true })
  vim.fn.delete(root, "rf")
else
  print("n/a  rg is not installed: the --type/--glob calls are not checked")
end

-- 2) `<Tab>` on `--type=`
if vim.fn.executable("rg") == 1 then
  local answer, probes, limit
  package.loaded["lib.nvim.system.job"] = {
    start_blocking = function(opts)
      probes, limit = probes + 1, opts.timeout_ms
      return answer
    end,
  }
  local argtypes = require("replacer.argtypes")
  argtypes.register()
  local rg_type = require("lib.nvim.bindings.usercmd.composer.argtypes").get("RP_RG_TYPE")

  for name, result in pairs({
    ["at its limit"] = { code = 124, signal = 15, stdout = "lua: *.lua\n" },
    ["killed"] = { code = 0, signal = 9, stdout = "lua: *.lua\n" },
  }) do
    argtypes._reset_cache()
    answer, probes, warnings = result, 0, {}
    local first, second = rg_type.complete(""), rg_type.complete("")
    vim.wait(200, function()
      return #warnings > 0
    end, 10)
    check("completion " .. name .. ": no partial list", #first == 0 and #second == 0, first[1])
    check(
      "completion " .. name .. ": one probe with a limit",
      probes == 1 and limit == 2000,
      probes
    )
    check(
      "completion " .. name .. ": says so once",
      #warnings == 1 and warnings[1]:find("rg --type-list", 1, true) ~= nil,
      vim.inspect(warnings)
    )
  end
else
  print("n/a  rg is not installed: the completion probe is not checked")
end

-- 3) fzf-lua: the check whether the query shows the marked rows
do
  package.loaded["ui.kit.confirm"] = {
    open = function(opts)
      opts.on_answer(true)
    end,
  }
  local call
  package.loaded["fzf-lua"] = {
    fzf_exec = function(source, opts)
      call = { source = source, opts = opts }
    end,
  }
  local fzfp = require("replacer.pickers.fzf")
  local items = {
    { id = 1, path = "a.txt", lnum = 1, col0 = 0, old = "foo", line = "foo bar" },
    { id = 2, path = "a.txt", lnum = 2, col0 = 4, old = "foo", line = "baz foo" },
  }

  local function accept(answer)
    fake("--filter", answer)
    local applied = 0
    fzfp.run("foo", items, "bar", { keymaps = {}, confirm_all = false }, function()
      applied = applied + 1
    end)
    warnings = {}
    call.opts.actions["default"]({ call.source[1] }, { last_query = "foo" })
    vim.system = real_system
    return applied
  end

  check("fzf control: the query matches, the row is written", accept(function()
    return { code = 0, signal = 0 }
  end) == 1)
  for name, answer in pairs({
    ["at its limit"] = times_out(""),
    ["killed"] = killed(""),
    ["that never ends"] = function()
      return nil
    end,
  }) do
    local applied = accept(answer)
    check("fzf check " .. name .. ": writes nothing", applied == 0, applied)
    check(
      "fzf check " .. name .. ": says so",
      #warnings == 1 and warnings[1]:find("did not finish", 1, true) ~= nil,
      vim.inspect(warnings)
    )
  end
end

print(string.format("\n=== %d passed, %d failed ===", pass, fail))
if fail > 0 then
  vim.cmd("cquit 1")
end
