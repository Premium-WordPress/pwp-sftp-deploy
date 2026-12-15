# Deploying to many servers (matrix + GitHub Environments)

Status: DESIGN, not yet run on GitHub. Build it in a test repository first and check every item marked (verify).

The action itself is identical for one server and for many: it only receives inputs. What changes is the calling
workflow. The action cannot read `secrets` or `vars`, and it does not know about environments, so there is no
"multi-server mode" switch in the action.

## Layout

- One GitHub **Environment** per target (name = server label, e.g. `site-a`, `site-b`). Two environments may point to the
  same server with a different `SFTP_REMOTE_DIR`.
- Every environment has the SAME names, different values:
  - secrets: `SFTP_SERVER`, `SFTP_USERNAME`, `SFTP_PASSWORD` (or `SFTP_SSH_PRIVATE_KEY`), optional `SFTP_KNOWN_HOSTS`
  - variables: `SFTP_REMOTE_DIR` (required), `SFTP_PORT` (optional, default 22)
- Do not define the same variable name at repository level as well; the docs do not say which scope wins.
- Every required value has to be created in every environment (there is no inheritance between environments).

## Triggers

- `push` on a fixed branch list (GitHub does not allow variables in `on.push.branches`).
- `workflow_dispatch` with an input that selects the servers (`all` or a comma separated list of environment names).
- Automatic deploys can be switched off without editing the file: repository variable `AUTO_DEPLOY` (anything but `true`
  turns pushes into no-ops; manual runs always work).

## Example workflow (draft)

```yaml
name: Deploy to servers

on:
  push:
    branches:
      - main
  workflow_dispatch:
    inputs:
      servers:
        description: 'Environment names separated by commas, or "all"'
        default: all
        type: string

permissions:
  contents: read

jobs:
  prepare:
    runs-on: ubuntu-latest
    outputs:
      servers: ${{ steps.pick.outputs.servers }}
    steps:
      - id: pick
        env:
          ALL: '["site-a","site-b","site-c"]'
          EVENT: ${{ github.event_name }}
          AUTO_DEPLOY: ${{ vars.AUTO_DEPLOY }}
          REQUESTED: ${{ inputs.servers }}
        run: |
          set -euo pipefail
          if [ "$EVENT" = push ] && [ "$AUTO_DEPLOY" != true ]; then
            echo 'servers=[]' >> "$GITHUB_OUTPUT"; exit 0
          fi
          if [ "$EVENT" = push ] || [ "${REQUESTED:-all}" = all ]; then
            echo "servers=$ALL" >> "$GITHUB_OUTPUT"; exit 0
          fi
          list=$(printf '%s' "$REQUESTED" | tr -d ' ' | jq -R -c 'split(",")')
          echo "servers=$list" >> "$GITHUB_OUTPUT"

  deploy:
    needs: prepare
    if: needs.prepare.outputs.servers != '[]'
    runs-on: ubuntu-latest
    name: Deploy ${{ matrix.server }}
    timeout-minutes: 30
    environment: ${{ matrix.server }}
    strategy:
      fail-fast: false
      max-parallel: 5
      matrix:
        server: ${{ fromJSON(needs.prepare.outputs.servers) }}
    concurrency:
      group: deploy-${{ matrix.server }}
      cancel-in-progress: false
    steps:
      - uses: actions/checkout@v5
        with:
          persist-credentials: false

      - name: Check connection and remote directory
        uses: Premium-WordPress/pwp-sftp-deploy@v1
        with:
          username: ${{ secrets.SFTP_USERNAME }}
          server: ${{ secrets.SFTP_SERVER }}
          ssh-private-key: ${{ secrets.SFTP_SSH_PRIVATE_KEY }}
          password: ${{ secrets.SFTP_PASSWORD }}
          known-hosts: ${{ secrets.SFTP_KNOWN_HOSTS }}
          remote-dir: ${{ vars.SFTP_REMOTE_DIR }}
          port: ${{ vars.SFTP_PORT }}
          check-only: true

      - name: Upload files via sftp
        uses: Premium-WordPress/pwp-sftp-deploy@v1
        with:
          username: ${{ secrets.SFTP_USERNAME }}
          server: ${{ secrets.SFTP_SERVER }}
          ssh-private-key: ${{ secrets.SFTP_SSH_PRIVATE_KEY }}
          password: ${{ secrets.SFTP_PASSWORD }}
          known-hosts: ${{ secrets.SFTP_KNOWN_HOSTS }}
          remote-dir: ${{ vars.SFTP_REMOTE_DIR }}
          port: ${{ vars.SFTP_PORT }}
```

(verify) `environment: ${{ matrix.server }}` is allowed (the docs list `matrix` among the contexts of `environment.name`).
(verify) A matrix with an empty list is an error, which is why the deploy job is skipped when the list is `[]`.

## Behaviour

- `fail-fast: false`: one failing server does not cancel the others. With the default (`true`) GitHub cancels all
  in-progress and queued matrix jobs, which could leave a server half uploaded. Finished servers are never rolled back.
- The check step runs per server inside the same job: a failing check stops only that server. A separate preflight job
  with `needs` would skip ALL deploys when one check fails (a job that needs a failed or skipped job is skipped).
- `max-parallel` limits simultaneous uploads. A matrix may have 256 jobs at most per run; concurrent job limits per plan are
  Free 20, Pro 40, Team 60, Enterprise 500. Jobs on hosted runners may run 6 hours at most.
- Cost: private repositories use the plan's included Actions minutes (Free about 2,000, Pro/Team about 3,000 Linux
  minutes per month, derived from the included dollar amounts). N servers are about N job minutes per run; confirm in
  Settings -> Billing.

## Safety for WordPress installations

- The action never deletes remote files. `put -r` into an existing directory adds and overwrites files only.
- It uploads every top-level entry of `source-dir`, including dotfiles. If the repository root contains `.htaccess` or
  `wp-config.php`, the server's version is overwritten. Keep such files out of the repository, or point `source-dir` at a
  sub-directory. An `exclude` input is planned.
- The target directories (`remote-dir`) must exist.
