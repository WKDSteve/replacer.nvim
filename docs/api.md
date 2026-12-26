# Lua API

The commands are the plugin's real interface; this is the surface for
scripting it from your own config. Everything else in `lua/replacer/` is
internal and may change without notice.

The same reference is available in-editor as `:help replacer-api`.

## `require("replacer").setup(opts)`

Applies configuration. Optional — the `:Replace*` commands register from
`plugin/replacer.lua` whether or not `setup()` is ever called, so a config
that is happy with the defaults can skip it entirely.

```lua
require("replacer").setup({ engine = "telescope" })
```

`opts` is an [`RP_Config`](configuration.md). An unknown (misspelled) option or
an invalid value is dropped with a warning and listed by `:checkhealth
replacer`; `require("replacer.config").get()` shows what actually took.

## `require("replacer").run(request)`

Executes a replace workflow — the same executor every `:Replace*` command
dispatches into.

```lua
---@param request RP_Request|string
---@param new_text? string
---@param scope?    string
---@param all?      boolean
```

The structured form takes an `RP_Request`
([`types/init.lua`](../lua/replacer/types/init.lua)):

```lua
require("replacer").run({
  old = "oldName",
  new = "newName",
  scope = "cwd",
  all = false,
  dry = true,
  export = nil,
  line_range = nil,
  overrides = { case_preserve = true },
  filters = { file_types = { "lua" }, globs = {}, exclude = { "node_modules" } },
})
```

A legacy positional form is still accepted and normalised into the above:

```lua
require("replacer").run("old", "new", "cwd", false)
```

`overrides` are per-run config values (the programmatic equivalent of the
`--flags`); `filters` narrows which files are searched.

### Run end: `User ReplacerDone`

Every `run()` (and so `:Replace`, `:Surround`, `:ReplaceRoot`, `:ReplaceHistory`,
`:ReplacePreset` and each pair of `:ReplaceBatch`; not `:ReplaceFNames`, which
renames files without it) fires `User ReplacerDone` exactly once when it is over, however it
ended. For an interactive run that is the end of the picker session: every
reopen, the apply and the apply-all confirmation included. `args.data`:

| field     | meaning                                                                                      |
| --------- | -------------------------------------------------------------------------------------------- |
| `reason`  | `applied`, `cancelled`, `no_matches`, `plan`, `quickfix`, `no_scope`, `no_picker` or `error` |
| `applied` | `true` when at least one spot was written                                                    |
| `files`   | files changed by this run                                                                    |
| `spots`   | spots changed by this run                                                                    |
| `old`     | searched text                                                                                |
| `new`     | replacement                                                                                  |

```lua
vim.api.nvim_create_autocmd("User", {
  pattern = "ReplacerDone",
  once = true,
  callback = function(args)
    if args.data.applied then
      vim.notify(("replaced %d spot(s)"):format(args.data.spots))
    end
  end,
})
```

The event is scheduled to a later tick, so the code that ended the run has
unwound when the handler runs. A plugin that wants to react to its own
`:Replace` arms a one-shot handler right before issuing the command.

## `require("replacer.config").get()`

Returns a deep copy of the current effective configuration. Mutating the
result has no effect on the plugin.

```lua
local cfg = require("replacer.config").get()
print(cfg.default_scope) --> "%"
```

`require("replacer.config").resolve(partial)` resolves a partial override
against the current state without mutating it — what the command layer uses
to build a per-run config from flags.

## In a tree view

`setup()` registers one action, `replacer.replace`, at
`lib.nvim.tree.registry`: "Replace in this file or folder". A tree that reads
the registry (the own tree of
[filetree.nvim](https://github.com/WKDSteve/filetree.nvim), `adapter =
"native"`) offers it on every node that is a file or a folder on disk, in its
context menu and its action list. It asks for the text to find and the text to
put in its place and runs `:Replace` with the node as the scope, so the matches
go through the same picker, dry run and undo as a `:Replace` typed by hand. An
empty replacement deletes; an empty search text or a cancelled question runs
nothing.

```lua
require("replacer").setup({
  tree = { key = "<leader>r" }, -- also on a key in the tree buffer
  -- tree = false,              -- not offered
})
```

Without a tree that reads the registry the entry is never looked at.
`require("replacer.integrations.tree").replace_in(path)` asks the same two
questions for any path.

## `require("replacer.hooks").on(event, fn)`

Registers a hook in addition to anything in `config.hooks`. Config hooks run
first, then registrations in the order they were made.

```lua
require("replacer.hooks").on("after_apply", function(ctx)
  print(string.format("%s: %d spot(s)", ctx.path, ctx.spots))
end)
```

`event` is one of `before_apply`, `after_apply`, `before_write`,
`after_write`; the `ctx` each one receives is tabulated in
[configuration.md](configuration.md#hooks). A `before_apply` hook returning
`false` skips that file. A hook error is caught and warned, never allowed to
abort the apply.

`on()` is strict: an unknown `event`, or a `fn` that is not a function, raises
right at the call (and registers nothing). Entries in `config.hooks` are more
lenient — a non-callable one is only reported as a warning when the hook runs.

`require("replacer.hooks").clear()` removes every programmatic registration
(`config.hooks` is untouched) — mainly for tests.
