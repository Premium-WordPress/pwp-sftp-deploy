#!/usr/bin/env bash
# Uploads the top-level entries of a directory with the runner's OpenSSH sftp client.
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

# Upload every top-level entry of INPUT_SOURCE_DIR (dotfiles such as .htaccess included) except repository metadata.
# Entries are uploaded one by one because a plain "*" glob would skip dotfiles.
: > "$batchfile"
count=0
while IFS= read -r -d '' entry; do
  name="${entry#./}"
  case "$name" in
    *\"*|*\\*) echo "::error::Unsupported character in file name: $name"; exit 1 ;;
  esac
  printf 'put -r "%s" "%s"\n' "$name" "$INPUT_REMOTE_DIR" >> "$batchfile"
  count=$((count + 1))
done < <(cd "$INPUT_SOURCE_DIR" && find . -mindepth 1 -maxdepth 1 \
  ! -name .git ! -name .github ! -name .gitignore ! -name .gitattributes \
  ! -name .deployignore ! -name .DS_Store -print0 | sort -z)
if [ "$count" -eq 0 ]; then
  echo '::error::Nothing to upload.'
  exit 1
fi
echo "Uploading $count top-level entries from $INPUT_SOURCE_DIR to $INPUT_REMOTE_DIR"

cd "$INPUT_SOURCE_DIR"
"${sftp_cmd[@]}" "${auth_opts[@]}" \
  -b "$batchfile" \
  -P "$INPUT_PORT" \
  -o ConnectTimeout=10 \
  -o ServerAliveInterval=15 \
  -o ServerAliveCountMax=4 \
  -o UserKnownHostsFile="$known_hosts" \
  -o StrictHostKeyChecking="$hostcheck" \
  "${INPUT_USERNAME}@${INPUT_SERVER}"
