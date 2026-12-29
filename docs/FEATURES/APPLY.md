# Apply

What happens once matches are collected and you commit to changing them:
planning without writing, safety nets around the write itself, and
extensibility hooks around the whole pipeline.

## Plan/review without applying

`--dry` computes stats and a diff without writing anything; `--export`
writes the plan as a patch or JSON file instead of (or alongside) showing
it.

- **Module:** `export.lua` (`M.build_results`, `M.build_patch`,
  `M.build_json`, `M.write_export`), `dispatch.lua` (`plan`)
- **Usercmds:** `--dry`, `--export={path}` flags on `:Replace`

## Safe-mode

`--safe` skips read-only, oversized, and binary files instead of touching
them, once enabled.

- **Module:** `apply.lua` (`safe_mode_skip_reason`, `is_binary_file`)
- **Config:** `opts.safe_mode` (default `false`), `opts.max_file_size`
  (default 5 MiB), `opts.skip_binary` (default `true`)
- **Usercmds:** `--safe` flag on `:Replace`

## Quickfix/location-list export

`--to-quickfix` / `--to-loclist` send the raw match list to the
quickfix/location list and open it, without writing any changes.

- **Module:** `export.lua` (`M.to_qf_entries`, `M.send_to_quickfix`)
- **Usercmds:** `--to-quickfix`, `--to-loclist` flags on `:Replace`

## Per-file confirmation

`--confirm-per-file` prompts All/Skip/Only-some/Quit for each file
individually instead of one global "apply ALL?" confirmation; supersedes
`confirm_all`/`confirm_wide_scope` when enabled. "Only some" hands the file
to the picker; once that picker is closed and its apply has finished, the
prompts go on with the remaining files. No prompt opens over the open picker.

- **Module:** `perfile.lua` (`M.run`)
- **Config:** `opts.confirm_per_file` (default `false`)
- **Usercmds:** `--confirm-per-file` flag on `:Replace`

## Checkpoint + undo

`--checkpoint` snapshots every about-to-be-touched file before an ALL apply
(`--all`, or applying all or several matches in the picker);
`:ReplaceUndo[!] [id]` restores files from that snapshot (most recent when
`[id]` is omitted). A file changed since the replace is left alone unless `!`. The snapshot is taken right before the first write: a run
answered with "no" or "Quit" leaves no checkpoint. With `--lsp` it also holds
the files the language server changes; such a rename gets a checkpoint even when
it was started from a single entry in the picker.

- **Module:** `checkpoint.lua` (`M.create`, `M.list`, `M.undo`,
  `M.register`)
- **Config:** `opts.checkpoint` (default `false`)
- **Usercmds:** `--checkpoint` flag on `:Replace`, `:ReplaceUndo [id]` (see
  [BINDINGS.md](../BINDINGS.md#user-commands))

## Hook system

`config.hooks` (via `setup()`) and `require("replacer.hooks").on(event, fn)`
(programmatically) both register `before_apply`/`after_apply`/
`before_write`/`after_write` callbacks around the apply pipeline. Config
hooks run first; a hook error is caught and warned, never allowed to abort
the apply. A `before_apply` hook may return `false` to veto (skip) that
file.

- **Module:** `hooks.lua` (`M.on`, `M.run`, `M.clear`)
- **Config:** `opts.hooks` (`{ before_apply = fn|fn[], ... }`, default `{}`)

## Soft LSP-driven rename

`--lsp` tries an LSP-driven rename first for matches whose old/new text both
look like plain identifiers and whose buffer has an LSP client that
supports rename; always falls back to a plain text edit otherwise. A match that
is only part of a longer name (`foo` in `foobar`) is a plain text edit, too.
Nothing is ever renamed twice: a match the server's edit may have changed
already is left alone and reported (`lsp_held`).

The files of the rename go the way of every replace: `safe_mode`, the hooks,
`--checkpoint` with `:ReplaceUndo`, `write_changes` and the result message all
cover them, a file without a match of the search as well.

- Files you did not choose are named in a second question (`confirm_lsp`) when
  questions are on (`confirm_all`, `confirm_wide_scope` or
  `--confirm-per-file`). After a single entry taken in the picker, and with
  questions off, they are named in a message instead.
- Unsaved changes of your own in a renamed file are written with the rename, as
  in every replace, and `--lsp` says so. In a file you did not choose that needs
  the question; without one the rename is refused.
- A rename is refused before anything is changed (`lsp_refused`, with the
  reason) when the server also creates, renames or deletes files
  (`:ReplaceUndo` could not take that back; use `vim.lsp.buf.rename()`), when a
  file has changed since the server read it, or when it names something that is
  no file on disk.
- A file that `safe_mode`, a `before_apply` hook or a write error keeps out is
  named: the rename is incomplete then (`lsp_incomplete`, `lsp_unsaved`).

- **Module:** `lsp_rename.lua` (`M.looks_like_identifier`, `M.plan`,
  `M.outdated`, `M.apply_file`)
- **Config:** `opts.lsp` (default `false`)
- **Usercmds:** `--lsp` flag on `:Replace`
