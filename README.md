# pwp-sftp-deploy

GitHub Action (composite) that uploads a repository, or a sub-directory of it, to a server with the
OpenSSH `sftp` client of the GitHub runner. It replaces `wlixcc/SFTP-Deploy-Action`.

- Key **or** password authentication (the key is used when it is set).
- Optional pinned host key, otherwise trust on first use (with a warning).
- Every top-level entry of the source directory is uploaded with `put -r`, dotfiles such as `.htaccess` included.
  `.git`, `.github`, `.gitignore`, `.gitattributes`, `.deployignore` and `.DS_Store` are skipped at any depth.
  They are metadata, not site content, so skipping a nested copy does not remove a file the site serves.
  A `.deployignore` file in the source directory skips more paths, including nested ones, using gitignore syntax.
- `check-only: true` logs in and checks that `remote-dir` exists, then stops. Nothing is uploaded, and `.deployignore` is not read.
- The action never deletes remote files and never creates the remote directory: it has to exist.
- This repository is public, so it must never contain secrets. They stay in the calling repositories.

## Usage

```yaml
name: SFTP Deploy

on:
  push:
    branches:
      - main
  workflow_dispatch:

permissions:
  contents: read

concurrency:
  group: sftp-deploy-${{ github.ref }}
  cancel-in-progress: false

jobs:
  deploy_job:
    runs-on: ubuntu-latest
    name: SFTP Deploy
    timeout-minutes: 30
    steps:
      - name: Checkout
        uses: actions/checkout@v5
        with:
          persist-credentials: false

      - name: Upload files via sftp
        uses: Premium-WordPress/pwp-sftp-deploy@v1
        with:
          username: ${{ secrets.SFTP_USERNAME }}
          server: ${{ secrets.SFTP_SERVER }}
          ssh-private-key: ${{ secrets.SFTP_SSH_PRIVATE_KEY }}
          password: ${{ secrets.SFTP_PASSWORD }}
          known-hosts: ${{ secrets.SFTP_KNOWN_HOSTS }}
          remote-dir: /example.com/htdocs
          port: 22
          source-dir: .
```

`remote-dir`, `port` and `source-dir` are not sensitive, so the simplest way is to write them directly into the
workflow as above. They can also come from repository variables, for example when one workflow file is shared
between several repositories:

```yaml
          remote-dir: ${{ vars.SFTP_REMOTE_DIR }}
          port: ${{ vars.SFTP_PORT }}
          source-dir: ${{ vars.SFTP_SOURCE_DIR }}
```

Empty values are fine for `port` (22) and `source-dir` (the repository root); `remote-dir` is always required.

If the files are built in an earlier step (for example into `deploy-bundle`), set `source-dir: deploy-bundle` directly.
The `.deployignore` file, when there is one, is read from that directory.

## Excluding files

These names are never uploaded, at the top level or inside a directory: `.git`, `.github`, `.gitignore`, `.gitattributes`, `.deployignore` and `.DS_Store`. They are metadata, not site content, so skipping them at any depth is safe: a nested `.gitignore` or `.DS_Store` is not part of the site. This list applies even when `.deployignore` is missing. A pattern in `.deployignore` cannot put them back.

Anything else stays unless the source directory contains a `.deployignore`. A missing file is not an error. An empty file, or one that contains only comments and blank lines, uploads everything except the built-in names. If `git` is not installed and `.deployignore` exists, the step fails with a clear error. If the patterns exclude every file, the step fails with `Nothing to upload.`

The syntax is the same as `.gitignore`, and the runner's `git` (`check-ignore`) reads `.deployignore` only. A `.gitignore` in the project is not uploaded, and its rules are not applied. Patterns are rooted at `source-dir`, not at the repository root. With `source-dir: deploy-bundle`, `/wp-config.php` matches `deploy-bundle/wp-config.php`.

- Blank lines and `#` comments are ignored.
- `!` negates an earlier pattern. A file stays excluded when a parent directory is excluded.
- A trailing `/` matches only directories.
- A pattern with no `/` matches in every directory under `source-dir`. A pattern that contains a `/` is relative to `source-dir`.
- `*` matches any string except `/`, including names that start with `.`. `?` matches one character. `**` matches across directories.

```gitignore
/wp-config.php
/.htaccess
```

`/wp-config.php` and `/.htaccess` match those files at the root of `source-dir`. The host name `example.com` in the workflow above is only a placeholder.

Matched paths are omitted from the upload. Files already on the server are left as they are: this action still never deletes remote files and never creates the remote directory. `check-only` does not read `.deployignore` and does not upload.

## Inputs

| Input | Required | Default | Description |
| --- | --- | --- | --- |
| `username` | yes | | SFTP user name. |
| `server` | yes | | Host name or IP address. |
| `remote-dir` | yes | | Target directory as the SFTP user sees it (it can be a chrooted path, for example `/example.com/htdocs`). |
| `ssh-private-key` | one of the two | | The whole private key file, including the `-----BEGIN ...-----` and `-----END ...-----` lines. No passphrase. |
| `password` | one of the two | | Used only when no key is given. |
| `known-hosts` | no | | Output of `ssh-keyscan -H <server>`. Pins the host key (`StrictHostKeyChecking=yes`). |
| `port` | no | `22` | An empty value means 22. |
| `check-only` | no | `false` | `true` only logs in and checks that `remote-dir` exists (`cd` + `pwd`); nothing is uploaded. Fails the step otherwise. Does not read `.deployignore`. |
| `source-dir` | no | `.` | Directory relative to the workspace. An empty value means the repository root. Optional `.deployignore` in this directory; its patterns are rooted here. |

Keep `remote-dir`, `port` and `source-dir` out of the secrets, either directly in the workflow or in repository
**variables**: GitHub replaces every secret value with `***` in the logs, and a secret such as `22` or `.` would
garble them.

Only credentials belong in secrets: `SFTP_USERNAME`, `SFTP_SERVER`, `SFTP_SSH_PRIVATE_KEY` or `SFTP_PASSWORD`, and optionally `SFTP_KNOWN_HOSTS`.

## Finding the remote directory

Many hosts chroot SFTP users, so the path is not the one you see over SSH. Log in with `sftp user@server`, run
`pwd` and `ls`, and use the path from there.

## More documentation

- [Deploying to many servers](docs/multi-server.md) (matrix + GitHub Environments, design)
- [Incremental mode](docs/incremental-mode.md) (planned for v2)

## Versioning

Use the moving major tag (`@v1`) in the repositories. Fixes go into `v1`; a breaking change gets `v2`. To pin a run
to an exact state, use a full commit SHA instead.

```bash
git tag -a v1.0.0 -m "Release 1.0.0"
git tag -fa v1 -m "v1" && git push origin v1.0.0 && git push -f origin v1
```
