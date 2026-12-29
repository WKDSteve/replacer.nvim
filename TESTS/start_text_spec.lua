-- A start of a program that is not there names it, not the placeholder path lib.nvim starts it as.

local this_file = debug.getinfo(1, "S").source:sub(2):gsub("\\", "/")
dofile((this_file:match("^(.*)/[^/]+$") or ".") .. "/own_dirs.lua")
vim.opt.rtp:prepend(vim.fn.getcwd())
for _, dep in ipairs({ vim.env.LIB_NVIM_DIR or "", vim.fn.getcwd() .. "/../lib.nvim" }) do
  if dep ~= "" and vim.fn.isdirectory(dep) == 1 then
    vim.opt.rtp:prepend(dep)
    break
  end
end

local failed = 0
local H = {
  ok = function(cond, what)
    if not cond then
      failed = failed + 1
      print("FAIL  " .. what)
    end
  end,
}

local start_argv = require("replacer.start_argv")
local start_text = require("replacer.start_text")
local missing = "replacer-no-such-program"

local function names_the_program(raised, what)
  local text = tostring(raised)
  H.ok(
    text:find(missing, 1, true) ~= nil or text:find("ENOENT", 1, true) ~= nil,
    what .. ": " .. text
  )
  H.ok(text:find("not on PATH", 1, true) == nil, what .. " shows the placeholder path: " .. text)
end

-- nothing is started: the stand-ins raise what Neovim raises for a program that is not there
local system, jobstart = vim.system, vim.fn.jobstart
local function missing_program(argv)
  error("ENOENT: no such file or directory (cmd): '" .. argv[1] .. "'", 0)
end
rawset(vim, "system", missing_program)
rawset(vim.fn, "jobstart", missing_program)

local results = {}
for _, name in ipairs({ "system", "jobstart" }) do
  results[name] = { pcall(start_text[name], start_argv({ missing })) }
end
-- a protected start, as the call sites do it
local ran, why = pcall(vim.system, start_argv({ missing }))

rawset(vim, "system", system)
rawset(vim.fn, "jobstart", jobstart)

for name, result in pairs(results) do
  H.ok(not result[1], name .. " raises")
  names_the_program(result[2], name)
end
H.ok(not ran, "a missing program does not start")
names_the_program(start_text.text(why), "pcall")

print(failed == 0 and "PASS  start_text" or "start_text failed")
os.exit(failed == 0 and 0 or 1)
