#!/usr/bin/env bash
# Dry-run of scripts/deploy.sh against a stub sftp (no sshd).
# Checks .deployignore matching, built-in excludes, and the auth/port defaults.
set -euo pipefail

ROOT=$(cd "$(dirname "$0")/.." && pwd)
DEPLOY="$ROOT/scripts/deploy.sh"
TMP=$(mktemp -d)
KEEP=0
trap 'if [ "$KEEP" -eq 0 ]; then rm -rf "$TMP"; else echo "left $TMP" >&2; fi' EXIT

fail() {
  KEEP=1
  echo "FAIL: $*" >&2
  exit 1
}

cases=0
start_case() {
  cases=$((cases + 1))
  echo "$cases. $*"
}

mkfile() {
  mkdir -p -- "$(dirname -- "$1")"
  printf '%s\n' "$2" > "$1"
}

# Stub sftp records the batch, the staged tree, and key-file checks. It does not connect.
STUB="$TMP/bin"
mkdir -p "$STUB"
cat > "$STUB/sftp" << 'EOF'
#!/usr/bin/env bash
set -euo pipefail
printf '%s\0' "$@" > "$STUB_OUT/sftp-argv"
batch=""
prev=""
for arg in "$@"; do
  if [ "$prev" = "-b" ]; then
    batch=$arg
  fi
  prev=$arg
done
cp -- "$batch" "$STUB_OUT/batch"
stage="${RUNNER_TEMP}/sftp_deploy/stage"
if [ -d "$stage" ]; then
  echo present > "$STUB_OUT/stage-dir"
  find "$stage" -mindepth 1 -printf '%P\n' | LC_ALL=C sort > "$STUB_OUT/stage"
  find "$stage" -mindepth 1 -type l -printf '%P\n' | LC_ALL=C sort > "$STUB_OUT/symlinks"
else
  echo absent > "$STUB_OUT/stage-dir"
  : > "$STUB_OUT/stage"
  : > "$STUB_OUT/symlinks"
fi
key="${RUNNER_TEMP}/sftp_deploy/key"
if [ -f "$key" ]; then
  stat -c '%a' "$key" > "$STUB_OUT/key-mode"
  tail -c 1 "$key" | od -An -tx1 | tr -d ' \n' > "$STUB_OUT/key-tail"
  if grep -aq $'\r' "$key"; then
    echo yes
  else
    echo no
  fi > "$STUB_OUT/key-cr"
  if [ -n "${STUB_KEY_PUB:-}" ]; then
    if [ "$(ssh-keygen -y -f "$key")" = "$(cat "$STUB_KEY_PUB")" ]; then
      echo match
    else
      echo differ
    fi > "$STUB_OUT/key-pub"
  fi
fi
hosts="${RUNNER_TEMP}/sftp_deploy/known_hosts"
if [ -f "$hosts" ]; then
  cp -- "$hosts" "$STUB_OUT/known_hosts"
fi
if [ -n "${STUB_CMP_SRC:-}" ] && [ -f "$stage/index.html" ]; then
  cmp -s "$STUB_CMP_SRC" "$stage/index.html" && echo match > "$STUB_OUT/index-cmp" || echo differ > "$STUB_OUT/index-cmp"
  src_ino=$(stat -c '%i' "$STUB_CMP_SRC")
  dst_ino=$(stat -c '%i' "$stage/index.html")
  if [ "$src_ino" = "$dst_ino" ]; then
    echo hardlink
  else
    echo copy
  fi > "$STUB_OUT/index-link"
fi
exit "${STUB_SFTP_STATUS:-0}"
EOF
cat > "$STUB/sshpass" << 'EOF'
#!/usr/bin/env bash
set -euo pipefail
printf '%s\0' "$@" > "$STUB_OUT/sshpass-argv"
if [ "${1:-}" != "-e" ]; then
  echo "sshpass was not called with -e first" >&2
  exit 1
fi
shift
exec "$@"
EOF
chmod 755 "$STUB/sftp" "$STUB/sshpass"

PATH_SAVE="$PATH"
export PATH="$STUB:$PATH_SAVE"
export LC_ALL=C

unset_inputs() {
  unset INPUT_USERNAME INPUT_SERVER INPUT_REMOTE_DIR INPUT_SSH_PRIVATE_KEY INPUT_PASSWORD \
    INPUT_KNOWN_HOSTS INPUT_PORT INPUT_SOURCE_DIR INPUT_CHECK_ONLY STUB_KEY_PUB STUB_CMP_SRC \
    STUB_SFTP_STATUS || true
  rm -f "$STUB/git" "$STUB/ln"
}

run_deploy() {
  local out=$1
  set +e
  bash "$DEPLOY" > "$out" 2>&1
  local st=$?
  set -e
  printf '%s' "$st" > "${out}.status"
}

assert_status() {
  local got
  got=$(cat "$1")
  [ "$got" = "$2" ] || fail "$3: exit $got, expected $2; log: $(cat "${1%.status}")"
}

# Expected staged paths for a fixture that has .deployignore, using git status as the oracle.
# Built-in names are not part of the expected set. Global gitignore must not affect this.
write_oracle() {
  local fixture=$1 dest=$2
  python3 - "$fixture" "$dest" << 'PY'
import os, subprocess, sys
from pathlib import Path

fixture = Path(sys.argv[1])
dest = Path(sys.argv[2])
builtin = {".git", ".github", ".gitignore", ".gitattributes", ".deployignore", ".DS_Store"}

oracle = dest.parent / "oracle-wt"
if oracle.exists():
    subprocess.check_call(["rm", "-rf", str(oracle)])
subprocess.check_call(["cp", "-a", str(fixture), str(oracle)])
git_dir = oracle / ".git"
if git_dir.exists():
    subprocess.check_call(["rm", "-rf", str(git_dir)])
for path in list(oracle.rglob(".gitignore")):
    if path.is_file() or path.is_symlink():
        path.unlink()
(oracle / ".gitignore").write_bytes((fixture / ".deployignore").read_bytes())
env = os.environ.copy()
env["GIT_CONFIG_GLOBAL"] = "/dev/null"
env["GIT_CONFIG_SYSTEM"] = "/dev/null"
env["GIT_CONFIG_NOSYSTEM"] = "1"
subprocess.check_call(["git", "-C", str(oracle), "init", "-q"], env=env)
empty = dest.parent / "oracle-empty-exclude"
empty.write_text("")
subprocess.check_call(["git", "-C", str(oracle), "config", "core.excludesFile", str(empty)], env=env)

status = subprocess.check_output(
    ["git", "-C", str(oracle), "status", "--ignored", "--porcelain", "-uall", "-z"],
    env=env,
)
ignored = set()
untracked = set()
items = status.split(b"\0")
if items and items[-1] == b"":
    items.pop()
for item in items:
    if len(item) < 3:
        continue
    code, path = item[:2].decode(), item[3:].decode()
    if code == "!!":
        ignored.add(path.rstrip("/"))
    elif code == "??":
        untracked.add(path.rstrip("/"))

paths = []
for dirpath, dirnames, filenames in os.walk(fixture, followlinks=False):
    rel_dir = Path(dirpath).relative_to(fixture).as_posix()
    if rel_dir == ".":
        rel_dir = ""
    next_dirs = []
    for name in dirnames:
        if name in builtin:
            continue
        rel = f"{rel_dir}/{name}" if rel_dir else name
        full = Path(dirpath) / name
        if full.is_symlink():
            filenames.append(name)
            continue
        next_dirs.append(name)
        paths.append((rel, True))
    dirnames[:] = next_dirs
    for name in filenames:
        if name in builtin:
            continue
        rel = f"{rel_dir}/{name}" if rel_dir else name
        paths.append((rel, False))

dirs = [rel for rel, is_dir in paths if is_dir]
data = b"".join(p.encode() + b"\0" for p in dirs)
proc = subprocess.run(
    ["git", "-C", str(oracle), "check-ignore", "--stdin", "-z", "--no-index", "-v"],
    input=data,
    capture_output=True,
    env=env,
)
if proc.returncode > 1:
    sys.stderr.write(proc.stderr.decode())
    sys.exit(proc.returncode or 1)
fields = proc.stdout.split(b"\0")
if fields and fields[-1] == b"":
    fields.pop()
dir_ignored = set()
if len(fields) % 4 != 0:
    sys.stderr.write(f"bad check-ignore field count {len(fields)}\n")
    sys.exit(1)
for i in range(0, len(fields), 4):
    pattern, path = fields[i + 2].decode(), fields[i + 3].decode()
    if not pattern.startswith("!"):
        dir_ignored.add(path)

expected = []
missing = []
for rel, is_dir in paths:
    if is_dir:
        if rel not in dir_ignored:
            expected.append(rel)
        continue
    if rel in ignored:
        continue
    if rel in untracked:
        expected.append(rel)
        continue
    missing.append(rel)
if missing:
    sys.stderr.write("git status did not classify: " + ", ".join(missing) + "\n")
    sys.exit(1)
dest.write_text("".join(p + "\n" for p in sorted(expected)))
PY
}

new_case() {
  CASE=$1
  CASE_DIR="$TMP/$CASE"
  FIX="$CASE_DIR/src"
  OUT="$CASE_DIR/out"
  STUB_OUT_DIR="$CASE_DIR/stub"
  mkdir -p "$FIX" "$STUB_OUT_DIR"
  export STUB_OUT="$STUB_OUT_DIR"
  export RUNNER_TEMP="$CASE_DIR/runner"
  mkdir -p "$RUNNER_TEMP"
  unset_inputs
  export INPUT_USERNAME=user
  export INPUT_SERVER=server
  export INPUT_REMOTE_DIR=/htdocs
}

python3 - "$ROOT/action.yml" << 'PY'
import pathlib, sys
text = pathlib.Path(sys.argv[1]).read_text().splitlines()
desc = ""
for i, line in enumerate(text):
    if line.startswith("description: ") and i < 5:
        desc = line.split(": ", 1)[1].strip().strip("'").strip('"')
        break
if not desc:
    raise SystemExit("action description not found")
print(f"action description length: {len(desc)}")
if len(desc) > 125:
    raise SystemExit(f"action description is {len(desc)} characters (limit 125)")
PY

start_case "gitignore patterns, empty port and source-dir, key newline"
new_case patterns
mkfile "$FIX/index.html" '<p>home</p>'
mkfile "$FIX/.htaccess" 'Require all granted'
mkfile "$FIX/.hidden" 'secret-dot'
mkfile "$FIX/.DS_Store" 'store'
mkfile "$FIX/.gitignore" $'index.html\n*.html\n'
mkfile "$FIX/.git/config" 'not-a-repo'
mkfile "$FIX/.github/workflows/ci.yml" 'name: ci'
mkfile "$FIX/sub/.htaccess" 'nested'
mkfile "$FIX/sub/.DS_Store" 'store'
mkfile "$FIX/sub/.gitignore" 'keep.txt'
mkfile "$FIX/sub/keep.txt" 'keep'
mkfile "$FIX/sub/skip.log" 'log'
mkfile "$FIX/sub/a\"b.txt" 'quote'
mkfile "$FIX/node_modules/pkg/index.js" 'js'
mkfile "$FIX/lib/node_modules/x.js" 'js'
mkfile "$FIX/secret/file.txt" 'nope'
mkfile "$FIX/secret-file.txt" 'yes'
mkfile "$FIX/vendor/lib.php" 'php'
mkfile "$FIX/vendor-file.txt" 'yes'
mkfile "$FIX/private/keep.txt" 'no'
mkfile "$FIX/private/other.txt" 'no'
mkfile "$FIX/assets/keep.txt" 'yes'
mkfile "$FIX/assets/drop.txt" 'no'
mkfile "$FIX/assets/sub/a.txt" 'no'
mkfile "$FIX/foo/a/bar.txt" 'no'
mkfile "$FIX/foo/bar.txt" 'no'
mkfile "$FIX/foo/a/baz.txt" 'yes'
mkfile "$FIX/css/app.map" 'map'
mkfile "$FIX/css/app.css" 'css'
mkfile "$FIX/file.o" 'o'
mkfile "$FIX/file.c" 'c'
mkfile "$FIX/only-root.tmp" 'no'
mkfile "$FIX/nested/only-root.tmp" 'yes'
mkfile "$FIX/logs/a.log" 'log'
mkfile "$FIX/logs/keep.txt" 'yes'
mkdir -p "$FIX/keepempty"
mkfile "$FIX/my file.txt" 'space'
ln -s index.html "$FIX/link-me"
mkfile "$FIX/frotz/a.txt" 'no'
mkfile "$FIX/mods/frotz/a.txt" 'no'
mkfile "$FIX/readme.txt" 'readme'
mkfile "$FIX/#hashname" 'hash'
mkfile "$FIX/questionX.txt" 'no'
mkfile "$FIX/question.txt" 'yes'
mkfile "$FIX/nested/questionY.txt" 'no'
python3 - "$FIX/.deployignore" << 'PY'
from pathlib import Path
import sys
text = """# comment

*.log
node_modules/
secret/
vendor/
.*
!/.htaccess
**/*.map
foo/**/bar.txt
assets/*
!assets/keep.txt
private/
!private/keep.txt
file.[oa]
/only-root.tmp
frotz/
question?.txt
\\#hashname
"""
Path(sys.argv[1]).write_bytes(text.replace("\n", "\r\n").encode())
PY

# A global gitignore that would hide html and readme.txt if the script honored it.
FAKE_HOME="$CASE_DIR/home"
mkdir -p "$FAKE_HOME/.config/git"
printf '%s\n' '*.html' 'readme.txt' > "$FAKE_HOME/.config/git/ignore"
printf '%s\n' '*.html' 'readme.txt' > "$FAKE_HOME/global-ignore"
git config --file "$FAKE_HOME/.gitconfig" core.excludesFile "$FAKE_HOME/global-ignore"

KEY="$CASE_DIR/id"
ssh-keygen -q -t ed25519 -N '' -f "$KEY"
ssh-keygen -y -f "$KEY" > "$CASE_DIR/pub"
export STUB_KEY_PUB="$CASE_DIR/pub"
export STUB_CMP_SRC="$FIX/index.html"
INPUT_SSH_PRIVATE_KEY=$(python3 -c 'from pathlib import Path; import sys; b=Path(sys.argv[1]).read_bytes().replace(b"\n", b"\r\n"); b=b[:-1]; sys.stdout.buffer.write(b)' "$KEY")
export INPUT_SSH_PRIVATE_KEY
export INPUT_PORT=
export INPUT_SOURCE_DIR=
export HOME="$FAKE_HOME"
(
  cd "$FIX"
  run_deploy "$OUT"
)
unset HOME
assert_status "${OUT}.status" 0 "patterns"
[ ! -e "$RUNNER_TEMP/sftp_deploy" ] || fail "temp dir was not removed"
[ "$(cat "$STUB_OUT/index-link")" = hardlink ] || fail "regular file was not hardlinked: $(cat "$STUB_OUT/index-link")"
grep -q '::warning::known-hosts is not set' "$OUT" || fail "missing known-hosts warning"
grep -q 'Read \.deployignore ([0-9]* path(s) matched)\.' "$OUT" || fail "missing deployignore summary: $(cat "$OUT")"
grep -q 'Uploading .* from \. to /htdocs' "$OUT" || fail "source label or remote dir: $(cat "$OUT")"
grep -q 'BEGIN OPENSSH PRIVATE KEY' "$OUT" && fail "private key leaked to the log" || true
[ "$(cat "$STUB_OUT/key-mode")" = 600 ] || fail "key mode $(cat "$STUB_OUT/key-mode")"
[ "$(cat "$STUB_OUT/key-tail")" = 0a ] || fail "key does not end with LF"
[ "$(cat "$STUB_OUT/key-cr")" = no ] || fail "CR left in the key file"
[ "$(cat "$STUB_OUT/key-pub")" = match ] || fail "normalized key does not match"
[ "$(cat "$STUB_OUT/index-cmp")" = match ] || fail "staged index.html content differs"

write_oracle "$FIX" "$CASE_DIR/expected"
diff -u "$CASE_DIR/expected" "$STUB_OUT/stage" || fail "staged tree does not match git status"
grep -Fxq 'link-me' "$STUB_OUT/symlinks" || fail "symlink was not preserved"
for path in .htaccess index.html readme.txt assets/keep.txt foo/a/baz.txt nested/only-root.tmp sub/keep.txt 'my file.txt' 'sub/a"b.txt' question.txt secret-file.txt vendor-file.txt css/app.css file.c logs/keep.txt; do
  grep -Fxq "$path" "$STUB_OUT/stage" || fail "missing kept path $path"
done
for path in .deployignore .gitignore .DS_Store .hidden .git/config .github/workflows/ci.yml sub/.htaccess sub/.DS_Store sub/skip.log node_modules/pkg/index.js lib/node_modules/x.js secret/file.txt vendor/lib.php private/keep.txt assets/drop.txt assets/sub/a.txt foo/a/bar.txt foo/bar.txt css/app.map file.o only-root.tmp logs/a.log frotz/a.txt mods/frotz/a.txt '#hashname' questionX.txt nested/questionY.txt; do
  if grep -Fxq "$path" "$STUB_OUT/stage"; then
    fail "uploaded ignored path $path"
  fi
done
grep -q '^mkdir\|^rm\|^rmdir\|^lmkdir' "$STUB_OUT/batch" && fail "batch creates or deletes: $(cat "$STUB_OUT/batch")" || true
python3 - "$STUB_OUT/stage" "$STUB_OUT/batch" << 'PY'
import sys
from pathlib import Path
stage, batch = Path(sys.argv[1]).read_text().splitlines(), Path(sys.argv[2]).read_text().splitlines()
top = sorted(p for p in stage if "/" not in p)
got = []
for line in batch:
    prefix, suffix = 'put -r "', '" "/htdocs"'
    if not (line.startswith(prefix) and line.endswith(suffix)):
        sys.exit(f"bad batch line: {line}")
    got.append(line[len(prefix):-len(suffix)])
if got != top:
    sys.exit(f"batch names {got} != top-level stage {top}")
PY
python3 - "$STUB_OUT/sftp-argv" << 'PY'
import sys
from pathlib import Path
args = Path(sys.argv[1]).read_bytes().split(b"\0")
if args and args[-1] == b"":
    args.pop()
text = [a.decode() for a in args]
joined = "\n".join(text)
def pos(flag):
    return text.index(flag)
if text[0:3] != ["-o", "BatchMode=yes", "-o"] or "IdentitiesOnly=yes" not in text:
    sys.exit(f"key auth options wrong: {text}")
if pos("-o") > pos("-b"):
    sys.exit("BatchMode is not before -b")
if "BatchMode=yes" not in joined or "IdentitiesOnly=yes" not in joined:
    sys.exit(joined)
# -P value
pi = text.index("-P")
if text[pi + 1] != "22":
    sys.exit(f"empty port became {text[pi + 1]}")
if "StrictHostKeyChecking=accept-new" not in text:
    sys.exit("expected accept-new")
if "user@server" not in text:
    sys.exit("missing user@server")
if "-i" not in text:
    sys.exit("missing -i")
PY

start_case "missing .deployignore still skips built-in names at any depth"
new_case missing
export HOME="$FAKE_HOME"
mkfile "$FIX/index.html" home
mkfile "$FIX/.htaccess" rules
mkfile "$FIX/keep.log" log
mkfile "$FIX/.DS_Store" x
mkfile "$FIX/.gitignore" 'index.html'
mkfile "$FIX/.git/config" x
mkfile "$FIX/sub/.DS_Store" x
mkfile "$FIX/sub/plain.txt" yes
mkfile "$FIX/nested/.github/workflows/ci.yml" x
mkfile "$FIX/nested/.gitignore" x
mkfile "$FIX/nested/ok.txt" yes
export INPUT_PORT=22
export INPUT_SOURCE_DIR="$FIX"
export INPUT_SSH_PRIVATE_KEY="$(cat "$KEY")"
run_deploy "$OUT"
assert_status "${OUT}.status" 0 "missing deployignore"
grep -q 'Read \.deployignore' "$OUT" && fail "missing file was treated as rules" || true
for path in index.html .htaccess keep.log sub/plain.txt nested/ok.txt; do
  grep -Fxq "$path" "$STUB_OUT/stage" || fail "missing path $path without deployignore"
done
for path in .DS_Store .gitignore .git/config sub/.DS_Store nested/.github/workflows/ci.yml nested/.gitignore; do
  if grep -Fxq "$path" "$STUB_OUT/stage"; then
    fail "built-in path uploaded: $path"
  fi
done

start_case "comments and blank lines are not patterns"
new_case comments
printf '%s\n' '# *.log' '' '# comment' > "$FIX/.deployignore"
mkfile "$FIX/keep.log" log
mkfile "$FIX/plain.txt" yes
export INPUT_PORT=22
export INPUT_SOURCE_DIR="$FIX"
export INPUT_SSH_PRIVATE_KEY="$(cat "$KEY")"
run_deploy "$OUT"
assert_status "${OUT}.status" 0 "comments"
grep -Fxq 'keep.log' "$STUB_OUT/stage" || fail "commented pattern excluded keep.log"
grep -Fxq 'plain.txt' "$STUB_OUT/stage" || fail "missing plain.txt"

start_case "negation cannot re-include a file under an excluded directory"
new_case parent
printf '%s\n' '*' '!important.txt' > "$FIX/.deployignore"
mkfile "$FIX/important.txt" yes
mkfile "$FIX/other.txt" no
mkfile "$FIX/subdir/important.txt" no
mkfile "$FIX/subdir/other.txt" no
export INPUT_PORT=22
export INPUT_SOURCE_DIR="$FIX"
export INPUT_SSH_PRIVATE_KEY="$(cat "$KEY")"
run_deploy "$OUT"
assert_status "${OUT}.status" 0 "parent exclusion"
diff -u <(printf '%s\n' important.txt) "$STUB_OUT/stage" || fail "parent rule stage: $(cat "$STUB_OUT/stage")"

start_case "!*/ allows a negated file inside a directory"
new_case reinclude
printf '%s\n' '*' '!*/' '!important.txt' > "$FIX/.deployignore"
mkfile "$FIX/important.txt" yes
mkfile "$FIX/other.txt" no
mkfile "$FIX/subdir/important.txt" yes
mkfile "$FIX/subdir/other.txt" no
export INPUT_PORT=22
export INPUT_SOURCE_DIR="$FIX"
export INPUT_SSH_PRIVATE_KEY="$(cat "$KEY")"
run_deploy "$OUT"
assert_status "${OUT}.status" 0 "reinclude"
diff -u <(printf '%s\n' important.txt subdir subdir/important.txt | LC_ALL=C sort) "$STUB_OUT/stage" || fail "reinclude stage: $(cat "$STUB_OUT/stage")"

start_case "nothing left to upload"
new_case empty
printf '%s\n' '*' > "$FIX/.deployignore"
mkfile "$FIX/a.txt" x
mkfile "$FIX/dir/b.txt" x
export INPUT_PORT=22
export INPUT_SOURCE_DIR="$FIX"
export INPUT_SSH_PRIVATE_KEY="$(cat "$KEY")"
run_deploy "$OUT"
assert_status "${OUT}.status" 1 "nothing to upload"
grep -q '::error::Nothing to upload.' "$OUT" || fail "missing nothing-to-upload error: $(cat "$OUT")"
[ ! -f "$STUB_OUT/sftp-argv" ] || fail "sftp ran when there was nothing to upload"

start_case "quote in a top-level name still aborts; a nested quote does not"
new_case quote
mkfile "$FIX/ok.txt" yes
mkfile "$FIX/bad\"name.txt" x
export INPUT_PORT=22
export INPUT_SOURCE_DIR="$FIX"
export INPUT_SSH_PRIVATE_KEY="$(cat "$KEY")"
run_deploy "$OUT"
assert_status "${OUT}.status" 1 "quote"
grep -q '::error::Unsupported character in file name: bad"name.txt' "$OUT" || fail "quote error: $(cat "$OUT")"
[ ! -f "$STUB_OUT/sftp-argv" ] || fail "sftp ran after an illegal name"

start_case "password auth keeps BatchMode=no before -b and an explicit port"
new_case password
mkfile "$FIX/index.html" home
mkfile "$FIX/skip.log" log
printf '%s\n' '*.log' > "$FIX/.deployignore"
KH="$CASE_DIR/hostkey"
ssh-keygen -q -t ed25519 -N '' -f "$KH"
PUB=$(ssh-keygen -y -f "$KH")
export INPUT_PASSWORD='dummy-password'
export INPUT_KNOWN_HOSTS="server ${PUB}"
export INPUT_PORT=2222
export INPUT_SOURCE_DIR="$FIX"
export STUB_CMP_SRC="$FIX/index.html"
run_deploy "$OUT"
assert_status "${OUT}.status" 0 "password"
grep -q '::warning::known-hosts is not set' "$OUT" && fail "warning fired with known-hosts set" || true
grep -q 'dummy-password' "$STUB_OUT/sftp-argv" && fail "password leaked into sftp argv" || true
grep -q 'dummy-password' "$STUB_OUT/sshpass-argv" && fail "password leaked into sshpass argv" || true
diff -u <(printf '%s\n' index.html) "$STUB_OUT/stage" || fail "password stage: $(cat "$STUB_OUT/stage")"
printf '%s\n' "server ${PUB}" > "$CASE_DIR/hosts-expected"
# The script stores the value with a trailing LF and CR stripped.
diff -u <(printf '%s\n' "server ${PUB}") "$STUB_OUT/known_hosts" || fail "known_hosts file mismatch"
python3 - "$STUB_OUT/sshpass-argv" "$STUB_OUT/sftp-argv" << 'PY'
import sys
from pathlib import Path
sshpass = Path(sys.argv[1]).read_bytes().split(b"\0")
sftp = Path(sys.argv[2]).read_bytes().split(b"\0")
if sshpass[:2] != [b"-e", b"sftp"]:
    sys.exit(f"sshpass argv {sshpass!r}")
args = [a.decode() for a in sftp if a]
if args[0:2] != ["-o", "BatchMode=no"]:
    sys.exit(f"BatchMode is not the first sftp option: {args}")
if args.index("-b") < args.index("BatchMode=no"):
    sys.exit("BatchMode=no is not before -b")
if "PubkeyAuthentication=no" not in args:
    sys.exit(args)
if "-i" in args:
    sys.exit("password auth passed -i")
pi = args.index("-P")
if args[pi + 1] != "2222":
    sys.exit(f"port {args[pi + 1]}")
if "StrictHostKeyChecking=yes" not in args:
    sys.exit(args)
PY

start_case "empty .deployignore uploads everything except built-in names"
new_case empty-file
: > "$FIX/.deployignore"
mkfile "$FIX/index.html" home
mkfile "$FIX/keep.log" log
mkfile "$FIX/.htaccess" rules
mkfile "$FIX/sub/plain.txt" yes
mkfile "$FIX/.DS_Store" x
mkfile "$FIX/sub/.gitignore" 'keep.log'
export INPUT_PORT=22
export INPUT_SOURCE_DIR="$FIX"
export INPUT_SSH_PRIVATE_KEY="$(cat "$KEY")"
run_deploy "$OUT"
assert_status "${OUT}.status" 0 "empty deployignore"
for path in index.html keep.log .htaccess sub/plain.txt sub; do
  grep -Fxq "$path" "$STUB_OUT/stage" || fail "empty deployignore dropped $path"
done
for path in .DS_Store .deployignore sub/.gitignore; do
  if grep -Fxq "$path" "$STUB_OUT/stage"; then
    fail "empty deployignore uploaded $path"
  fi
done

start_case "check-only success does not read .deployignore or call git"
new_case check-ok
mkfile "$FIX/index.html" home
printf '%s\n' '*' > "$FIX/.deployignore"
chmod 000 "$FIX/.deployignore"
cat > "$STUB/git" << 'EOF'
#!/bin/bash
echo called > "$STUB_OUT/git-called"
exit 99
EOF
chmod 755 "$STUB/git"
export INPUT_CHECK_ONLY=true
export INPUT_PORT=22
export INPUT_SOURCE_DIR="$FIX"
export INPUT_SSH_PRIVATE_KEY="$(cat "$KEY")"
run_deploy "$OUT"
chmod 644 "$FIX/.deployignore" || true
assert_status "${OUT}.status" 0 "check-only success"
grep -q 'Check passed: the server is reachable and /htdocs exists.' "$OUT" || fail "missing check-only success: $(cat "$OUT")"
grep -q 'Read \.deployignore\|Uploading ' "$OUT" && fail "check-only continued into upload: $(cat "$OUT")" || true
[ ! -f "$STUB_OUT/git-called" ] || fail "check-only called git"
[ "$(cat "$STUB_OUT/stage-dir")" = absent ] || fail "check-only created a stage"
diff -u <(printf '%s\n' 'cd "/htdocs"' pwd) "$STUB_OUT/batch" || fail "check-only batch: $(cat "$STUB_OUT/batch")"
grep -q '^put \|^mkdir\|^rm' "$STUB_OUT/batch" && fail "check-only batch uploads or deletes" || true
[ ! -e "$RUNNER_TEMP/sftp_deploy" ] || fail "check-only left the temp dir"

start_case "check-only failure"
new_case check-fail
mkfile "$FIX/index.html" home
export STUB_SFTP_STATUS=1
export INPUT_CHECK_ONLY=true
export INPUT_PORT=22
export INPUT_SOURCE_DIR="$FIX"
export INPUT_SSH_PRIVATE_KEY="$(cat "$KEY")"
run_deploy "$OUT"
assert_status "${OUT}.status" 1 "check-only failure"
grep -q '::error::Check failed: cannot log in to the server or the remote directory does not exist.' "$OUT" || fail "missing check-only error: $(cat "$OUT")"
grep -q 'Check passed:' "$OUT" && fail "failed check reported success" || true
diff -u <(printf '%s\n' 'cd "/htdocs"' pwd) "$STUB_OUT/batch" || fail "failed check batch: $(cat "$STUB_OUT/batch")"
grep -q '^put ' "$STUB_OUT/batch" && fail "failed check uploaded" || true

start_case "check-only uploads nothing"
new_case check-none
mkfile "$FIX/index.html" home
mkfile "$FIX/wp-config.php" secret
mkfile "$FIX/.htaccess" rules
printf '%s\n' '/wp-config.php' '/.htaccess' > "$FIX/.deployignore"
export INPUT_CHECK_ONLY=true
export INPUT_PORT=22
export INPUT_SOURCE_DIR="$FIX"
export INPUT_SSH_PRIVATE_KEY="$(cat "$KEY")"
run_deploy "$OUT"
assert_status "${OUT}.status" 0 "check-only uploads nothing"
[ "$(cat "$STUB_OUT/stage-dir")" = absent ] || fail "files were staged during check-only"
grep -q 'index.html\|wp-config.php\|.htaccess' "$STUB_OUT/batch" && fail "source files appeared in the check-only batch: $(cat "$STUB_OUT/batch")" || true
grep -Eq '^(put|mkdir|rm|rmdir) ' "$STUB_OUT/batch" && fail "check-only batch is not upload-free: $(cat "$STUB_OUT/batch")" || true

start_case "missing git with a .deployignore is an error"
new_case no-git
mkfile "$FIX/index.html" home
printf '%s\n' '*.log' > "$FIX/.deployignore"
nogit="$CASE_DIR/bin"
mkdir -p "$nogit"
for cmd in bash env ssh-keygen tr tail chmod stat grep find sort cp mkdir rm dirname od cat; do
  ln -s "$(command -v "$cmd")" "$nogit/$cmd"
done
export INPUT_PORT=22
export INPUT_SOURCE_DIR="$FIX"
export INPUT_SSH_PRIVATE_KEY="$(cat "$KEY")"
export PATH="$nogit"
run_deploy "$OUT"
export PATH="$STUB:${PATH_SAVE}"
assert_status "${OUT}.status" 1 "missing git"
grep -q '::error::git is required to apply .deployignore patterns.' "$OUT" || fail "missing git error: $(cat "$OUT")"
[ ! -f "$STUB_OUT/sftp-argv" ] || fail "sftp ran without git"

start_case "hardlink falls back to cp"
new_case hardlink-fallback
mkfile "$FIX/index.html" home
export INPUT_PORT=22
export INPUT_SOURCE_DIR="$FIX"
export INPUT_SSH_PRIVATE_KEY="$(cat "$KEY")"
export STUB_CMP_SRC="$FIX/index.html"
cat > "$STUB/ln" << 'EOF'
#!/bin/bash
exit 1
EOF
chmod 755 "$STUB/ln"
run_deploy "$OUT"
assert_status "${OUT}.status" 0 "hardlink fallback"
[ "$(cat "$STUB_OUT/index-cmp")" = match ] || fail "fallback copy changed index.html"
[ "$(cat "$STUB_OUT/index-link")" = copy ] || fail "fallback still hardlinked"
[ ! -e "$RUNNER_TEMP/sftp_deploy" ] || fail "fallback left the temp dir"

echo "All dry-run checks passed ($cases cases)."
