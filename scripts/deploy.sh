#!/usr/bin/env bash
# Uploads the top-level entries of a directory with the runner's OpenSSH sftp client.
# A .deployignore file in the source directory (gitignore syntax) drops matching paths
# at any depth. Built-in names are always dropped. Nothing is deleted on the server.
# All settings arrive as INPUT_* environment variables (see action.yml).
set -euo pipefail
umask 077

INPUT_PORT="${INPUT_PORT:-22}"
INPUT_SOURCE_DIR="${INPUT_SOURCE_DIR:-.}"
if [ -z "${INPUT_REMOTE_DIR:-}" ]; then
  echo '::error::The remote-dir input is empty. Set the SFTP_REMOTE_DIR repository variable.'
  exit 1
fi
if [ -z "${INPUT_USERNAME:-}" ] || [ -z "${INPUT_SERVER:-}" ]; then
  echo '::error::The username or server input is empty. Check the SFTP_USERNAME and SFTP_SERVER secrets.'
  exit 1
fi
if [ ! -d "$INPUT_SOURCE_DIR" ]; then
  echo "::error::Source directory not found: $INPUT_SOURCE_DIR"
  exit 1
fi
source_label="$INPUT_SOURCE_DIR"
INPUT_SOURCE_DIR=$(cd "$INPUT_SOURCE_DIR" && pwd)
if [ -n "${INPUT_PASSWORD:-}" ]; then
  echo "::add-mask::$INPUT_PASSWORD"
fi

work="${RUNNER_TEMP:-/tmp}/sftp_deploy"
mkdir -p "$work"
keyfile="$work/key"
batchfile="$work/batch"
known_hosts="$work/known_hosts"
cleanup() {
  rm -rf "$work"
}
trap cleanup EXIT

# Authentication: SSH key (INPUT_SSH_PRIVATE_KEY) or, as a fallback, password (INPUT_PASSWORD).
# A key written without a final LF or with CRLF fails with "error in libcrypto", so normalise it.
if [ -n "${INPUT_SSH_PRIVATE_KEY:-}" ]; then
  printf '%s' "$INPUT_SSH_PRIVATE_KEY" | tr -d '\r' > "$keyfile"
  if [ -n "$(tail -c 1 "$keyfile")" ]; then
    printf '\n' >> "$keyfile"
  fi
  chmod 600 "$keyfile"
  if ! ssh-keygen -y -f "$keyfile" > /dev/null; then
    echo '::error::The ssh-private-key input is not a valid private key.'
    exit 1
  fi
  sftp_cmd=(sftp)
  auth_opts=(-o BatchMode=yes -o IdentitiesOnly=yes -i "$keyfile")
elif [ -n "${INPUT_PASSWORD:-}" ]; then
  if ! command -v sshpass > /dev/null; then
    sudo apt-get install -y -qq sshpass
  fi
  export SSHPASS="$INPUT_PASSWORD"
  # sftp -b forces BatchMode=yes, which disables password prompts, so BatchMode=no must come first.
  sftp_cmd=(sshpass -e sftp)
  auth_opts=(-o BatchMode=no -o PubkeyAuthentication=no -o PreferredAuthentications=password,keyboard-interactive)
else
  echo '::error::Neither ssh-private-key nor password is set (SFTP_SSH_PRIVATE_KEY / SFTP_PASSWORD secret).'
  exit 1
fi

# Host key: pinned when the INPUT_KNOWN_HOSTS secret is set (output of `ssh-keyscan -H <server>`),
# otherwise trusted on first use (not protected against a man-in-the-middle).
if [ -n "${INPUT_KNOWN_HOSTS:-}" ]; then
  printf '%s\n' "$INPUT_KNOWN_HOSTS" | tr -d '\r' > "$known_hosts"
  hostcheck=yes
else
  echo '::warning::known-hosts is not set (SFTP_KNOWN_HOSTS secret) - the host key is not pinned.'
  : > "$known_hosts"
  hostcheck=accept-new
fi

# check-only: log in and make sure the remote directory exists, upload nothing.
# This runs before .deployignore and before any staging, so it does not read that file or call git.
if [ "${INPUT_CHECK_ONLY:-false}" = 'true' ]; then
  printf 'cd "%s"\npwd\n' "$INPUT_REMOTE_DIR" > "$batchfile"
  echo "Checking the connection and the remote directory $INPUT_REMOTE_DIR (check-only, nothing is uploaded)"
  if "${sftp_cmd[@]}" "${auth_opts[@]}" \
      -b "$batchfile" \
      -P "$INPUT_PORT" \
      -o ConnectTimeout=10 \
      -o ServerAliveInterval=15 \
      -o ServerAliveCountMax=4 \
      -o UserKnownHostsFile="$known_hosts" \
      -o StrictHostKeyChecking="$hostcheck" \
      "${INPUT_USERNAME}@${INPUT_SERVER}"; then
    echo "Check passed: the server is reachable and $INPUT_REMOTE_DIR exists."
    exit 0
  fi
  echo "::error::Check failed: cannot log in to the server or the remote directory does not exist."
  exit 1
fi

# Stage a filtered copy, then upload each top-level entry with put -r (dotfiles included).
# put -r of the original tree would send nested files that .deployignore names, and sftp
# has no exclude flag. The batch only uploads; it never deletes and never creates remote-dir.
# Hardlinks are used for regular files so the stage does not duplicate file contents.
stage="$work/stage"
rm -rf "$stage"
mkdir -p "$stage"
paths="$work/paths"
: > "$paths"
declare -A ignored=()

# These names are skipped at any depth, even when .deployignore negates them.
builtin_prune=( -name .git -o -name .github -o -name .gitignore -o -name .gitattributes -o -name .deployignore -o -name .DS_Store )

use_ignore=0
if [ -f "$INPUT_SOURCE_DIR/.deployignore" ]; then
  if [ ! -r "$INPUT_SOURCE_DIR/.deployignore" ]; then
    echo '::error::Cannot read .deployignore in the source directory.'
    exit 1
  fi
  if ! command -v git > /dev/null; then
    echo '::error::git is required to apply .deployignore patterns.'
    exit 1
  fi
  use_ignore=1
  # Patterns are evaluated in a throwaway work tree so the source's own .gitignore
  # files are not applied. Directories have to exist there: git only treats a path
  # as a directory (directory-only patterns, and "do not re-include a child of an
  # excluded directory") when the path is a directory on disk.
  ignore_wt="$work/ignore-wt"
  rm -rf "$ignore_wt"
  mkdir -p "$ignore_wt"
  git_env=(env GIT_CONFIG_GLOBAL=/dev/null GIT_CONFIG_SYSTEM=/dev/null GIT_CONFIG_NOSYSTEM=1)
  "${git_env[@]}" git -C "$ignore_wt" init -q
  : > "$work/empty-exclude"
  "${git_env[@]}" git -C "$ignore_wt" config core.excludesFile "$work/empty-exclude"
  tr -d '\r' < "$INPUT_SOURCE_DIR/.deployignore" > "$ignore_wt/.git/info/exclude"
  if [ -s "$ignore_wt/.git/info/exclude" ] && [ -n "$(tail -c 1 "$ignore_wt/.git/info/exclude")" ]; then
    printf '\n' >> "$ignore_wt/.git/info/exclude"
  fi
fi

while IFS= read -r -d '' entry; do
  rel="${entry#./}"
  printf '%s\0' "$rel" >> "$paths"
  if [ "$use_ignore" -eq 1 ]; then
    src="$INPUT_SOURCE_DIR/$rel"
    skel="$ignore_wt/$rel"
    if [ -L "$src" ] || [ ! -d "$src" ]; then
      mkdir -p -- "$(dirname -- "$skel")"
      : > "$skel"
    else
      mkdir -p -- "$skel"
    fi
  fi
done < <(cd "$INPUT_SOURCE_DIR" && find . -mindepth 1 \( "${builtin_prune[@]}" \) -prune -o -print0)

if [ "$use_ignore" -eq 1 ]; then
  set +e
  "${git_env[@]}" git -C "$ignore_wt" check-ignore --stdin -z --no-index -v \
    < "$paths" > "$work/ignored-raw"
  ignore_status=$?
  set -e
  if [ "$ignore_status" -gt 1 ]; then
    echo '::error::Could not apply .deployignore patterns.'
    exit 1
  fi
  # check-ignore prints every match, including negations. A pattern that starts
  # with "!" is the last match and means the path is not ignored. -z output is
  # source, line, pattern, path, each NUL-terminated, without quoting.
  while true; do
    IFS= read -r -d '' _source || break
    IFS= read -r -d '' _line || break
    IFS= read -r -d '' pattern || break
    IFS= read -r -d '' path || break
    case "$pattern" in
      '!'*) ;;
      *) ignored["$path"]=1 ;;
    esac
  done < "$work/ignored-raw"
fi

skipped=0
while IFS= read -r -d '' rel; do
  if [ -n "${ignored["$rel"]+x}" ]; then
    skipped=$((skipped + 1))
    continue
  fi
  src="$INPUT_SOURCE_DIR/$rel"
  dest="$stage/$rel"
  if [ -L "$src" ] || [ ! -d "$src" ]; then
    mkdir -p -- "$(dirname -- "$dest")"
    if [ -L "$src" ]; then
      cp -a -- "$src" "$dest"
    elif [ -f "$src" ]; then
      ln -- "$src" "$dest" 2>/dev/null || cp -a -- "$src" "$dest"
    else
      cp -a -- "$src" "$dest"
    fi
  else
    mkdir -p -- "$dest"
  fi
done < "$paths"

if [ "$use_ignore" -eq 1 ]; then
  echo "Read .deployignore ($skipped path(s) matched)."
fi

: > "$batchfile"
count=0
while IFS= read -r -d '' entry; do
  name="${entry#./}"
  case "$name" in
    *\"*|*\\*) echo "::error::Unsupported character in file name: $name"; exit 1 ;;
  esac
  printf 'put -r "%s" "%s"\n' "$name" "$INPUT_REMOTE_DIR" >> "$batchfile"
  count=$((count + 1))
done < <(cd "$stage" && find . -mindepth 1 -maxdepth 1 \
  ! -name .git ! -name .github ! -name .gitignore ! -name .gitattributes \
  ! -name .deployignore ! -name .DS_Store -print0 | sort -z)
if [ "$count" -eq 0 ]; then
  echo '::error::Nothing to upload.'
  exit 1
fi
echo "Uploading $count top-level entries from $source_label to $INPUT_REMOTE_DIR"

cd "$stage"
"${sftp_cmd[@]}" "${auth_opts[@]}" \
  -b "$batchfile" \
  -P "$INPUT_PORT" \
  -o ConnectTimeout=10 \
  -o ServerAliveInterval=15 \
  -o ServerAliveCountMax=4 \
  -o UserKnownHostsFile="$known_hosts" \
  -o StrictHostKeyChecking="$hostcheck" \
  "${INPUT_USERNAME}@${INPUT_SERVER}"
