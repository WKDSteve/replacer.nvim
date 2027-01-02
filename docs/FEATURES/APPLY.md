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
`[id]` is omitted). A file changed since the replace is left alone unless `!`, one that the replace skipped as well. The snapshot is taken right before the first write: a run
answered with "no" or "Quit" leaves no checkpoint.

With `--lsp` a checkpoint is always made, whatever `checkpoint` says: the
server changes files you did not choose. An ALL run has one, in the picker
every apply has its own, a single entry included.

The newest 50 checkpoints are kept: when a new one is complete, the oldest
beyond `checkpoint_max_entries` are deleted for good. One made less than two
hours ago is never deleted, nor is anything replacer did not make.

- **Module:** `checkpoint.lua` (`M.create`, `M.list`, `M.undo`,
  `M.register`)
- **Config:** `opts.checkpoint` (default `false`),
  `opts.checkpoint_max_entries` (default `50`, `0` or `false`: no limit)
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
already is left alone and reported (`lsp_held`). An answer that is no edit at
all is reported, too (`lsp_unreadable`): only the matches are replaced then, as
text. How many matches were replaced as text because no server renamed them is
said once, at the end of the run (`lsp_as_text`): a text edit may also hit a
string, a comment or another symbol of that name.

The server may rename in files the search did not find. All of its files are
treated like those of a text replace:

- `safe_mode` and a `before_apply` hook can keep the server out of a file (the
  hook gets the matches of the search in that file, for some files none). The
  file stays as it is and is named (`lsp_left_out`); the rest of the rename
  goes on.
- A file the answer does not fit is left out in the same way: it was changed
  (buffer or disk) while the server worked, it is not on disk, its edits
  overlap, two servers disagree about it, or it cannot be written.
- Before anything is changed you are asked, once per run at most and only when
  there is something to warn about: files that will be left out, files with
  unsaved changes of yours that would be written along, and changes the server
  wants confirmed. The question names them, and the files you did not choose.
  "No" changes nothing and ends the run as cancelled; "Yes" goes on with the
  rest, and does what the server wants confirmed. A rename that writes every
  match asks nothing. In a review file by file or in the picker, whatever a
  later apply would have to ask about is left out and named.
- Where nobody can be asked (no UI, or `confirm_all`, `confirm_wide_scope` and
  `confirm_per_file` ask nothing for this run, as for each pair of
  `:ReplaceBatch`), files with unsaved changes of yours and changes the server
  wants confirmed are left out and named, and the rest goes on.
- The files are written, with the write hooks, and those the search did not
  find are named (`lsp_beyond`). With `write_changes = false`, or when the
  edit or a write failed, the unsaved ones are named instead (`lsp_unsaved`).
- A checkpoint is always made and holds them too, `:ReplaceUndo` brings them back. When
  the server itself creates, renames or deletes a file, that is named
  (`lsp_operated`): undo brings back the old file, but leaves the new one. The
  checks above cover such a file, too, and one with unsaved changes is not
  deleted.
- With an unsaved line above a match the server is not asked: another word
  stands at its place.

- **Module:** `lsp_rename.lua` (`M.looks_like_identifier`,
  `M.prepare`), `lsp_write.lua` (`M.rename`)
- **Config:** `opts.lsp` (default `false`), `opts.confirm_all` (default `true`)
- **Usercmds:** `--lsp` flag on `:Replace`
