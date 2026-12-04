#!/usr/bin/env bash
#
# Copyright (c) Bankole Ogundero and the Vigil contributors
# SPDX-License-Identifier: Apache-2.0
#
# Provided "AS IS", WITHOUT WARRANTIES OR CONDITIONS OF ANY KIND, express or
# implied. Run it at your own risk: review it first, and test it before you
# rely on it. In no event shall the authors or copyright holders be liable
# for any claim, damages or other liability arising from its use. See the
# LICENSE file for the full terms.
#
# Integration test: sources and the fetcher (SPECIFICATION.md 6.8, 6.9,
# 16.5) on Linux and macOS. Scripts come from a Git repository and an HTTPS
# file server (mock-files.py, plain http on this host), a local directory
# and, when sshd is installed, an SFTP server run as this user. Each is
# fetched, verified and run from the cache; a remote configuration is
# fetched and followed; and whatever fails, the last valid configuration
# keeps running. A stored configuration that is damaged, when it is loaded
# or after, is never run from (22.4 test 41). And what the fetcher made it
# can remove, and names what stopped it (backlog 84; tests 46 and 48): a
# local source that holds a directory which cannot be written to is fetched
# at every check, and a link that points nowhere is named however deep it
# is.
#
# Needs git and python3 (or python); sshd for the sftp part.
#
# Exit code: 0 all passed, 1 any failed.

set -u
# A sender at every tick with anything in the spool, as these tests expect
# (22.4.8); precheck refuses it, so it is left out of precheck.
export VIGIL_TEST_SENDER_BATCH=0

here=$(cd "$(dirname "$0")" && pwd)
repo=$(dirname "$(dirname "$here")")
vigil_cmd=$repo/app/vigil
root=${TMPDIR:-/tmp}/vigil-fetch.$$
pass=0
fail=0
mock_pid=''
sshd_pid=''
sup_pid=''

check() {
    if [ "$2" = "$3" ]; then
        pass=$((pass + 1))
        printf '  PASS  %s\n' "$1"
    else
        fail=$((fail + 1))
        printf '  FAIL  %s: expected [%s] actual [%s]\n' "$1" "$2" "$3"
    fi
}

yes_no() { if "$@" > /dev/null 2>&1; then echo yes; else echo no; fi; }

vigil() {
    if [ "${1-}" = precheck ]; then (unset VIGIL_TEST_SENDER_BATCH; "$BASH" "$vigil_cmd" --root "$root" "$@"); return; fi
    "$BASH" "$vigil_cmd" --root "$root" "$@"
}

# Waits (up to 60s) for a fetcher and a sender to finish.
settle() {
    local i=0
    while ls "$root/state/locks" 2>/dev/null | grep '^vigil_\(fetch\|sender\)\.' > /dev/null; do
        i=$((i + 1))
        [ "$i" -ge 120 ] && break
        sleep 0.5
    done
}

# One supervisor tick, then wait for the fetcher and sender it may have
# started.
tick() {
    vigil supervise --once > /dev/null 2>&1
    settle
}

# A fetch now, whatever is due, then a tick that loads what it activated.
fetch() {
    rm -f "$root/state/fetch.next"
    tick
    tick
}

# A fetch now, whatever is due, and no more: for checks that read what the
# fetcher left, or run a job (vigil run reads the activation record itself).
fetch_only() {
    rm -f "$root/state/fetch.next"
    tick
}

revision() { sed -n 's/^revision *= *//p' "$root/state/config.active" 2>/dev/null; }
fetch_status() { sed -n 's/^status *= *//p' "$root/state/jobs/vigil_fetch.state" 2>/dev/null; }
fetch_reason() { sed -n 's/^reason *= *//p' "$root/state/jobs/vigil_fetch.state" 2>/dev/null; }

# Runs job $1 now; prints its outcome and the metric line its script wrote.
run() {
    local out
    out=$(vigil run "$1" 2>&1)
    printf '%s|%s' "${out%% in *}" "$(grep -h ' out metric ' "$root/logs/jobs/$1/"*.log 2>/dev/null | tail -1 | sed 's/.* out //')"
}

# Commits everything in the work tree and publishes it to the mock.
publish() {
    (
        cd "$root/work" &&
            git add -A &&
            git -c user.name=vigil -c user.email=vigil@example.com commit -q -m "$1" &&
            { [ -z "${2-}" ] || git tag "$2"; } &&
            git push -q --tags "$root/mock/www/ops.git" HEAD:main 2>/dev/null &&
            git --git-dir="$root/mock/www/ops.git" update-server-info
    )
}

cleanup() {
    [ -n "$mock_pid" ] && kill "$mock_pid" 2>/dev/null
    [ -n "$sshd_pid" ] && kill "$sshd_pid" 2>/dev/null
    [ -n "$sup_pid" ] && kill "$sup_pid" 2>/dev/null
    # A check below leaves a directory that cannot be written to, and where
    # it failed, copies of it in the cache.
    chmod -R u+w "$root" 2>/dev/null
    rm -rf "$root"
}
trap cleanup EXIT

printf 'bash %s\n' "$BASH_VERSION"
python=''
for p in python3 python; do
    if "$p" -c 'import http.server' > /dev/null 2>&1; then
        python=$p
        break
    fi
done
[ -n "$python" ] || { echo "needs python3"; exit 1; }
command -v git > /dev/null 2>&1 || { echo "needs git"; exit 1; }
mkdir -p "$root/config" "$root/mock/www/files" "$root/work/checks" "$root/work/hosts" "$root/share"
root=$(cd "$root" && pwd)

case $(uname -s) in
    MINGW* | MSYS* | CYGWIN*) mockdir=$(cygpath -m "$root/mock") ;;
    *) mockdir=$root/mock ;;
esac
"$python" "$here/mock-files.py" "$mockdir" 2> "$root/mock/stderr" &
mock_pid=$!
i=0
while [ ! -s "$root/mock/port" ] && [ "$i" -lt 600 ]; do sleep 0.1; i=$((i + 1)); done
port=$(cat "$root/mock/port" 2>/dev/null)
check "mock started" yes "$([ -n "$port" ] && echo yes || echo no)"
if [ -z "$port" ]; then
    cat "$root/mock/stderr"
    exit 1
fi
url=http://127.0.0.1:$port

# The repository: a tag v1, served by Git's dumb HTTP protocol.
(cd "$root/work" && git init -q && git symbolic-ref HEAD refs/heads/main && git config core.autocrlf false)
printf 'echo "metric hello 1"\n' > "$root/work/checks/hello.sh"
(cd "$root/work" && git add -A && git -c user.name=vigil -c user.email=vigil@example.com commit -q -m one && git tag v1)
git clone -q --bare "$root/work" "$root/mock/www/ops.git"
git --git-dir="$root/mock/www/ops.git" update-server-info

# The file server, which wants a token, and the local directory.
token="files-token-$$"
export VIGIL_IT_TOKEN=$token
printf '/files/ X-Token: %s' "$token" > "$root/mock/require"
printf 'echo "metric single 2"\n' > "$root/mock/www/files/single.sh"
printf 'echo "metric local 3"\n' > "$root/share/local.sh"
single_sha=$(sha256sum "$root/mock/www/files/single.sh" 2>/dev/null || shasum -a 256 "$root/mock/www/files/single.sh")
single_sha=${single_sha%% *}
local_sha=$(sha256sum "$root/share/local.sh" 2>/dev/null || shasum -a 256 "$root/share/local.sh")
local_sha=${local_sha%% *}

base_config() {
    cat <<EOF
[vigil]
instance = fe

[scheduler]
tick = 1s

[backend.file]
path = metrics/vigil.prom

[runner.sh]
command = /bin/sh

[runners]
.sh = sh

EOF
}

local_config() {
    local every='' limit=''
    [ -z "${3-}" ] || every="check_every = $3"
    [ -z "${4-}" ] || limit="timeout = $4"
    base_config
    cat <<EOF
[source.ops]
type = git
url  = ${1:-$url/ops.git}
ref  = ${2:-v1}
$every
$limit

[source.files]
type         = https
url          = $url/files/
header_name  = X-Token
header_value = env:VIGIL_IT_TOKEN

[source.share]
type        = local
path        = share
check_every = 1s

[job.from_git]
source    = ops
file      = checks/hello.sh
run_every = 3650d

[job.from_https]
source    = files
file      = single.sh
sha256    = $single_sha
run_every = 3650d

[job.from_local]
source    = share
file      = local.sh
sha256    = $local_sha
run_every = 3650d
EOF
}

local_config > "$root/config/vigil.config"

# Before any fetch: precheck passes, and nothing runs.
check "precheck before the first fetch" 0 "$(vigil precheck > /dev/null 2>&1; echo $?)"
tick
check "waiting for the first fetch" yes "$(yes_no grep -q 'waiting for the first fetch' "$root/logs/supervisor/jobs.log")"
tick
# The fetch is detached, so a tick can finish before it takes its lock, and
# the tick that follows can write jobs.log before the fetch activates.
i=0
while [ ! -f "$root/state/config.active" ] && [ "$i" -lt 120 ]; do
    i=$((i + 1))
    sleep 0.5
done
tick

# Fetched, verified and activated.
check "activated" yes "$(yes_no test -f "$root/state/config.active")"
rev1=$(revision)
check "revision is 12 hex digits" yes "$(yes_no expr "$rev1" : '[0-9a-f]\{12\}$')"
# 16.5's revision, rebuilt from the activation record: the configuration
# and each script, by the digest of its content. Fetch.ps1 checks the same,
# so the two compute the same revision for the same content.
sha256_of() { if command -v sha256sum > /dev/null 2>&1; then sha256sum; else shasum -a 256; fi | cut -c1-64; }
rebuilt_revision() {
    local a="$root/state/config.active" lines src entry fsha file
    lines="config $(sed -n 's/^config *= *//p' "$a")"$'\n'
    while read -r src entry fsha file; do
        [ -n "$src" ] || continue
        lines="${lines}script $src $file $fsha"$'\n'
    done <<EOF
$(sed -n 's/^script *= *//p' "$a")
EOF
    printf '%s' "$lines" | sha256_of | cut -c1-12
}
# Each digest is its content's: the configuration kept in state, and every
# cached script.
digests_match() {
    local a="$root/state/config.active" sha src entry fsha file
    sha=$(sed -n 's/^config *= *//p' "$a")
    [ "$(sha256_of < "$root/state/configs/$sha.config")" = "$sha" ] || return 1
    while read -r src entry fsha file; do
        [ -n "$src" ] || continue
        [ "$(sha256_of < "$root/cache/$src/$entry/$file")" = "$fsha" ] || return 1
    done <<EOF
$(sed -n 's/^script *= *//p' "$a")
EOF
}
check "revision: 16.5's, rebuilt from the activation record" "$rev1" "$(rebuilt_revision)"
check "revision: every digest in it is its content's" yes "$(digests_match && echo yes || echo no)"
check "jobs.log shows the revision" yes "$(yes_no grep -q "revision $rev1 (local)" "$root/logs/supervisor/jobs.log")"
check "git: unpacked at its commit" yes "$(yes_no test -f "$root/cache/ops/$(git --git-dir="$root/mock/www/ops.git" rev-parse v1)/checks/hello.sh")"
check "git: run from the cache" 'from_git: succeeded|metric hello 1' "$(run from_git)"
check "https: run from the cache" 'from_https: succeeded|metric single 2' "$(run from_https)"
check "https: the header was sent" yes "$(yes_no grep -q "\"X-Token\": \"$token\"" "$root/mock/requests.log")"
check "local: run from the cache" 'from_local: succeeded|metric local 3' "$(run from_local)"
# A script line of the activation record with a field missing names no
# script: the job is not run from what is left of it.
cp "$root/state/config.active" "$root/active.saved"
sed 's/^\(script *= *ops [^ ]*\) [0-9a-f]\{64\} /\1 /' "$root/active.saved" > "$root/state/config.active"
check "short record line: no script named" yes "$(vigil run from_git 2>&1 | grep -q 'is not fetched yet' && echo yes || echo no)"
cp "$root/active.saved" "$root/state/config.active"
check "precheck once fetched" 0 "$(vigil precheck > /dev/null 2>&1; echo $?)"

# A pinned script that changed in its source: the verified copy stays.
printf 'echo "metric local 30"\n' > "$root/share/local.sh"
fetch
check "pinned: revision unchanged" "$rev1" "$(revision)"
check "pinned: the verified copy runs" 'from_local: succeeded|metric local 3' "$(run from_local)"
check "pinned: the change is logged" yes "$(yes_no grep -rq 'local.sh no longer matches its sha256' "$root/logs/jobs/vigil_fetch")"
printf 'echo "metric local 3"\n' > "$root/share/local.sh"

# A new tag: the new version is fetched and runs.
printf 'echo "metric hello 2"\n' > "$root/work/checks/hello.sh"
publish two v2
local_config "$url/ops.git" v2 > "$root/config/vigil.config"
fetch
rev2=$(revision)
check "new tag: new revision" yes "$([ -n "$rev2" ] && [ "$rev2" != "$rev1" ] && echo yes || echo no)"
check "new tag: new version runs" 'from_git: succeeded|metric hello 2' "$(run from_git)"

# A digest mismatch rejects the candidate; the last valid one keeps running.
{
    local_config "$url/ops.git" v2
    printf '\n[job.bad]\nsource    = files\nfile      = single.sh\nsha256    = %s\nrun_every = 3650d\n' "$(printf '%064d' 0)"
} > "$root/config/vigil.config"
fetch
check "mismatch: fetch failed" failed "$(fetch_status)"
check "mismatch: reason" yes "$(fetch_reason | grep -q 'source.files: single.sh does not match its sha256' && echo yes || echo no)"
check "mismatch: revision unchanged" "$rev2" "$(revision)"
check "mismatch: jobs.log says so" yes "$(yes_no grep -q 'last fetch failed' "$root/logs/supervisor/jobs.log")"
check "mismatch: the active configuration runs" 'from_git: succeeded|metric hello 2' "$(run from_git)"
tick
check "mismatch: failure counted" yes "$(yes_no grep -Eq '^vigil_source_failures_total[{].*(reason="digest".*source="files"|source="files".*reason="digest")' "$root/metrics/vigil.prom")"
check "metrics: the active revision" yes "$(yes_no grep -q "^vigil_config_info{.*revision=\"$rev2\"" "$root/metrics/vigil.prom")"
check "metrics: activations counted" yes "$(yes_no grep -q '^vigil_config_activated_total{' "$root/metrics/vigil.prom")"
check "metrics: check age of each source" yes "$(yes_no grep -q '^vigil_source_check_age{.*source="ops"' "$root/metrics/vigil.prom")"

# An unreachable source: nothing changes.
local_config "http://127.0.0.1:1/ops.git" v2 > "$root/config/vigil.config"
fetch
check "unreachable: fetch failed" failed "$(fetch_status)"
check "unreachable: revision unchanged" "$rev2" "$(revision)"
check "unreachable: still runs" 'from_git: succeeded|metric hello 2' "$(run from_git)"
tick
check "unreachable: counted as unreachable" yes "$(yes_no grep -Eq '^vigil_source_failures_total[{].*(reason="unreachable".*source="ops"|source="ops".*reason="unreachable")' "$root/metrics/vigil.prom")"

# A symbolic link out of the repository is refused.
blob=$(printf '../../outside' | git --git-dir="$root/work/.git" hash-object -w --stdin)
(
    cd "$root/work" &&
        git update-index --add --cacheinfo "120000,$blob,checks/escape" &&
        git -c user.name=vigil -c user.email=vigil@example.com commit -q -m three &&
        git tag v3 &&
        git push -q --tags "$root/mock/www/ops.git" HEAD:main 2>/dev/null &&
        git --git-dir="$root/mock/www/ops.git" update-server-info
)
local_config "$url/ops.git" v3 > "$root/config/vigil.config"
fetch
check "symlink: refused" yes "$(fetch_reason | grep -q 'symbolic link pointing outside' && echo yes || echo no)"
check "symlink: revision unchanged" "$rev2" "$(revision)"
(cd "$root/work" && git rm -q --cached checks/escape && git -c user.name=vigil -c user.email=vigil@example.com commit -q -m unlink)
local_config "$url/ops.git" v2 > "$root/config/vigil.config"
fetch
check "back to v2" "$rev2" "$(revision)"

# Unpacking is bounded by the source's timeout too (16.5): a git whose
# archive never ends is stopped, and the last valid configuration stays.
printf 'slow\n' > "$root/work/checks/slow.txt"
publish slow vslow
realgit=$(command -v git)
mkdir -p "$root/fakebin"
cat > "$root/fakebin/git" <<EOF
#!/bin/sh
for a in "\$@"; do [ "\$a" = archive ] && exec sleep 30; done
exec "$realgit" "\$@"
EOF
chmod +x "$root/fakebin/git"
local_config "$url/ops.git" vslow '' 3s > "$root/config/vigil.config"
PATH="$root/fakebin:$PATH" fetch
check "slow archive: fetch failed" failed "$(fetch_status)"
check "slow archive: timed out" yes "$(fetch_reason | grep -q 'timed out after 3s' && echo yes || echo no)"
check "slow archive: revision unchanged" "$rev2" "$(revision)"
local_config "$url/ops.git" v2 > "$root/config/vigil.config"
fetch
check "back to v2 after the slow archive" "$rev2" "$(revision)"

# The cache deleted: FILE MISSING until it is fetched again.
rm -rf "$root/cache"
tick
check "cache deleted: FILE MISSING" yes "$(yes_no grep -q 'FILE MISSING' "$root/logs/supervisor/jobs.log")"
fetch
check "cache deleted: fetched again" 'from_git: succeeded|metric hello 2' "$(run from_git)"

# A script may be any size, as a local one may.
{
    printf 'echo "metric big 6"\nexit 0\n# '
    head -c 17000000 /dev/zero | tr '\000' x
    printf '\n'
} > "$root/share/big.sh"
{
    local_config "$url/ops.git" v2
    printf '\n[job.big]\nsource    = share\nfile      = big.sh\nrun_every = 3650d\n'
} > "$root/config/vigil.config"
fetch
check "large script: fetched" succeeded "$(fetch_status)"
check "large script: runs" 'big: succeeded|metric big 6' "$(run big)"
rm -f "$root/share/big.sh"

# A commit in ref, full or abbreviated: that commit, and not a branch.
c1=$(git --git-dir="$root/mock/www/ops.git" rev-parse v1)
local_config "$url/ops.git" "$c1" > "$root/config/vigil.config"
fetch
check "commit: fetched" succeeded "$(fetch_status)"
check "commit: unpacked at it" yes "$(yes_no test -f "$root/cache/ops/$c1/checks/hello.sh")"
check "commit: its version runs" 'from_git: succeeded|metric hello 1' "$(run from_git)"
local_config "$url/ops.git" "$(printf '%.12s' "$c1")" > "$root/config/vigil.config"
fetch
check "abbreviated commit: its version runs" 'from_git: succeeded|metric hello 1' "$(run from_git)"
check "commit: never reported unpinned" no "$(yes_no grep -rqE "ref '[0-9a-f]+' is a branch" "$root/logs/jobs/vigil_fetch")"

# A tag moved to another commit: the commit it named stays, and it is said.
# Checked every second, so the fetch below looks at the source again.
local_config "$url/ops.git" v2 1s > "$root/config/vigil.config"
fetch
check "tag: v2 again" 'from_git: succeeded|metric hello 2' "$(run from_git)"
revv2=$(revision)
printf 'echo "metric hello 7"\n' > "$root/work/checks/hello.sh"
(
    cd "$root/work" &&
        git add -A &&
        git -c user.name=vigil -c user.email=vigil@example.com commit -q -m seven &&
        git tag -f v2 > /dev/null &&
        git push -q -f --tags "$root/mock/www/ops.git" HEAD:main 2>/dev/null &&
        git --git-dir="$root/mock/www/ops.git" update-server-info
)
moved=$(git --git-dir="$root/mock/www/ops.git" rev-parse v2)
check "moved tag: the tag did move" yes "$([ "$moved" != "$(cat "$root/state/sources/ops.state" 2>/dev/null | sed -n 's/^entry *= *//p')" ] && echo yes || echo no)"
sleep 1
fetch
check "moved tag: revision unchanged" "$revv2" "$(revision)"
check "moved tag: the commit it named runs" 'from_git: succeeded|metric hello 2' "$(run from_git)"
check "moved tag: said so" yes "$(yes_no grep -rq "tag 'v2' moved from .* to $moved; still using .*(W_TAG_MOVED)" "$root/logs/jobs/vigil_fetch")"
local_config "$url/ops.git" "$moved" > "$root/config/vigil.config"
fetch
check "moved tag: ref set to the new commit takes it" 'from_git: succeeded|metric hello 7' "$(run from_git)"
# The branch below starts from hello 2 again.
printf 'echo "metric hello 2"\n' > "$root/work/checks/hello.sh"
publish eight

# Remote configuration (6.8): a pointer file, following a branch.
cat > "$root/work/hosts/h1.config" <<EOF
$(base_config)
[source.scripts]
type        = git
url         = $url/ops.git
ref         = main
check_every = 1s

[job.remote_hello]
source    = scripts
file      = checks/hello.sh
run_every = 3650d
EOF
publish four
cat > "$root/config/vigil.config" <<EOF
[vigil]
config_source = central
config_file   = hosts/h1.config

[source.central]
type        = git
url         = $url/ops.git
ref         = main
check_every = 1s
EOF
fetch
rev3=$(revision)
check "remote: activated" "source.central hosts/h1.config" "$(sed -n 's/^origin *= *//p' "$root/state/config.active")"
check "remote: job runs" 'remote_hello: succeeded|metric hello 2' "$(run remote_hello)"
check "remote: precheck" 0 "$(vigil precheck > /dev/null 2>&1; echo $?)"
# The backend is in the configuration fetched, not in the pointer file.
check "remote: precheck does not miss a backend the pointer file need not name" 0 "$(vigil precheck 2>&1 | grep -c 'no metrics backend')"
check "remote: branch reported as unpinned" yes "$(yes_no grep -rq 'W_SCRIPT_UNPINNED' "$root/logs/jobs/vigil_fetch")"

# A change on the branch is picked up at the next check.
printf 'echo "metric hello 5"\n' > "$root/work/checks/hello.sh"
publish five
sleep 2
tick
tick
check "branch: new revision" yes "$([ "$(revision)" != "$rev3" ] && echo yes || echo no)"
check "branch: new version runs" 'remote_hello: succeeded|metric hello 5' "$(run remote_hello)"
rev4=$(revision)

# A fetched configuration may not say where configuration comes from.
printf '\n[vigil]\nstate_dir = elsewhere\n' >> "$root/work/hosts/h1.config"
sed -i.bak '1,2d' "$root/work/hosts/h1.config" && rm -f "$root/work/hosts/h1.config.bak"
publish six
fetch
check "not from source: rejected" failed "$(fetch_status)"
check "not from source: reported" yes "$(yes_no grep -rq 'E_NOT_FROM_SOURCE' "$root/logs/jobs/vigil_fetch")"
check "not from source: revision unchanged" "$rev4" "$(revision)"
# A refused configuration and an unreachable source differ in the metric's
# reason (14.5), not only in the log.
tick
check "not from source: counted as invalid, not unreachable" yes "$(yes_no grep -Eq '^vigil_source_failures_total[{].*(reason="invalid".*source="central"|source="central".*reason="invalid")' "$root/metrics/vigil.prom")"
check "not from source: no unreachable count for it" no "$(yes_no grep -Eq '^vigil_source_failures_total[{].*(reason="unreachable".*source="central"|source="central".*reason="unreachable")' "$root/metrics/vigil.prom")"

# sftp: an OpenSSH server run as this user, its host key known only
# through VIGIL_TEST_SSH_CONFIG.
sshd=''
for p in /usr/sbin/sshd /usr/local/sbin/sshd "$(command -v sshd 2>/dev/null)"; do
    [ -n "$p" ] && [ -x "$p" ] && { sshd=$p; break; }
done
if [ -z "$sshd" ] || ! command -v sftp > /dev/null 2>&1 || ! command -v ssh-keygen > /dev/null 2>&1; then
    # CI installs sshd: there, a skip would hide that sftp went untested.
    if [ -n "${VIGIL_IT_REQUIRE_SFTP-}" ]; then
        check "sftp: sshd, sftp and ssh-keygen are here (VIGIL_IT_REQUIRE_SFTP)" yes no
    else
        printf '  SKIP  sftp: no sshd here\n'
    fi
else
    s=$root/ssh
    mkdir -p "$s" "$root/sftp"
    chmod 700 "$s"
    ssh-keygen -q -t ed25519 -N '' -f "$s/host" && ssh-keygen -q -t ed25519 -N '' -f "$s/user"
    cp "$s/user.pub" "$s/authorized_keys"
    # A port from this process's id; if something already listens there,
    # sshd exits at once, and the next port along is tried.
    sport=$((20000 + $$ % 20000))
    for try in 1 2 3 4 5 6 7 8 9 10; do
        cat > "$s/sshd_config" <<EOF
Port $sport
ListenAddress 127.0.0.1
HostKey $s/host
AuthorizedKeysFile $s/authorized_keys
PasswordAuthentication no
KbdInteractiveAuthentication no
UsePAM no
StrictModes no
PidFile $s/sshd.pid
Subsystem sftp internal-sftp
EOF
        "$sshd" -D -e -f "$s/sshd_config" 2> "$s/sshd.log" &
        sshd_pid=$!
        sleep 1
        kill -0 "$sshd_pid" 2> /dev/null && break
        sshd_pid=''
        sport=$((20000 + (sport - 20000 + 997) % 20000))
    done
    printf '[127.0.0.1]:%s %s\n' "$sport" "$(cut -d' ' -f1-2 "$s/host.pub")" > "$s/known_hosts"
    cat > "$s/config" <<EOF
Host 127.0.0.1
    IdentityFile $s/user
    UserKnownHostsFile $s/known_hosts
    IdentitiesOnly yes
EOF
    export VIGIL_TEST_SSH_CONFIG=$s/config
    printf 'echo "metric sftp 4"\n' > "$root/sftp/remote.sh"
    sftp_sha=$(sha256sum "$root/sftp/remote.sh" 2>/dev/null || shasum -a 256 "$root/sftp/remote.sh")
    sftp_sha=${sftp_sha%% *}
    sleep 1
    {
        base_config
        printf '[source.box]\ntype = sftp\nhost = 127.0.0.1\nport = %s\nuser = %s\npath = %s\n\n' "$sport" "$(id -un)" "$root/sftp"
        printf '[job.from_sftp]\nsource    = box\nfile      = remote.sh\nsha256    = %s\nrun_every = 3650d\n' "$sftp_sha"
    } > "$root/config/vigil.config"
    fetch
    check "sftp: activated" succeeded "$(fetch_status)"
    check "sftp: run from the cache" 'from_sftp: succeeded|metric sftp 4' "$(run from_sftp)"
    # An unknown host key is never trusted.
    : > "$s/known_hosts"
    rm -rf "$root/cache/box"
    fetch
    check "sftp: unknown host key refused" failed "$(fetch_status)"
    [ "$fail" -gt 0 ] && cat "$s/sshd.log"
    unset VIGIL_TEST_SSH_CONFIG
fi

# A stored configuration is checked against its name (16.5). The copy the
# activation record names is emptied, as a power cut can leave a file just
# written (24): it is not taken for the configuration, and a fetch is made
# at once, whatever its sources' next check, which writes it again.
mkdir -p "$root/lib"
printf 'echo "metric kept 8"\n' > "$root/lib/kept.sh"
kept_config() {
    base_config
    printf '[source.lib]\ntype = local\npath = lib\n\n[job.kept]\nsource    = lib\nfile      = kept.sh\nrun_every = 3650d\n'
}
kept_config > "$root/config/vigil.config"
fetch
rev5=$(revision)
csha=$(sed -n 's/^config *= *//p' "$root/state/config.active")
stored=$root/state/configs/$csha.config
cp "$stored" "$root/stored.whole"
fetches() { cat "$root"/logs/jobs/vigil_fetch/*.log 2>/dev/null | grep -c ' run start$'; }
activated() { sed -n 's/^activated_epoch *= *//p' "$root/state/config.active"; }
# How many times the supervisor has said a copy is damaged.
said() { cat "$root"/logs/supervisor/*-*.log 2>/dev/null | grep -c 'is damaged (its content does not match its name)'; }
# What jobs.log says while it is.
waits='^  waiting for a fetch: the stored configuration is damaged (its content does not match its name)$'
check "stored copy: activated, and its job runs" 'kept: succeeded|metric kept 8' "$(run kept)"
n=$(fetches)
was=$(activated)
: > "$stored"
check "emptied copy: vigil run refuses, and says the copy is damaged" yes "$(vigil run kept 2>&1 | grep -q "the stored configuration $stored is damaged (its content does not match its name)" && echo yes || echo no)"
check "emptied copy: precheck fails, and says so too" "1 yes" "$(vigil precheck > "$root/pc.out" 2>&1; echo $?) $(yes_no grep -q "FAIL  the stored configuration $stored is damaged (its content does not match its name)" "$root/pc.out")"
tick
check "emptied copy: not taken for the configuration, and jobs.log says why it waits" yes "$(yes_no grep -q "$waits" "$root/logs/supervisor/jobs.log")"
check "emptied copy: the supervisor says so" 1 "$(said)"
check "emptied copy: a fetch is made at once" "$((n + 1))" "$(fetches)"
check "emptied copy: the fetch writes it again" "$csha" "$(sha256_of < "$stored")"
check "emptied copy: the fetcher says so" yes "$(yes_no grep -rq 'was damaged (its content did not match its name)' "$root/logs/jobs/vigil_fetch")"
check "emptied copy: the activation record is written again" yes "$([ "$(activated)" != "$was" ] && echo yes || echo no)"
check "emptied copy: the revision is the same" "$rev5" "$(revision)"
check "emptied copy: its job runs again" 'kept: succeeded|metric kept 8' "$(run kept)"
# Removed altogether, and the fetch that writes it again fails further on
# (its source is gone): the copy and its record are written again all the
# same, so the configuration the record names can be loaded.
was=$(activated)
rm -f "$stored" "$root/state/sources/lib.state"
mv "$root/lib" "$root/lib.away"
tick
check "removed copy: the supervisor says so" yes "$(cat "$root"/logs/supervisor/*-*.log 2>/dev/null | grep -q 'the stored configuration .* is missing' && echo yes || echo no)"
check "removed copy: written again with its record, though the fetch then failed" "$csha yes failed" "$({ sha256_of < "$stored"; } 2>/dev/null) $([ "$(activated)" != "$was" ] && echo yes || echo no) $(fetch_status)"
mv "$root/lib.away" "$root/lib"

# Cut short where its sources and jobs begin, under a supervisor that keeps
# running, and with no fetcher to write it again (one is made to look under
# way). It is not taken for the configuration, it is said once however many
# ticks pass, and it is loaded at the next tick once it is whole again: here
# put back by hand, as a copy that had only been misread would be.
# Waits (up to 60s) for jobs.log to hold a line matching $1.
jobs_log() {
    local i=0
    while ! grep -q "$1" "$root/logs/supervisor/jobs.log" 2>/dev/null && [ "$i" -lt 120 ]; do sleep 0.5; i=$((i + 1)); done
    yes_no grep -q "$1" "$root/logs/supervisor/jobs.log"
}
sed '/^\[source\.lib\]/,$d' "$root/config/vigil.config" > "$stored"
printf '[launch]\njob           = vigil_fetch\nrun_id        = held\nlaunch_epoch  = %s\n' "$(($(date '+%s') + 3600))" > "$root/state/locks/vigil_fetch.held.launch"
rm -f "$root/logs/supervisor/jobs.log"
"$BASH" "$vigil_cmd" --root "$root" supervise > /dev/null 2>&1 &
sup_pid=$!
check "cut copy: a running supervisor does not take it for the configuration" yes "$(jobs_log "$waits")"
sleep 2
cp "$root/stored.whole" "$stored"
check "cut copy: it is loaded at the next tick once it is whole again" yes "$(jobs_log '^  kept: next ')"
kill -TERM "$sup_pid" 2>/dev/null
wait "$sup_pid" 2>/dev/null
sup_pid=''
rm -f "$root/state/locks/vigil_fetch.held.launch"
settle
check "cut copy: said once, however many ticks it waited" 2 "$(said)"

# A stored configuration damaged after the supervisor has loaded it (16.5,
# backlog 83). The supervisor has the configuration in memory, and every
# worker reads the copy its launch record names: so a worker checks the
# copy against its name before it uses it, and the supervisor looks at it
# again at every tick. Here the copy loses the lines that give two jobs
# their argument, and is a valid configuration all the same.
printf 'echo "ran with [$1]" >> "%s/told.args"\necho "metric told 1"\n' "$root" > "$root/lib/told.sh"
told_config() {
    kept_config
    printf '\n[job.told]\nsource    = lib\nfile      = told.sh\narg       = whole\nrun_every = 3650d\n'
    printf '\n[job.often]\nsource    = lib\nfile      = told.sh\narg       = often\nrun_every = 2s\n'
}
: > "$root/told.args"
told_config > "$root/config/vigil.config"
# The source is looked at again now, whenever it was last: its state goes.
rm -f "$root/state/sources/lib.state"
fetch
tsha=$(sed -n 's/^config *= *//p' "$root/state/config.active")
tstored=$root/state/configs/$tsha.config
cp "$tstored" "$root/told.whole"
tscript=$root/cache/lib/$(sed -n 's/^script *= *lib \([^ ]*\) [^ ]* told\.sh$/\1/p' "$root/state/config.active")/told.sh
told() { grep -c "ran with \[$1\]" "$root/told.args" 2>/dev/null; }
# A launch record as the supervisor writes one for a job of the active
# configuration, and its worker, run here as the supervisor starts it.
trid=20260101T000000Z-1-told
worker_told() {
    printf '[launch]\njob           = told\nrun_id        = %s\nlaunch_epoch  = %s\nconfig        = %s\nscript        = %s\n' \
        "$trid" "$(date '+%s')" "$tstored" "$tscript" > "$root/state/locks/told.$trid.launch"
    "$BASH" "$vigil_cmd" --root "$root" worker told --run-id "$trid" --state-dir "$root/state" > "$root/worker.out" 2>&1
}
grep -v '^arg ' "$root/told.whole" > "$tstored"
worker_told
check "damaged after load: a worker handed it does not start" 4 "$?"
check "damaged after load: the job is not run without its argument" 0 "$(told '')"
check "damaged after load: the worker says why" yes "$(yes_no grep -q "the stored configuration $tstored is damaged (its content does not match its name)" "$root/worker.out")"
check "damaged after load: its launch is left unclaimed" yes "$([ -f "$root/state/locks/told.$trid.launch" ] && echo yes || echo no)"
cp "$root/told.whole" "$tstored"
worker_told
check "whole again: the same worker runs the job, with its argument" "0 1" "$? $(told whole)"
rm -f "$root/state/locks/told.$trid".*

# Under a supervisor that has loaded it, with a job due every two seconds:
# the damage is seen at the next tick and said once, nothing is started
# from the copy meanwhile, and a fetch made at once writes it again.
rm -f "$root/logs/supervisor/jobs.log"
"$BASH" "$vigil_cmd" --root "$root" supervise > /dev/null 2>&1 &
sup_pid=$!
check "damaged after load: a supervisor has loaded the configuration" yes "$(jobs_log '^  often: next ')"
i=0; while [ "$(told often)" -lt 1 ] && [ "$i" -lt 60 ]; do sleep 0.5; i=$((i + 1)); done
check "damaged after load: and runs its job" yes "$([ "$(told often)" -ge 1 ] && echo yes || echo no)"
s=$(said)
n=$(fetches)
loaded() { cat "$root"/logs/supervisor/*-*.log 2>/dev/null | grep -c 'configuration revision .* loaded'; }
l=$(loaded)
grep -v '^arg ' "$root/told.whole" > "$tstored"
i=0; while [ "$(said)" -le "$s" ] && [ "$i" -lt 40 ]; do sleep 0.5; i=$((i + 1)); done
check "damaged after load: the supervisor says so at its next tick" "$((s + 1))" "$(said)"
i=0; while [ "$(loaded)" -le "$l" ] && [ "$i" -lt 60 ]; do sleep 0.5; i=$((i + 1)); done
check "damaged after load: a fetch is made at once" yes "$([ "$(fetches)" -gt "$n" ] && echo yes || echo no)"
check "damaged after load: which writes the copy again" "$tsha" "$(sha256_of < "$tstored")"
check "damaged after load: and the supervisor loads it again" "$((l + 1))" "$(loaded)"
n=$(told often)
# A run launched in the tick before the damage was seen has a worker that
# would not start: its launch is abandoned after the launch grace, thirty
# seconds, and the job runs at the slot after.
i=0; while [ "$(told often)" -le "$n" ] && [ "$i" -lt 150 ]; do sleep 0.5; i=$((i + 1)); done
check "damaged after load: its job runs again, with its argument" yes "$([ "$(told often)" -gt "$n" ] && echo yes || echo no)"
kill -TERM "$sup_pid" 2>/dev/null
wait "$sup_pid" 2>/dev/null
sup_pid=''
settle
i=0; while ls "$root/state/locks" 2>/dev/null | grep -q '^often\.' && [ "$i" -lt 60 ]; do sleep 0.5; i=$((i + 1)); done
check "damaged after load: no run was made from the damaged copy" 0 "$(told '')"
check "damaged after load: said once" "$((s + 1))" "$(said)"
kept_config > "$root/config/vigil.config"
fetch

# A configuration that begins with a byte order mark is kept as it is, byte
# for byte: its name is the digest of its content.
{ printf '\357\273\277'; kept_config; } > "$root/config/vigil.config"
fetch_only
bsha=$(sed -n 's/^config *= *//p' "$root/state/config.active")
check "byte order mark: the stored copy is the file, byte for byte" "$(sha256_of < "$root/config/vigil.config")" "$(sha256_of < "$root/state/configs/$bsha.config")"
check "byte order mark: its job runs" 'kept: succeeded|metric kept 8' "$(run kept)"

# A local source is copied with what its symbolic links point to (16.5): a
# link out of the source is a snapshot like any file, and a link moved to
# another directory is a change like any other.
mkdir -p "$root/links/v1" "$root/links/v2" "$root/outside"
printf 'echo "metric linked 1"\n' > "$root/outside/payload.sh"
printf 'echo "metric release 1"\n' > "$root/links/v1/rel.sh"
printf 'echo "metric release 2"\n' > "$root/links/v2/rel.sh"
ln -s "$root/outside/payload.sh" "$root/links/check.sh" 2>/dev/null
ln -s v1 "$root/links/current" 2>/dev/null
if [ ! -L "$root/links/check.sh" ] || [ ! -L "$root/links/current" ]; then
    # Git Bash copies where it cannot link.
    printf '  SKIP  local links: no symbolic links here\n'
else
    link_sha=$(sha256_of < "$root/outside/payload.sh")
    # $1: the source's directory.
    links_config() {
        base_config
        printf '[source.links]\ntype = local\npath = %s\ncheck_every = 1s\n\n' "$1"
        printf '[job.linked]\nsource    = links\nfile      = check.sh\nsha256    = %s\nrun_every = 3650d\n\n' "$link_sha"
        printf '[job.rel]\nsource    = links\nfile      = current/rel.sh\nrun_every = 3650d\n'
    }
    # The cache entry the record names for file $1 of the source.
    links_entry() { sed -n "s|^script *= *links \([^ ]*\) [^ ]* $1\$|\1|p" "$root/state/config.active"; }
    links_config links > "$root/config/vigil.config"
    fetch_only
    cached=$root/cache/links/$(links_entry check.sh)/check.sh
    check "local link: what it points to is cached, not the link" yes "$([ -f "$cached" ] && [ ! -L "$cached" ] && echo yes || echo no)"
    check "local link: it runs from the cache" 'linked: succeeded|metric linked 1' "$(run linked)"
    check "local link: a file in a linked directory runs" 'rel: succeeded|metric release 1' "$(run rel)"
    # The file the link points to changes, and the other link is moved.
    lrev=$(revision)
    printf 'echo "metric linked 9"\n' > "$root/outside/payload.sh"
    check "pinned link: the verified copy runs, before any fetch" 'linked: succeeded|metric linked 1' "$(run linked)"
    rm "$root/links/current"
    ln -s v2 "$root/links/current"
    sleep 1
    fetch_only
    check "pinned link: the change is logged" yes "$(yes_no grep -rq 'check.sh no longer matches its sha256' "$root/logs/jobs/vigil_fetch")"
    check "pinned link: the verified copy runs, after a fetch" 'linked: succeeded|metric linked 1' "$(run linked)"
    check "moved link: a new revision" yes "$([ "$(revision)" != "$lrev" ] && echo yes || echo no)"
    check "moved link: what it now points to runs" 'rel: succeeded|metric release 2' "$(run rel)"
    # A link that points nowhere, then a loop of links: the copy fails and
    # names the link, and the last verified copy stays in use.
    lrev=$(revision)
    ln -s "$root/outside/nothing" "$root/links/dangling"
    sleep 1
    fetch_only
    check "dangling link: the fetch fails, and names it" yes "$([ "$(fetch_status)" = failed ] && fetch_reason | grep -q 'source.links: cannot copy .*links/dangling' && echo yes || echo no)"
    check "dangling link: revision unchanged" "$lrev" "$(revision)"
    rm "$root/links/dangling"
    ln -s .. "$root/links/v1/up"
    sleep 1
    fetch_only
    check "link loop: the fetch fails, and names it" yes "$([ "$(fetch_status)" = failed ] && fetch_reason | grep -q 'source.links: cannot copy .*links/v1/up' && echo yes || echo no)"
    check "link loop: the last verified copy still runs" 'rel: succeeded|metric release 2' "$(run rel)"
    rm "$root/links/v1/up"
    # The link that points nowhere again, two directories down, where the
    # path to it alone is longer than the reason kept. The reason was the
    # first 200 characters of cp's line, which names the link and then says
    # why: of a line as long as this one it kept neither. It keeps both
    # ends now (backlog 84).
    p100=$(printf '%0100d' 0 | tr 0 p)
    mkdir -p "$root/links/$p100/$p100"
    ln -s "$root/outside/nothing" "$root/links/$p100/$p100/dangling"
    sleep 1
    fetch_only
    check "dangling link, deep in the source: the fetch fails, and names it all the same" yes "$([ "$(fetch_status)" = failed ] && fetch_reason | grep -q 'source.links: cannot copy .*pppppppp/dangling' && echo yes || echo no)"
    # What cp says after the name, in whatever language it says it.
    check "dangling link, deep in the source: the reason goes on to say why" yes "$(fetch_reason | grep -q 'pppppppp/dangling.\{8,\}' && echo yes || echo no)"
    rm -rf "$root/links/$p100"
    # A source that is itself a link to a directory is copied the same way.
    printf 'more\n' > "$root/links/more.txt"
    ln -s "$root/links" "$root/linked-source"
    links_config linked-source > "$root/config/vigil.config"
    fetch_only
    cached=$root/cache/links/$(links_entry current/rel.sh)
    check "linked source: cached as a directory, not a link" yes "$([ -f "$cached/more.txt" ] && [ ! -L "$cached" ] && echo yes || echo no)"
fi

# A local source holding a directory its owner may not write to (backlog
# 84). cp copies a directory's mode with it, and nothing can be taken out of
# a directory that cannot be written to: rm -rf alone left it. The copy made
# at each check goes when it is the entry the cache holds already, as it is
# whenever the source has not changed. It stayed in staging, the next copy
# went into it, and from then on the source's scripts were "not found". And
# an entry nothing names any more was never removed. The source's own
# directory cannot be written to either, as after chmod -R a-w: a directory
# like that cannot be moved to another place, so the copy was never put in
# the cache, and the fetch said its script was "not found".
mkdir -p "$root/fixed/sub"
printf 'echo "metric fixed 1"\n' > "$root/fixed/fixed.sh"
printf 'data 1\n' > "$root/fixed/sub/data.txt"
chmod 555 "$root/fixed/sub" "$root/fixed"
# By its mode: an account that may write anywhere is not told no.
no_write() { ls -ld "$1" 2>/dev/null | grep -q '^dr-x'; }
fixed_entry() { sed -n 's|^script *= *fixed \([^ ]*\) .*|\1|p' "$root/state/config.active" | head -n 1; }
{
    base_config
    printf '[source.fixed]\ntype = local\npath = %s\ncheck_every = 1s\n\n' "$root/fixed"
    printf '[job.fixed]\nsource    = fixed\nfile      = fixed.sh\nrun_every = 3650d\n'
} > "$root/config/vigil.config"
fetch_only
f1=$(fixed_entry)
check "read-only directory: fetched, and its script runs" 'succeeded fixed: succeeded|metric fixed 1' "$(fetch_status) $(run fixed)"
check "read-only directory: its copy cannot be written to either" yes "$(no_write "$root/cache/fixed/$f1/sub" && echo yes || echo no)"
sleep 1
fetch_only
check "read-only directory: the next check, of a source that has not changed, succeeds" succeeded "$(fetch_status)"
sleep 1
fetch_only
check "read-only directory: and the one after, with nothing left in staging" 'succeeded no' "$(fetch_status) $([ -e "$root/cache/staging" ] && echo yes || echo no)"
check "read-only directory: its script still runs" 'fixed: succeeded|metric fixed 1' "$(run fixed)"
# The source changes twice: its first entry is then named by neither the
# active record nor the previous one, and goes.
for n in 2 3; do
    chmod 755 "$root/fixed/sub"
    printf 'data %s\n' "$n" > "$root/fixed/sub/data.txt"
    chmod 555 "$root/fixed/sub"
    sleep 1
    fetch_only
done
check "read-only directory: an entry nothing names any more is removed" 'succeeded yes no' "$(fetch_status) $([ "$(fixed_entry)" != "$f1" ] && echo yes || echo no) $([ -e "$root/cache/fixed/$f1" ] && echo yes || echo no)"
chmod 755 "$root/fixed" "$root/fixed/sub"

# Forgetting a source leaves a run in progress its files (16.5): the cache
# of a source taken out of the configuration stays while any run is in
# progress, and goes at a later fetch.
mkdir -p "$root/slow"
cat > "$root/slow/slow.sh" <<EOF
i=0
while [ ! -e "$root/go" ] && [ "\$i" -lt 600 ]; do
    sleep 0.2
    i=\$((i + 1))
done
cat "\$(dirname "\$0")/data.txt"
EOF
printf 'metric beside 9\n' > "$root/slow/data.txt"
{
    kept_config
    printf '\n[source.slow]\ntype = local\npath = slow\n\n[job.slow]\nsource    = slow\nfile      = slow.sh\nrun_every = 3650d\n'
} > "$root/config/vigil.config"
fetch_only
slow_entry=$root/cache/slow/$(sed -n 's/^script *= *slow \([^ ]*\) .*/\1/p' "$root/state/config.active")
vigil run slow > "$root/slow.out" 2>&1 &
run_pid=$!
i=0
while ! grep -q '^status *= *running' "$root/state/jobs/slow.state" 2>/dev/null && [ "$i" -lt 120 ]; do sleep 0.5; i=$((i + 1)); done
kept_config > "$root/config/vigil.config"
fetch_only
check "forgotten source: the configuration without it is active" 0 "$(grep -c '^script *= *slow ' "$root/state/config.active")"
check "forgotten source: its cache stays while a run is in progress" yes "$(yes_no test -f "$slow_entry/data.txt")"
: > "$root/go"
wait "$run_pid"
out=$(cat "$root/slow.out")
check "forgotten source: the run in progress keeps its files" 'slow: succeeded|metric beside 9' "${out%% in *}|$(grep -h ' out metric ' "$root/logs/jobs/slow/"*.log 2>/dev/null | tail -1 | sed 's/.* out //')"
fetch_only
check "forgotten source: forgotten by a later fetch, with its cache" 'no no' "$(yes_no test -e "$root/cache/slow") $(yes_no test -e "$root/state/sources/slow.state")"

# A forgotten source whose cache cannot be removed at that moment (backlog
# 85). The source's state went first, and it is all that still names the
# source: no later fetch tried again, and the cache stayed. The cache goes
# first now, and the state only once it has. Here nothing can be taken out
# of cache/ during one fetch; its staging folder is made beforehand, since
# that fetch could not make it. An account that may write anywhere is not
# told no, and has nothing to show.
if [ "$(id -u)" -ne 0 ]; then
    mkdir -p "$root/stuck"
    printf 'echo "metric stuck 1"\n' > "$root/stuck/stuck.sh"
    {
        kept_config
        printf '\n[source.stuck]\ntype = local\npath = stuck\n\n[job.stuck]\nsource    = stuck\nfile      = stuck.sh\nrun_every = 3650d\n'
    } > "$root/config/vigil.config"
    fetch_only
    check "forgotten source, cache held: fetched first" 'succeeded yes' "$(fetch_status) $(yes_no test -d "$root/cache/stuck")"
    kept_config > "$root/config/vigil.config"
    mkdir -p "$root/cache/staging"
    chmod 555 "$root/cache"
    fetch_only
    chmod 755 "$root/cache"
    check "forgotten source, cache held: the fetch succeeds, and what could not be removed of its cache is still there, and so is its state" 'succeeded yes yes' "$(fetch_status) $(yes_no test -d "$root/cache/stuck") $(yes_no test -e "$root/state/sources/stuck.state")"
    check "forgotten source, cache held: the fetcher's log says so" 1 "$(cat "$root/logs/jobs/vigil_fetch/"*.log 2>/dev/null | grep -c 'WARN source.stuck: no longer in the configuration, but its cache could not be removed (.*); the next fetch tries again')"
    # The supervisor reports how long ago every source with a last
    # successful check was checked (14.5): this one is no longer checked.
    check "forgotten source, cache held: its state no longer says when it was last checked" '' "$(sed -n 's/^ok_epoch *= *//p' "$root/state/sources/stuck.state" 2> /dev/null)"
    fetch_only
    check "forgotten source, cache held: the next fetch removes both" 'succeeded no no' "$(fetch_status) $(yes_no test -e "$root/cache/stuck") $(yes_no test -e "$root/state/sources/stuck.state")"
fi

# A fetcher that cannot begin (backlog 85): its staging folder cannot be
# made. It left no fetch.next, and the supervisor, finding none, started a
# fetch at every tick for as long as the cache could not be written. It
# comes back in five minutes now, as on Windows a fetcher that ends on an
# error before it has looked at a source. An account that may write
# anywhere is not told no, and has nothing to show.
if [ "$(id -u)" -ne 0 ]; then
    rm -rf "$root/cache/staging"
    chmod 555 "$root/cache"
    n=$(fetches)
    t0=$(date '+%s')
    fetch_only
    next=$(sed -n 's/^next_epoch = //p' "$root/state/fetch.next" 2> /dev/null)
    check "a fetcher that cannot begin: the fetch fails, and says why" 'failed yes' "$(fetch_status) $(fetch_reason | grep -q 'cannot write .*/cache/staging' && echo yes || echo no)"
    check "a fetcher that cannot begin: it leaves fetch.next all the same, five minutes on" yes "$([ -n "$next" ] && [ "$next" -ge $((t0 + 300)) ] && [ "$next" -le $((t0 + 330)) ] && echo yes || echo no)"
    tick
    tick
    check "a fetcher that cannot begin: the ticks that follow start no fetch before then" $((n + 1)) "$(fetches)"
    chmod 755 "$root/cache"
    fetch_only
    check "a fetcher that cannot begin: once the cache can be written, the next fetch succeeds" succeeded "$(fetch_status)"
fi

# A file with a newline in its name, in a local source (backlog 85). The
# copy was listed a name a line to make the entry's digest: such a name was
# read as two, neither of them a file, so what the file held was not in the
# digest, and a change to it was not seen: the entry the cache held already
# stayed in use. Where the file system does not take such a name, there is
# nothing to show.
mkdir -p "$root/odd"
odd_name=$'two\nlines.txt'
if printf '1\n' > "$root/odd/$odd_name" 2>/dev/null; then
    printf 'echo "metric odd $(cat "$(dirname "$0")"/two*)"\n' > "$root/odd/odd.sh"
    odd_entry() { sed -n 's|^script *= *odd \([^ ]*\) .*|\1|p' "$root/state/config.active" | head -n 1; }
    {
        kept_config
        printf '\n[source.odd]\ntype = local\npath = odd\ncheck_every = 1s\n\n[job.odd]\nsource    = odd\nfile      = odd.sh\nrun_every = 3650d\n'
    } > "$root/config/vigil.config"
    fetch_only
    o1=$(odd_entry)
    check "newline in a name: fetched, and its script reads the file" 'succeeded odd: succeeded|metric odd 1' "$(fetch_status) $(run odd)"
    printf '2\n' > "$root/odd/$odd_name"
    sleep 1
    fetch_only
    check "newline in a name: a change to that file is a new entry" 'succeeded yes' "$(fetch_status) $([ -n "$o1" ] && [ "$(odd_entry)" != "$o1" ] && echo yes || echo no)"
    check "newline in a name: and its script reads what the file holds now" 'odd: succeeded|metric odd 2' "$(run odd)"
fi

# An entry that cannot be taken out of the cache (backlog 86). The fetcher
# removed an entry nothing named any more where it lay: what could be
# removed of it went, and where the folder itself could not go, it stayed
# without its files. When its source held that content again, the folder
# was taken for the whole entry, and its script was "not found" at every
# fetch, until the cache was removed by hand. An entry is moved out of the
# cache before it is removed now, and one that cannot be moved stays whole.
# Here nothing can be taken out of cache/part during one fetch. An account
# that may write anywhere is not told no, and has nothing to show.
if [ "$(id -u)" -ne 0 ]; then
    mkdir -p "$root/part"
    printf 'echo "metric part $(cat "$(dirname "$0")/data.txt")"\n' > "$root/part/part.sh"
    printf '1\n' > "$root/part/data.txt"
    part_entry() { sed -n 's|^script *= *part \([^ ]*\) .*|\1|p' "$root/state/config.active" | head -n 1; }
    part_config() {
        kept_config
        printf '\n[source.part]\ntype = local\npath = part\ncheck_every = 1s\n\n[job.part]\nsource    = part\nfile      = part.sh\nrun_every = 3650d\n'
    }
    part_config > "$root/config/vigil.config"
    fetch_only
    p1=$(part_entry)
    printf '2\n' > "$root/part/data.txt"
    sleep 1
    fetch_only
    check "entry held: fetched, and fetched again when it changed" 'succeeded yes' "$(fetch_status) $([ -n "$p1" ] && [ "$(part_entry)" != "$p1" ] && echo yes || echo no)"
    # A third revision, of the same content of the source: the first entry
    # is then named by neither record, and the fetcher removes it.
    chmod 555 "$root/cache/part"
    {
        part_config
        printf '\n[job.part_again]\nsource    = part\nfile      = part.sh\nrun_every = 3650d\n'
    } > "$root/config/vigil.config"
    sleep 1
    fetch_only
    chmod 755 "$root/cache/part"
    check "entry held: nothing of an entry that cannot be taken out of the cache is removed" 'succeeded yes yes' "$(fetch_status) $(yes_no test -f "$root/cache/part/$p1/part.sh") $(yes_no test -f "$root/cache/part/$p1/data.txt")"
    printf '1\n' > "$root/part/data.txt"
    sleep 1
    fetch_only
    check "entry held: its source holding that content again, the entry is used, and is whole" "succeeded $p1" "$(fetch_status) $(part_entry)"
    check "entry held: and its script runs from it" 'part: succeeded|metric part 1' "$(run part)"
fi

# Local again (backlog 86). When the configuration no longer named a source,
# nothing was fetched any more, and nothing cleared what fetching had left:
# the sources' caches and state stayed for good, and so did the activation
# records, so that a source added again later brought back the
# configuration last fetched, however old, until its first fetch. The
# supervisor deletes the records as it loads the local file, and starts the
# fetcher until every source is forgotten.
mkdir -p "$root/scripts"
printf 'echo "metric plain 1"\n' > "$root/scripts/plain.sh"
plain_config() {
    base_config
    printf '[job.plain]\nfile      = scripts/plain.sh\nrun_every = 3650d\n'
}
kept_config > "$root/config/vigil.config"
fetch
lrev=$(revision)
check "local again: first a source, and its job runs" 'kept: succeeded|metric kept 8' "$(run kept)"
n=$(fetches)
plain_config > "$root/config/vigil.config"
tick
check "local again: the activation records go as the local file is loaded" 'no no' "$(yes_no test -e "$root/state/config.active") $(yes_no test -e "$root/state/config.previous")"
i=0
while [ -n "$(ls "$root/state/sources" 2>/dev/null)" ] && [ "$i" -lt 8 ]; do
    tick
    i=$((i + 1))
done
check "local again: every source is forgotten, with its cache and the stored configurations" '0 0 0' "$(ls "$root/state/sources" 2>/dev/null | wc -l | tr -d ' ') $(ls "$root/cache" 2>/dev/null | grep -c -v '^staging$') $(ls "$root/state/configs" 2>/dev/null | wc -l | tr -d ' ')"
check "local again: the fetcher that cleared them succeeded, and left no time to come back at" 'succeeded no' "$(fetch_status) $(yes_no test -e "$root/state/fetch.next")"
m=$(fetches)
check "local again: it took a fetch" yes "$([ "$m" -gt "$n" ] && echo yes || echo no)"
tick
tick
check "local again: the ticks that follow start no fetch" "$m" "$(fetches)"
check "local again: the local job runs" 'plain: succeeded|metric plain 1' "$(run plain)"
# A source is added again, one that cannot be reached: the local
# configuration that was in force stays in force until its first fetch.
{
    plain_config
    printf '\n[source.far]\ntype = git\nurl  = http://127.0.0.1:1/far.git\nref  = main\n\n[job.far]\nsource    = far\nfile      = far.sh\nrun_every = 3650d\n'
} > "$root/config/vigil.config"
tick
tick
check "local again, then a source that cannot be reached: the local configuration stays in force, not the one last fetched" 'yes 0' "$(yes_no grep -q '^  waiting for the first fetch: the last valid configuration stays active$' "$root/logs/supervisor/jobs.log") $(grep -c "revision $lrev" "$root/logs/supervisor/jobs.log")"
# The last source taken out while a run from its cache is in progress: the
# cache stays for the run, and goes at a later fetch.
rm -f "$root/go"
{
    plain_config
    printf '\n[source.slow]\ntype = local\npath = slow\n\n[job.slow]\nsource    = slow\nfile      = slow.sh\nrun_every = 3650d\n'
} > "$root/config/vigil.config"
fetch_only
slow_entry=$root/cache/slow/$(sed -n 's/^script *= *slow \([^ ]*\) .*/\1/p' "$root/state/config.active")
vigil run slow > "$root/slow2.out" 2>&1 &
run_pid=$!
i=0
while ! grep -q '^status *= *running' "$root/state/jobs/slow.state" 2>/dev/null && [ "$i" -lt 120 ]; do sleep 0.5; i=$((i + 1)); done
plain_config > "$root/config/vigil.config"
t0=$(date '+%s')
tick
tick
next=$(sed -n 's/^next_epoch = //p' "$root/state/fetch.next" 2> /dev/null)
check "local again, a run in progress: its cache stays, and the fetcher comes back in five minutes" 'yes yes' "$(yes_no test -f "$slow_entry/data.txt") $([ -n "$next" ] && [ "$next" -ge $((t0 + 300)) ] && [ "$next" -le $((t0 + 330)) ] && echo yes || echo no)"
: > "$root/go"
wait "$run_pid"
out=$(cat "$root/slow2.out")
check "local again, a run in progress: the run keeps its files" 'slow: succeeded|metric beside 9' "${out%% in *}|$(grep -h ' out metric ' "$root/logs/jobs/slow/"*.log 2>/dev/null | tail -1 | sed 's/.* out //')"
rm -f "$root/state/fetch.next"
tick
tick
check "local again, a run in progress: forgotten by a later fetch" 'no no' "$(yes_no test -e "$root/cache/slow") $(yes_no test -e "$root/state/sources/slow.state")"

# A staging tree that cannot be emptied (backlog 86). It is removed before
# every copy, and the fetcher did not look at whether it went: cp copies
# into a directory that is there, so the source checked after a copy that
# failed got an entry named by, and holding, what that copy left as well.
# The source fails now, and says so. An rm that leaves the staging tree
# where it is stands in for a file system that will not let it go; the
# first source holds a file that cannot be read, and its copy fails
# part-way. An account that may read anything has nothing to show.
if [ "$(id -u)" -ne 0 ]; then
    mkdir -p "$root/first" "$root/second" "$root/shim"
    printf 'echo "metric first 1"\n' > "$root/first/first.sh"
    printf 'left by the copy that failed\n' > "$root/first/left.txt"
    printf 'not to be read\n' > "$root/first/unreadable.txt"
    chmod 000 "$root/first/unreadable.txt"
    printf 'echo "metric second 1"\n' > "$root/second/second.sh"
    cat > "$root/shim/rm" <<EOF
#!/bin/sh
if [ -e "$root/hold-tree" ]; then
    for a in "\$@"; do
        case \$a in "$root/cache/staging/tree") exit 1 ;; esac
    done
fi
exec /bin/rm "\$@"
EOF
    chmod 755 "$root/shim/rm"
    {
        plain_config
        printf '\n[source.first]\ntype = local\npath = first\ncheck_every = 1s\n\n[source.second]\ntype = local\npath = second\ncheck_every = 1s\n'
        printf '\n[job.first]\nsource    = first\nfile      = first.sh\nrun_every = 3650d\n\n[job.second]\nsource    = second\nfile      = second.sh\nrun_every = 3650d\n'
    } > "$root/config/vigil.config"
    : > "$root/hold-tree"
    rm -f "$root/state/fetch.next"
    PATH="$root/shim:$PATH" vigil supervise --once > /dev/null 2>&1
    settle
    rm -f "$root/hold-tree"
    check "staging held: the source after a copy that failed fails too, and says its staging tree could not be emptied" 'failed yes' "$(fetch_status) $(fetch_reason | grep -q "source.second: cannot empty $root/cache/staging/tree" && echo yes || echo no)"
    check "staging held: and nothing went into its cache" 0 "$(ls "$root/cache/second" 2>/dev/null | wc -l | tr -d ' ')"
    chmod 644 "$root/first/unreadable.txt"
    sleep 1
    fetch_only
    check "staging held: let go, the next fetch succeeds, and both run" 'succeeded first: succeeded|metric first 1 second: succeeded|metric second 1' "$(fetch_status) $(run first) $(run second)"
fi

if [ "$fail" -gt 0 ]; then
    printf '\nfetch log:\n'
    cat "$root/logs/jobs/vigil_fetch/"*.log 2>/dev/null | tail -40
    printf '\njobs.log:\n'
    cat "$root/logs/supervisor/jobs.log"
fi
printf '%d passed, %d failed\n' "$pass" "$fail"
[ "$fail" -eq 0 ]
