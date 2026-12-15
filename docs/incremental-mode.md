# Incremental mode (planned for v2)

Status: DESIGN. `v1` always uploads everything and never deletes. A working prototype for a WordPress theme exists in a
private repository (manifest + planner script); this document describes what moves into the action.

## Goal

Upload only new or changed files, delete files that were removed from the repository, and never touch files the deploy
did not upload itself (uploads, caches, plugin-created files). Keep a full upload as the default.

Full upload already applies `.deployignore` with gitignore syntax rooted at `source-dir`, using `git check-ignore`.
Incremental mode should reuse that same file and those rules, not a second pattern language. The built-in names
(`.git`, `.github`, `.gitignore`, `.gitattributes`, `.deployignore`, `.DS_Store`) are always skipped at any depth,
in addition to `.deployignore`.

## Interface (proposed)

New inputs: `mode` (`full` default | `incremental`), `exclude` (rsync-style patterns or a path to a `.deployignore`),
`manifest-path` (default `<remote-dir>/.deploy-manifest.json`; prefer a path outside the web root), `dry-run`,
`full-upload`, `max-delete-ratio`.

## How it works

1. Build a bundle: `rsync -a --prune-empty-dirs --exclude '/.git/' --exclude '/.github/' --exclude-from=<excludes>` into a
   temporary directory outside the workspace.
2. Download the previous manifest from the server. Missing -> first deploy: upload everything, delete nothing.
3. A planner hashes every bundle file (sha256) and compares it with the manifest. It writes an sftp batch file and a new
   manifest.
4. Batch order: `-mkdir` for new directories, `put` for changed files (non-PHP first, PHP last), `-rm` for removed
   files, `-rmdir` for emptied directories, and the NEW MANIFEST LAST, so an interrupted deploy is repeated by the next run.
   A leading `-` makes sftp ignore the error of that command.
5. Post a summary to `$GITHUB_STEP_SUMMARY`.

## Safety rules (keep)

- Unusable previous manifest (missing, wrong version, unsafe entries) -> upload everything, delete nothing.
- Manifest paths must be relative, without `..`, and made of allow-listed characters, because deletions are driven by it.
- File names must match `^[A-Za-z0-9 ._/@+=,~()%#&-]+$`; anything else stops the plan (batch files have no reliable
  escaping for glob characters and quotes). Symlinks and an empty bundle stop the plan. Consider supporting UTF-8
  (Hungarian accents) only together with a tested quoting strategy.
- Deleting at least 100 files AND more than half of the previously deployed files stops the plan unless `full-upload`.
- `dry-run` prints the plan and changes nothing.
- Optional one-time purge of files that are tracked in git but excluded by the exclude list.

## Testing

No sftp server in the sandbox: unit-test the planner with fixture bundles and manifests, then verify with real runs in a
small consumer repository before using it on a large theme (full upload of a theme with ~1,700 files takes about 12 minutes).
