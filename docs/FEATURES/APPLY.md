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
(`--all`, or applying all or several matches in the picker; with `--lsp` also a
single one, because the rename may reach other files);
`:ReplaceUndo[!] [id]` restores files from that snapshot (most recent when
`[id]` is omitted). A file changed since the replace is left alone unless `!`,
and so is a file the run is not known to have changed. The snapshot is taken
right before the first write: a run answered with "no" or "Quit" leaves no
checkpoint, and neither does one that replaced nothing (every file refused or
skipped): its checkpoint is removed. An ALL run has one checkpoint, also with
`--confirm-per-file` and its pickers; in the picker every apply has its own.

A file is kept as its bytes on disk and, when its buffer had unsaved changes, as
the text of the buffer. `:ReplaceUndo` brings back both: the old bytes on disk,
and your unsaved changes as unsaved changes in the buffer (which is opened again
if it was closed). When you saved them yourself after the replace, they stay
saved, without the replacement. A file that did not exist before the replace is
not deleted: it gets the text from before. A snapshot that cannot be read is
named.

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

The rename also reaches files the search did not name. They are treated like
the files of a text replace: `safe_mode` and `before_apply` are asked for each
of them, `--checkpoint` snapshots them before the first change, and they are
written. Three things are particular to a rename:

- **One refusal stops the symbol.** Before anything is changed, every file of
  the rename is checked. When one may not be changed, the symbol is renamed in
  none, and its matches are not replaced as text either. That is the case when
  `safe_mode` or `before_apply` refuses it, when it is read-only, when it
  changed after the server was asked, when the old name is not where the server
  wants to rename (it knows an older text), when the server replaces more than the
  old name (`foo-bar` or `$foo` as a whole), and when the edits overlap those of
  another symbol. The message (`lsp_refused`) names the file and the reason.
  So a server that renames the symbol in another spelling elsewhere (`my-comp`
  beside `MyComp`) is refused, too.
  Other symbols of the run are still renamed. A write that fails later all the
  same (a full disk, a locked file) does not take the other files back: it is
  reported, and `:ReplaceUndo` restores them.
- **Unsaved work is not written.** A buffer that had unsaved changes before gets
  the rename but is not saved; the message `lsp_unsaved` names it, and the
  closing line does not count it.
  `:ReplaceUndo` takes the rename out of the buffer again and does not write the
  file, unless you have saved it since.
- **No file operations.** A rename for which the server also wants to rename,
  create or delete files is not applied, because `:ReplaceUndo` could not take
  it back. `vim.lsp.buf.rename()` does it.

- **Module:** `lsp_rename.lua` (`M.looks_like_identifier`,
  `M.try_rename_batch`)
- **Config:** `opts.lsp` (default `false`)
- **Usercmds:** `--lsp` flag on `:Replace`
