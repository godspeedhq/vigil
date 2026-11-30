# shellcheck shell=bash
#
# _phpfpm.sh - what the phpfpm pack's scripts share: one request (fetch), the
# tags and needs. Each job's script sources it; it is never run as a job.
#
# Copyright (c) Bankole Ogundero and the Vigil contributors
# SPDX-License-Identifier: Apache-2.0
#
# Provided "AS IS", WITHOUT WARRANTIES OR CONDITIONS OF ANY KIND, express or
# implied. Run it at your own risk: review it first, and test it before you
# rely on it. In no event shall the authors or copyright holders be liable
# for any claim, damages or other liability arising from its use. See the
# LICENSE file for the full terms.

export LC_ALL=C
work=$(mktemp -d "${TMPDIR:-/tmp}/vigil-phpfpm.XXXXXX") || exit 1
trap 'rm -rf "$work"' EXIT
now=$(date +%s)

# needs <program>...: stop, saying which is missing.
needs() {
    local p
    for p in "$@"; do
        command -v "$p" > /dev/null 2>&1 || { echo "$job: $p not found: the phpfpm pack's $job job needs it" >&2; exit 1; }
    done
}

# tag <text>: a tag's value: no spaces, quotes or control characters, never
# empty, at most 120 characters.
tag() {
    local s
    s=$(printf '%s' "$1" | tr -c 'A-Za-z0-9@._:/+-' '_' | cut -c 1-120)
    printf '%s' "${s:-none}"
}

# fetch <url> [<curl option>...]: the answer in $work/body. 0; 2 when nothing
# answers (a reading); 1 when it answers wrong, said on stderr.
fetch() {
    local u=$1 rc code
    shift
    curl -sS -g -m 10 "$@" -o "$work/body" -w '%{http_code}' "$u" > "$work/code" 2> "$work/err"
    rc=$?
    case $rc in
        0) ;;
        6 | 7 | 28 | 52 | 56) return 2 ;;
        *) echo "$job: $u: $(head -n 1 "$work/err")" >&2; return 1 ;;
    esac
    code=$(cat "$work/code")
    [ "$code" = 200 ] && return 0
    echo "$job: $u answered HTTP $code" >&2
    return 1
}
