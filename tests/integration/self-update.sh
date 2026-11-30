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
# Integration test: vigil self update (SPECIFICATION.md 18.7) on Linux and
# macOS, against mock-files.py as the release server, with releases built by
# tools/release/package.sh. Finding the latest release, updating, leaving
# config/ and scripts/ alone, refusing whatever does not verify, and going
# back when a new version does not run. With sudo without a password, as on
# CI runners, a running system service is updated too.
#
# HOME is a throwaway folder, so nothing of the account's own is touched.
#
# Needs python3 (or python).
#
# Exit code: 0 all passed, 1 any failed.

set -u

here=$(cd "$(dirname "$0")" && pwd)
repo=$(dirname "$(dirname "$here")")
work=$(mktemp -d "${TMPDIR:-/tmp}/vigil-update-it.XXXXXX")
work=$(cd "$work" && pwd)
pass=0
fail=0
mock_pid=''

check() {
    if [ "$2" = "$3" ]; then
        pass=$((pass + 1))
        printf '  PASS  %s\n' "$1"
    else
        fail=$((fail + 1))
        printf '  FAIL  %s: expected [%s] actual [%s]\n' "$1" "$2" "$3"
    fi
}

cleanup() {
    [ -n "$mock_pid" ] && kill "$mock_pid" 2>/dev/null
    rm -rf "$work"
}
trap cleanup EXIT

printf 'bash %s on %s\n' "$BASH_VERSION" "$(uname -s)"
python=''
for p in python3 python; do
    if "$p" -c 'import http.server' > /dev/null 2>&1; then
        python=$p
        break
    fi
done
[ -n "$python" ] || { echo "needs python3"; exit 1; }

# Publishes release $1 on the mock, and makes it the latest.
publish() {
    local d="$www/releases/download/v$1"
    mkdir -p "$d" "$www/releases/tag"
    bash "$repo/tools/release/package.sh" "$1" "$d" > /dev/null || { printf 'packaging failed\n'; exit 1; }
    : > "$www/releases/tag/v$1"
    latest "$1"
}
latest() { printf '/releases/latest /releases/tag/v%s\n' "$1" > "$work/mock/redirects"; }

version_of() { cat "$root/app/VERSION" 2> /dev/null; }
vigil() { bash "$root/app/vigil" --root "$root" "$@"; }

mkdir -p "$work/mock/www" "$work/home"
# A release key for this run, known to Vigil only through the test override.
openssl genrsa -out "$work/release.key" 2048 2> /dev/null
openssl genrsa -out "$work/other.key" 2048 2> /dev/null
openssl rsa -in "$work/release.key" -pubout -out "$work/release.pem" 2> /dev/null
export VIGIL_SIGN_KEY=$work/release.key VIGIL_TEST_RELEASE_KEY=$work/release.pem
www=$work/mock/www
case $(uname -s) in
    MINGW* | MSYS* | CYGWIN*) mockdir=$(cygpath -m "$work/mock") ;;
    *) mockdir=$work/mock ;;
esac
"$python" "$here/mock-files.py" "$mockdir" 2> "$work/mock/stderr" &
mock_pid=$!
i=0
while [ ! -s "$work/mock/port" ] && [ "$i" -lt 600 ]; do sleep 0.1; i=$((i + 1)); done
port=$(cat "$work/mock/port" 2>/dev/null)
check 'mock started' yes "$([ -n "$port" ] && echo yes || echo no)"
[ -n "$port" ] || { cat "$work/mock/stderr"; exit 1; }
export VIGIL_TEST_RELEASE_URL=http://127.0.0.1:$port
export HOME=$work/home

# --- a copy from the repository -----------------------------------------------

bash "$repo/app/vigil" version > "$work/out" 2>&1
check 'version: a repository copy says so' 1 "$(grep -c 'from the repository' "$work/out")"
bash "$repo/app/vigil" self update > "$work/out" 2>&1
check 'a repository copy is not updated' 1 "$?"
check 'saying why' 1 "$(grep -c 'update it with git' "$work/out")"

# --- the one-line path: the installer finds the latest release itself ----------------

publish 0.0.1-it
root=$work/root
sh "$www/releases/download/v0.0.1-it/install.sh" --user --prefix "$root" --instance it --backend file --no-service < /dev/null > "$work/out" 2>&1
rc=$?
check 'install from the latest release' 0 "$rc"
[ "$rc" -eq 0 ] || sed 's/^/        /' "$work/out"
check 'its version' 'Vigil 0.0.1-it' "$(vigil version)"
check 'the packs are in place' yes "$([ -f "$root/packs/base/cpu.sh" ] && echo yes || echo no)"
check 'with no other platform''s scripts' 0 "$(find "$root/packs" -name '*.ps1' | wc -l | tr -d ' ')"
check 'and in no platform folder' no "$([ -e "$root/packs/base/linux" ] && echo yes || echo no)"
printf 'mine\n' > "$root/packs/base/untouched"
check 'about: who made it' 1 "$(vigil about 2>/dev/null | grep -c '^Created by  Bankole Ogundero and the Vigil contributors$')"
check 'about: where it is' 1 "$(vigil about 2>/dev/null | grep -cF "Installed   $root")"

printf '# my change\n' >> "$root/config/vigil.config"
printf 'echo mine\n' > "$root/scripts/mine.sh"
cfg=$(cksum < "$root/config/vigil.config")

# --- nothing newer ----------------------------------------------------------------

vigil self update > "$work/out" 2>&1
check 'up to date: succeeds' 0 "$?"
check 'up to date: says so' 1 "$(grep -c 'nothing to do' "$work/out")"

# --- a newer release ------------------------------------------------------------------

publish 0.0.2-it
# A packs release (18.10), which the copies below carry for vigil pack update.
VIGIL_TEST_PACKS_NO_CLIENT=1 bash "$repo/tools/release/packs.sh" packs-2026.01.01 "$www/releases/download/packs-2026.01.01" > /dev/null ||
    { printf 'packs release failed\n'; exit 1; }
vigil self update --check > "$work/out" 2>&1
check '--check: succeeds' 0 "$?"
check '--check: names the new version' 1 "$(grep -c '0.0.2-it is available' "$work/out")"
check '--check: changes nothing' 0.0.1-it "$(version_of)"

# When /releases/latest fails (GitHub has answered 504 for half an hour while
# the downloads worked), the API names the latest release; when both fail,
# nothing is changed. The mock serves the API's answer at /api/releases/latest.
rm -f "$work/mock/redirects"
mkdir -p "$www/api/releases"
printf '{"url":"x","tag_name":"v0.0.2-it","name":"0.0.2-it"}\n' > "$www/api/releases/latest"
vigil self update --check > "$work/out" 2>&1
check 'the page failing: the API names the new version' 1 "$(grep -c '0.0.2-it is available' "$work/out")"
sh "$www/releases/download/v0.0.2-it/install.sh" --user --prefix "$work/root-api" --instance it --backend file --no-service < /dev/null > "$work/out" 2>&1
check 'the page failing: the installer asks the API' 'Vigil 0.0.2-it' "$(bash "$work/root-api/app/vigil" --root "$work/root-api" version 2>&1)"
rm -rf "$work/root-api" "$www/api"
vigil self update > "$work/out" 2>&1
check 'both failing: refused' 1 "$?"
check 'both failing: saying why' 1 "$(grep -c 'cannot reach GitHub to find the latest release' "$work/out")"
check 'both failing: changes nothing' 0.0.1-it "$(version_of)"
latest 0.0.2-it

# A job running across the update finishes, under the code it started with.
# (Not under Git Bash, where the running vigil would hold app/ in place.)
slow=0
case $(uname -s) in
    Linux | Darwin)
        slow=1
        printf 'sleep 8\necho finished slowly\n' > "$root/scripts/slow.sh"
        printf '\n[job.slow]\nfile = scripts/slow.sh\nrun_every = 3650d\n' >> "$root/config/vigil.config"
        cfg=$(cksum < "$root/config/vigil.config")
        vigil run slow > "$work/slow.out" 2>&1 &
        slow_pid=$!
        i=0
        while [ ! -f "$root/state/jobs/slow.state" ] && [ "$i" -lt 100 ]; do sleep 0.2; i=$((i + 1)); done
        ;;
esac

vigil self update > "$work/out" 2>&1
rc=$?
check 'update succeeds' 0 "$rc"
[ "$rc" -eq 0 ] || sed 's/^/        /' "$work/out"
check 'the new version is installed' 0.0.2-it "$(version_of)"
if [ "$slow" = 1 ]; then
    wait "$slow_pid"
    check 'the running job finished' 1 "$(grep -c 'run end succeeded' "$root"/logs/jobs/slow/*.log)"
    check 'and ran once' 1 "$(grep -c 'run start' "$root"/logs/jobs/slow/*.log)"
fi
check 'the configuration is untouched' "$cfg" "$(cksum < "$root/config/vigil.config")"
check 'scripts are untouched' yes "$([ -f "$root/scripts/mine.sh" ] && echo yes)"
check 'no app.old or app.new is left' no "$([ -e "$root/app.old" ] || [ -e "$root/app.new" ] && echo yes || echo no)"
check 'no service was registered' 0 "$(vigil status 2>/dev/null | grep -c '^service: active')"
vigil precheck > /dev/null 2>&1
check 'precheck refuses the test release server' 1 "$?"

# --- a version on request, older included -------------------------------------------------

vigil self update --version 0.0.1-it > /dev/null 2>&1
check '--version goes back' 0.0.1-it "$(version_of)"
vigil self update --version 9.9.9 > "$work/out" 2>&1
check 'no such release: fails' 1 "$?"
check 'no such release: says so' 1 "$(grep -c 'cannot download' "$work/out")"
check 'no such release: nothing changed' 0.0.1-it "$(version_of)"

# --- a release_url: the releases from a copy of their own (18.7) ------------------------------

# The copy holds the release files as GitHub's, and names the latest in
# releases/latest/VERSION. GitHub's stand-in names no latest at all, so
# whatever is found comes from the copy, and the mock's log shows nothing
# else was asked.
m=$www/mirror
mkdir -p "$m/releases/download" "$m/releases/latest"
cp -R "$www/releases/download/v0.0.1-it" "$www/releases/download/v0.0.2-it" "$www/releases/download/packs-2026.01.01" "$m/releases/download/"
printf '0.0.2-it\n' > "$m/releases/latest/VERSION"
mkdir -p "$m/packs/latest"
printf 'packs-2026.01.01\n' > "$m/packs/latest/RELEASE"
rm -f "$work/mock/redirects"
cp "$root/config/vigil.config" "$work/config.saved"
awk -v u="$VIGIL_TEST_RELEASE_URL/mirror" '{ print } /^\[vigil\]$/ { print "release_url = " u }' "$work/config.saved" > "$root/config/vigil.config"
from_copy() { grep '"path"' "$work/mock/requests.log" | grep -vc '"path": "/mirror/'; }
check 'release_url: about names it' 1 "$(vigil about 2>/dev/null | grep -cF "Releases    $VIGIL_TEST_RELEASE_URL/mirror")"
: > "$work/mock/requests.log"
vigil self update --check > "$work/out" 2>&1
check 'release_url: --check names the copy''s latest' 1 "$(grep -c '0.0.2-it is available' "$work/out")"
vigil self update > "$work/out" 2>&1
rc=$?
check 'release_url: update succeeds' 0 "$rc"
[ "$rc" -eq 0 ] || sed 's/^/        /' "$work/out"
check 'release_url: the new version is installed' 0.0.2-it "$(version_of)"
check 'release_url: nothing was asked of GitHub' 0 "$(from_copy)"
printf '0.0.1-it\n' > "$m/releases/latest/VERSION"
vigil self update > "$work/out" 2>&1
check 'release_url: an older latest is not taken' 0 "$?"
check 'release_url: saying why' 1 "$(grep -c 'newer than the latest release from' "$work/out")"
check 'release_url: and nothing changed' 0.0.2-it "$(version_of)"
# SHA256SUMS changed on the copy, to match a changed archive.
cp "$m/releases/download/v0.0.1-it/SHA256SUMS" "$work/sums.good"
(cd "$m/releases/download/v0.0.1-it" && printf 'x' >> vigil-0.0.1-it.tar.gz && { sha256sum vigil-0.0.1-it.tar.gz install.sh 2>/dev/null || shasum -a 256 vigil-0.0.1-it.tar.gz install.sh; } | sed 's/ \*/  /' > SHA256SUMS)
vigil self update --version 0.0.1-it > "$work/out" 2>&1
check 'release_url: a changed release is refused' 1 "$?"
check 'release_url: saying why' 1 "$(grep -c 'not signed by the Vigil release key' "$work/out")"
check 'release_url: and nothing changed' 0.0.2-it "$(version_of)"
rm "$m/releases/latest/VERSION"
vigil self update > "$work/out" 2>&1
check 'release_url: unreachable, refused' 1 "$?"
check 'release_url: naming it' 1 "$(grep -cF "cannot reach $VIGIL_TEST_RELEASE_URL/mirror to find the latest release" "$work/out")"
printf '0.0.2-it\n' > "$m/releases/latest/VERSION"
: > "$work/mock/requests.log"
vigil pack update --check > "$work/out" 2>&1
rc=$?
check 'release_url: pack update finds the packs there' 0 "$rc"
[ "$rc" -eq 0 ] || sed 's/^/        /' "$work/out"
check 'release_url: pack update asked nothing of GitHub' 0 "$(from_copy)"
: > "$work/mock/requests.log"
XDG_CACHE_HOME=$work/cache-copy vigil self refresh-check
check 'release_url: the notice''s check asks the copy' 0.0.2-it "$(cut -d ' ' -f 2 "$work/cache-copy/vigil/update-check" 2> /dev/null)"
check 'release_url: and nothing of GitHub' 0 "$(from_copy)"
cp "$work/config.saved" "$root/config/vigil.config"
latest 0.0.2-it
vigil self update --version 0.0.1-it > /dev/null 2>&1
check 'release_url: back as it was' 0.0.1-it "$(version_of)"

# --- a release_path: the releases from a folder, a share mounted here (18.7) ------------

# The same layout as a copy served over http, read with cp: the mock's log
# shows nothing was asked of it at all.
s=$work/share
mkdir -p "$s/releases/download" "$s/releases/latest"
cp -R "$www/releases/download/v0.0.1-it" "$www/releases/download/v0.0.2-it" "$www/releases/download/packs-2026.01.01" "$s/releases/download/"
printf '0.0.2-it\n' > "$s/releases/latest/VERSION"
mkdir -p "$s/packs/latest"
printf 'packs-2026.01.01\n' > "$s/packs/latest/RELEASE"
rm -f "$work/mock/redirects"
awk -v p="$s" '{ print } /^\[vigil\]$/ { print "release_path = " p }' "$work/config.saved" > "$root/config/vigil.config"
asked() { grep -c '"path"' "$work/mock/requests.log"; }
check 'release_path: about names it' 1 "$(vigil about 2>/dev/null | grep -cF "Releases    $s")"
: > "$work/mock/requests.log"
vigil self update --check > "$work/out" 2>&1
check 'release_path: --check names the folder''s latest' 1 "$(grep -c '0.0.2-it is available' "$work/out")"
vigil self update > "$work/out" 2>&1
rc=$?
check 'release_path: update succeeds' 0 "$rc"
[ "$rc" -eq 0 ] || sed 's/^/        /' "$work/out"
check 'release_path: the new version is installed' 0.0.2-it "$(version_of)"
check 'release_path: nothing was downloaded' 0 "$(asked)"
printf '0.0.1-it\n' > "$s/releases/latest/VERSION"
vigil self update > "$work/out" 2>&1
check 'release_path: an older latest is not taken' 0 "$?"
check 'release_path: saying why' 1 "$(grep -cF "newer than the latest release from $s" "$work/out")"
check 'release_path: and nothing changed' 0.0.2-it "$(version_of)"
# SHA256SUMS changed on the share, to match a changed archive.
(cd "$s/releases/download/v0.0.1-it" && printf 'x' >> vigil-0.0.1-it.tar.gz && { sha256sum vigil-0.0.1-it.tar.gz install.sh 2>/dev/null || shasum -a 256 vigil-0.0.1-it.tar.gz install.sh; } | sed 's/ \*/  /' > SHA256SUMS)
vigil self update --version 0.0.1-it > "$work/out" 2>&1
check 'release_path: a changed release is refused' 1 "$?"
check 'release_path: saying why' 1 "$(grep -c 'not signed by the Vigil release key' "$work/out")"
check 'release_path: and nothing changed' 0.0.2-it "$(version_of)"
mv "$s" "$s.away"
vigil self update > "$work/out" 2>&1
check 'release_path: missing, refused' 1 "$?"
check 'release_path: naming it and the account' 1 "$(grep -cF "cannot read the latest release from $s (as $(id -un))" "$work/out")"
mv "$s.away" "$s"
printf '0.0.2-it\n' > "$s/releases/latest/VERSION"
: > "$work/mock/requests.log"
vigil pack update --check > "$work/out" 2>&1
rc=$?
check 'release_path: pack update finds the packs there' 0 "$rc"
[ "$rc" -eq 0 ] || sed 's/^/        /' "$work/out"
XDG_CACHE_HOME=$work/cache-path vigil self refresh-check
check 'release_path: the notice''s check reads the folder' 0.0.2-it "$(cut -d ' ' -f 2 "$work/cache-path/vigil/update-check" 2> /dev/null)"
check 'release_path: and nothing was downloaded' 0 "$(asked)"
awk -v p="$s" '{ print } /^\[vigil\]$/ { print "release_path = " p; print "release_url = https://artifacts.example.com/vigil" }' "$work/config.saved" > "$root/config/vigil.config"
vigil self update > "$work/out" 2>&1
check 'release_path and release_url: refused' 1 "$?"
check 'release_path and release_url: saying why' 1 "$(grep -c "sets both 'release_url' and 'release_path'" "$work/out")"
awk '{ print } /^\[vigil\]$/ { print "release_path = releases" }' "$work/config.saved" > "$root/config/vigil.config"
vigil self update > "$work/out" 2>&1
check 'release_path relative: refused' 1 "$?"
check 'release_path relative: saying why' 1 "$(grep -c "'release_path' must be an absolute path" "$work/out")"
cp "$work/config.saved" "$root/config/vigil.config"
latest 0.0.2-it
vigil self update --version 0.0.1-it > /dev/null 2>&1
check 'release_path: back as it was' 0.0.1-it "$(version_of)"

# --- a release_url that needs a login (18.7) ------------------------------------------------

# The copy above, now answering 401 to any request without the header. The
# header's value is in Vigil's secret store; a curl ahead of the real one on
# PATH records its command lines, which must never hold the value.
printf '0.0.2-it\n' > "$m/releases/latest/VERSION"
printf '/mirror/ X-Vigil-It: Bearer it-token-1\n' > "$work/mock/require"
rm -f "$work/mock/redirects"
printf 'Bearer it-token-1' | vigil secret set RELEASES_AUTH --stdin > /dev/null
check 'login: the secret is stored' 0 "$?"
mkdir -p "$work/bin"
real_curl=$(command -v curl)
printf '#!/bin/sh\nprintf "%%s\\n" "$*" >> "%s/curl-args"\nexec "%s" "$@"\n' "$work" "$real_curl" > "$work/bin/curl"
chmod +x "$work/bin/curl"
login() {
    awk -v u="$VIGIL_TEST_RELEASE_URL/mirror" -v n="$1" -v v="$2" '{ print } /^\[vigil\]$/ { print "release_url = " u; if (n != "") print "release_header_name = " n; if (v != "") print "release_header_value = " v }' "$work/config.saved" > "$root/config/vigil.config"
}
login '' ''
vigil self update --check > "$work/out" 2>&1
check 'login: none given, refused' 1 "$?"
check 'login: saying the copy asks for one' 1 "$(grep -cF "$VIGIL_TEST_RELEASE_URL/mirror asks for a login (HTTP 401): set release_header_name and release_header_value" "$work/out")"
login X-Vigil-It secret:RELEASES_AUTH
: > "$work/mock/requests.log"
: > "$work/curl-args"
PATH=$work/bin:$PATH vigil self update --check > "$work/out" 2>&1
check 'login: --check names the copy''s latest' 1 "$(grep -c '0.0.2-it is available' "$work/out")"
check 'login: the header was sent' yes "$([ "$(grep -c '"X-Vigil-It": "Bearer it-token-1"' "$work/mock/requests.log")" -gt 0 ] && echo yes || echo no)"
PATH=$work/bin:$PATH vigil self update > "$work/out" 2>&1
rc=$?
check 'login: update succeeds' 0 "$rc"
[ "$rc" -eq 0 ] || sed 's/^/        /' "$work/out"
check 'login: the new version is installed' 0.0.2-it "$(version_of)"
check 'login: nothing was asked of GitHub' 0 "$(from_copy)"
check 'login: curl was used' yes "$([ -s "$work/curl-args" ] && echo yes || echo no)"
check 'login: the value was on no command line' 0 "$(grep -c 'it-token-1' "$work/curl-args")"
check 'login: nor in the output' 0 "$(grep -c 'it-token-1' "$work/out")"
: > "$work/mock/requests.log"
vigil pack update --check > "$work/out" 2>&1
rc=$?
check 'login: pack update finds the packs there' 0 "$rc"
[ "$rc" -eq 0 ] || sed 's/^/        /' "$work/out"
check 'login: pack update asked nothing of GitHub' 0 "$(from_copy)"
XDG_CACHE_HOME=$work/cache-login vigil self refresh-check
check 'login: the notice''s check uses it' 0.0.2-it "$(cut -d ' ' -f 2 "$work/cache-login/vigil/update-check" 2> /dev/null)"
printf 'Bearer it-wrong-1' | vigil secret set RELEASES_AUTH --stdin > /dev/null
vigil self update --check > "$work/out" 2>&1
check 'login: a wrong one, refused' 1 "$?"
check 'login: saying the login was refused' 1 "$(grep -cF "$VIGIL_TEST_RELEASE_URL/mirror refused the login (HTTP 401): check release_header_value" "$work/out")"
check 'login: not saying what was sent' 0 "$(grep -c 'it-wrong-1' "$work/out")"
printf 'Bearer it-token-1' | vigil secret set RELEASES_AUTH --stdin > /dev/null
login X-Vigil-It env:VIGIL_IT_NOT_SET
vigil self update --check > "$work/out" 2>&1
check 'login: a secret not there, refused' 1 "$?"
check 'login: naming it' 1 "$(grep -c 'release_header_value env:VIGIL_IT_NOT_SET unavailable: not set in the environment' "$work/out")"
# A redirect elsewhere is not followed, so the header goes nowhere else.
login X-Vigil-It secret:RELEASES_AUTH
mkdir -p "$www/elsewhere"
printf '0.0.2-it\n' > "$www/elsewhere/VERSION"
printf '/mirror/releases/latest/VERSION /elsewhere/VERSION\n' > "$work/mock/redirects"
: > "$work/mock/requests.log"
vigil self update --check > "$work/out" 2>&1
check 'login: a redirect, refused' 1 "$?"
check 'login: saying why' 1 "$(grep -c 'redirected the request (HTTP 302): Vigil follows no redirect while release_header_name is set' "$work/out")"
check 'login: the redirect was not followed' 0 "$(grep -c '/elsewhere/' "$work/mock/requests.log")"
rm -f "$work/mock/redirects"
awk '{ print } /^\[vigil\]$/ { print "release_header_name = X-Vigil-It"; print "release_header_value = secret:RELEASES_AUTH" }' "$work/config.saved" > "$root/config/vigil.config"
vigil self update --check > "$work/out" 2>&1
check 'login without release_url: refused' 1 "$?"
check 'login without release_url: saying why' 1 "$(grep -c "sets 'release_header_name' without 'release_url'" "$work/out")"
login X-Vigil-It ''
vigil self update --check > "$work/out" 2>&1
check 'login: half of it, refused' 1 "$?"
check 'login: half of it, saying why' 1 "$(grep -c "needs both 'release_header_name' and 'release_header_value'" "$work/out")"
rm -f "$work/mock/require"
cp "$work/config.saved" "$root/config/vigil.config"
latest 0.0.2-it
vigil self update --version 0.0.1-it > /dev/null 2>&1
check 'login: back as it was' 0.0.1-it "$(version_of)"

# --- what does not verify changes nothing ---------------------------------------------------

d=$www/releases/download/v0.0.2-it
cp "$d/install.sh" "$work/install.sh.good"
printf '\n# tampered\n' >> "$d/install.sh"
vigil self update > "$work/out" 2>&1
check 'a tampered installer is refused' 1 "$?"
check 'saying why' 1 "$(grep -c 'does not match its SHA256SUMS' "$work/out")"
check 'and nothing changed' 0.0.1-it "$(version_of)"
cp "$work/install.sh.good" "$d/install.sh"

cp "$d/vigil-0.0.2-it.tar.gz" "$work/good.tar.gz"
printf 'x' >> "$d/vigil-0.0.2-it.tar.gz"
vigil self update > "$work/out" 2>&1
check 'a tampered archive is refused' 1 "$?"
check 'saying why' 1 "$(grep -c 'SHA-256 mismatch' "$work/out")"
check 'and nothing changed' 0.0.1-it "$(version_of)"
cp "$work/good.tar.gz" "$d/vigil-0.0.2-it.tar.gz"

cp "$d/SHA256SUMS.sig" "$work/good.sig"
openssl dgst -sha256 -sign "$work/other.key" -out "$d/SHA256SUMS.sig" "$d/SHA256SUMS"
vigil self update > "$work/out" 2>&1
check 'a release signed by another key is refused' 1 "$?"
check 'saying why' 1 "$(grep -c 'not signed by the Vigil release key' "$work/out")"
check 'and nothing changed' 0.0.1-it "$(version_of)"
rm -f "$d/SHA256SUMS.sig"
vigil self update > "$work/out" 2>&1
check 'an unsigned release is refused' 1 "$?"
check 'and nothing changed' 0.0.1-it "$(version_of)"
cp "$work/good.sig" "$d/SHA256SUMS.sig"
saved_key=$VIGIL_TEST_RELEASE_KEY
VIGIL_TEST_RELEASE_KEY=$work/no-such-key.pem
vigil self update > "$work/out" 2>&1
check 'with no release key, the update is refused' 1 "$?"
check 'saying why' 1 "$(grep -c 'release key .* is missing' "$work/out")"
check 'and nothing changed' 0.0.1-it "$(version_of)"
VIGIL_TEST_RELEASE_KEY=$saved_key

# --- a release that does not run: back to the one that does ------------------------------------

mkdir "$work/broken"
tar -xzf "$d/vigil-0.0.2-it.tar.gz" -C "$work/broken"
mv "$work/broken/vigil-0.0.2-it" "$work/broken/vigil-0.0.3-it"
printf '0.0.3-it\n' > "$work/broken/vigil-0.0.3-it/app/VERSION"
printf '#!/usr/bin/env bash\nexit 1\n' > "$work/broken/vigil-0.0.3-it/app/vigil"
d3=$www/releases/download/v0.0.3-it
mkdir -p "$d3"
tar -czf "$d3/vigil-0.0.3-it.tar.gz" -C "$work/broken" vigil-0.0.3-it
cp "$repo/install.sh" "$d3/"
(cd "$d3" && { sha256sum vigil-0.0.3-it.tar.gz install.sh 2>/dev/null || shasum -a 256 vigil-0.0.3-it.tar.gz install.sh; } | sed 's/ \*/  /' > SHA256SUMS)
openssl dgst -sha256 -sign "$work/release.key" -out "$d3/SHA256SUMS.sig" "$d3/SHA256SUMS"
: > "$www/releases/tag/v0.0.3-it"
latest 0.0.3-it
vigil self update > "$work/out" 2>&1
check 'a release that does not run fails' 1 "$?"
check 'saying why' 1 "$(grep -c 'went back to the version that was installed' "$work/out")"
check 'the old version is back' 0.0.1-it "$(version_of)"
check 'and works' 'Vigil 0.0.1-it' "$(vigil version)"
check 'no app.old is left' no "$([ -e "$root/app.old" ] && echo yes || echo no)"

# --- runs waiting for a slot survive a restart -------------------------------------------------

printf 'echo waited\n' > "$root/scripts/waited.sh"
printf '\n[job.waited]\nfile = scripts/waited.sh\nrun_every = 3650d\n' >> "$root/config/vigil.config"
mkdir -p "$root/state"
printf 'pending= waited gone\nqueued=\n' > "$root/state/pending"
vigil supervise --once > /dev/null 2>&1
i=0
while [ ! -f "$root/state/jobs/waited.state" ] && [ "$i" -lt 100 ]; do sleep 0.2; i=$((i + 1)); done
check 'a waiting run is picked up' yes "$([ -f "$root/state/jobs/waited.state" ] && echo yes || echo no)"
check 'and the list is cleared' no "$([ -e "$root/state/pending" ] && echo yes || echo no)"

# --- update notices ----------------------------------------------------------------------------

latest 0.0.2-it
export XDG_CACHE_HOME=$work/cache
vigil version > "$work/out" 2> "$work/err"
check 'notice: stdout stays clean' 'Vigil 0.0.1-it' "$(cat "$work/out")"
i=0
while [ ! -f "$XDG_CACHE_HOME/vigil/update-check" ] && [ "$i" -lt 100 ]; do sleep 0.2; i=$((i + 1)); done
vigil version > /dev/null 2> "$work/err"
check 'notice: names the new version' 1 "$(grep -c 'Vigil 0.0.2-it is available' "$work/err")"
grep -q 'is available' "$work/err" || { printf '        cache: '; cat "$XDG_CACHE_HOME/vigil/update-check"; cat "$work/err"; }
vigil precheck > /dev/null 2> "$work/err"
check 'notice: precheck names it too' 1 "$(grep -c 'Vigil 0.0.2-it is available' "$work/err")"
VIGIL_NO_UPDATE_CHECK=1 vigil version > /dev/null 2> "$work/err"
check 'notice: can be turned off' 0 "$(wc -c < "$work/err" | tr -d ' ')"
: > "$work/mock/requests.log"
vigil version > /dev/null 2>&1
sleep 2
check 'notice: asks at most once a day' 0 "$(grep -c '"path"' "$work/mock/requests.log")"

# --- hot reload: a supervisor that is running, whoever started it --------------------------------

case $(uname -s) in
    Linux | Darwin)
        vigil self update --version 0.0.1-it > /dev/null 2>&1
        # An earlier supervisor's version is still on disk: without this, the
        # wait below can end before this one has started, and the update
        # land before it reads its version, leaving nothing to reload.
        rm -f "$root/state/supervisor.version"
        # Not through vigil(): $! would be the function's subshell.
        bash "$root/app/vigil" --root "$root" supervise > /dev/null 2>&1 &
        sup=$!
        i=0
        while [ "$(vigil version --supervisor 2>/dev/null)" != 0.0.1-it ] && [ "$i" -lt 100 ]; do sleep 0.2; i=$((i + 1)); done
        check 'reload: the supervisor is running' 0.0.1-it "$(vigil version --supervisor)"
        vigil self update --version 0.0.2-it > "$work/out" 2>&1
        check 'reload: updated' 0 "$?"
        i=0
        while [ "$(vigil version --supervisor 2>/dev/null)" != 0.0.2-it ] && [ "$i" -lt 100 ]; do sleep 0.2; i=$((i + 1)); done
        check 'reload: it came up as the new version' 0.0.2-it "$(vigil version --supervisor)"
        check 'reload: the same process' yes "$(kill -0 "$sup" 2>/dev/null && echo yes || echo no)"
        kill "$sup" 2>/dev/null
        wait "$sup" 2>/dev/null
        check 'self update leaves the packs alone' yes "$([ -f "$root/packs/base/untouched" ] && echo yes || echo no)"
        check 'reload: it says so' 1 "$(grep -hc 'reloading: Vigil 0.0.1-it to 0.0.2-it' "$root"/logs/supervisor/2*.log | sort -n | tail -1)"
        if [ "$(grep -hc 'reloading: Vigil 0.0.1-it to 0.0.2-it' "$root"/logs/supervisor/2*.log | sort -n | tail -1)" != 1 ]; then
            cat "$root"/logs/supervisor/2*.log | tail -24 | sed 's/^/        sup: /'
            sed 's/^/        update: /' "$work/out"
        fi
        grep -q 'reloading: Vigil' "$root"/logs/supervisor/2*.log || { ls -la "$root"/logs/supervisor; tail -n 12 "$root"/logs/supervisor/2*.log; cat "$work/out"; }
        ;;
esac

# --- another account's install ---------------------------------------------------------------

latest 0.0.2-it
if [ "$(uname -s)" = Linux ] && sudo -n true 2> /dev/null; then
    sudo chown -R root "$root/app"
    vigil self update --version 0.0.1-it > "$work/out" 2>&1
    check "another account's install is refused" 1 "$?"
    check 'saying who should' 1 "$(grep -c 'run this as that account' "$work/out")"
    sudo chown -R "$(id -u)" "$root/app"
fi

# --- a running system service -----------------------------------------------------------------

if ! sudo -n true 2> /dev/null; then
    printf 'SKIP system mode: needs sudo without a password\n'
else
    sys=/opt/vigil-update-$$
    sudo VIGIL_TEST_RELEASE_URL="$VIGIL_TEST_RELEASE_URL" VIGIL_TEST_RELEASE_KEY="$VIGIL_TEST_RELEASE_KEY" sh "$www/releases/download/v0.0.1-it/install.sh" --system --prefix "$sys" --version 0.0.1-it --instance it-sys < /dev/null > "$work/out" 2>&1
    rc=$?
    check 'system: installed' 0 "$rc"
    [ "$rc" -eq 0 ] || sed 's/^/        /' "$work/out"
    active() { sudo /usr/local/bin/vigil status 2> /dev/null | sed -n '1s/^service: \([a-z]*\).*/\1/p'; }
    check 'system: the service is active' active "$(active)"
    pid_of() { sudo sed -n 's/^pid = //p' "$sys/state/supervisor.lock"; }
    i=0
    while [ -z "$(pid_of)" ] && [ "$i" -lt 50 ]; do sleep 0.2; i=$((i + 1)); done
    pid1=$(pid_of)
    sudo VIGIL_TEST_RELEASE_URL="$VIGIL_TEST_RELEASE_URL" VIGIL_TEST_RELEASE_KEY="$VIGIL_TEST_RELEASE_KEY" /usr/local/bin/vigil self update > "$work/out" 2>&1
    rc=$?
    check 'system: updated' 0 "$rc"
    [ "$rc" -eq 0 ] || sed 's/^/        /' "$work/out"
    check 'system: the new version' 0.0.2-it "$(cat "$sys/app/VERSION")"
    check 'system: the service is active after' active "$(active)"
    check 'system: not restarted: the same process' "$pid1" "$(pid_of)"
    latest 0.0.3-it
    sudo VIGIL_TEST_RELEASE_URL="$VIGIL_TEST_RELEASE_URL" VIGIL_TEST_RELEASE_KEY="$VIGIL_TEST_RELEASE_KEY" /usr/local/bin/vigil self update > "$work/out" 2>&1
    check 'system: a release that does not run fails' 1 "$?"
    check 'system: the old version is back' 0.0.2-it "$(cat "$sys/app/VERSION")"
    check 'system: and its service is active' active "$(active)"
    # A narrow sudo rule: one person, one command, without being root.
    me=$(id -un)
    latest 0.0.2-it
    sudo sh "$repo/install.sh" --system --prefix "$sys" --archive "$www/releases/download/v0.0.1-it/vigil-0.0.1-it.tar.gz" --key "$VIGIL_TEST_RELEASE_KEY" --update-by "$me" < /dev/null > "$work/out" 2>&1
    check 'update-by: installed' 0 "$?"
    check 'update-by: the rule is two commands' 1 "$(sudo grep -c "^$me ALL=(root) NOPASSWD: $sys/app/vigil self update, $sys/app/vigil self update --from-config\$" /etc/sudoers.d/vigil)"
    printf 'Defaults env_keep += "VIGIL_TEST_RELEASE_URL VIGIL_TEST_RELEASE_KEY"\n' | sudo tee /etc/sudoers.d/vigil-test > /dev/null
    /usr/local/bin/vigil self update > "$work/out" 2>&1
    rc=$?
    check 'update-by: updated, not as root' 0 "$rc"
    [ "$rc" -eq 0 ] || sed 's/^/        /' "$work/out"
    check 'update-by: the release is installed' 0.0.2-it "$(cat "$sys/app/VERSION")"
    check 'update-by: the service is active' active "$(active)"
    /usr/local/bin/vigil self update --version 0.0.1-it > "$work/out" 2>&1
    check 'update-by: no version of your own choosing' 1 "$?"
    # The configuration's version (18.11): the rule's second command, which
    # root reads from the configuration itself. Older included.
    sudo awk '{ print } /^\[vigil\]$/ { print "version = 0.0.1-it" }' "$sys/config/vigil.config" > "$work/cfg"
    sudo cp "$work/cfg" "$sys/config/vigil.config"
    /usr/local/bin/vigil self update > "$work/out" 2>&1
    check 'update-by: refused while the configuration names a version' 1 "$(grep -c 'set in the configuration (version = 0.0.1-it)' "$work/out")"
    sudo -n "$sys/app/vigil" self update --from-config > "$work/out" 2>&1
    rc=$?
    check 'update-by: the configuration''s version, through the rule' 0 "$rc"
    [ "$rc" -eq 0 ] || sed 's/^/        /' "$work/out"
    check 'update-by: that release is installed' 0.0.1-it "$(cat "$sys/app/VERSION")"
    sudo rm -f /etc/sudoers.d/vigil-test
    sudo /usr/local/bin/vigil uninstall --yes > /dev/null 2>&1
    check 'system: uninstall succeeds' 0 "$?"
    check 'system: the sudo rule is gone' no "$(sudo test -e /etc/sudoers.d/vigil && echo yes || echo no)"
    [ "$(uname -s)" = Linux ] && sudo userdel vigil 2> /dev/null
fi

printf '%d passed, %d failed\n' "$pass" "$fail"
[ "$fail" -eq 0 ]
