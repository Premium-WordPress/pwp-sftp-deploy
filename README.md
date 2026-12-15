# pwp-sftp-deploy

GitHub Action (composite) that uploads a repository, or a sub-directory of it, to a server with the
OpenSSH `sftp` client of the GitHub runner. It replaces `wlixcc/SFTP-Deploy-Action`.

- Key **or** password authentication (the key is used when it is set).
- Optional pinned host key, otherwise trust on first use (with a warning).
- Every top-level entry of the source directory is uploaded with `put -r`, dotfiles such as `.htaccess` included.
  `.git`, `.github`, `.gitignore`, `.gitattributes`, `.deployignore` and `.DS_Store` are skipped.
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
| `check-only` | no | `false` | `true` only logs in and checks that `remote-dir` exists (`cd` + `pwd`); nothing is uploaded. Fails the step otherwise. |
| `source-dir` | no | `.` | Directory relative to the workspace. An empty value means the repository root. |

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
