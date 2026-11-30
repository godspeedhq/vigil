# shellcheck shell=bash
#
# _haproxy.sh - what the haproxy pack's scripts share: asking HAProxy's
# runtime API (ask, stat) and the tags. Each job's script sources it; it is
# never run as a job.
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
work=$(mktemp -d "${TMPDIR:-/tmp}/vigil-haproxy.XXXXXX") || exit 1
trap 'rm -rf "$work"' EXIT
now=$(date +%s)

# tag <text>: a tag's value: no spaces, quotes or control characters, never
# empty, at most 120 characters.
tag() {
    local s
    s=$(printf '%s' "$1" | tr -c 'A-Za-z0-9@._:/+-' '_' | cut -c 1-120)
    printf '%s' "${s:-none}"
}

# ask <command>: HAProxy's answer, in $work/answer. 0; 2 when nothing
# answers (a reading); stops, saying why, when the socket refuses.
ask() {
    local s=${HAPROXY_SOCKET-} host port
    if [ -z "$s" ]; then
        for s in /run/haproxy/admin.sock /var/lib/haproxy/stats /var/run/haproxy.sock; do [ -e "$s" ] && break; done
    fi
    : > "$work/answer"
    case $s in
        /*)
            [ -S "$s" ] || return 2
            [ -w "$s" ] || { echo "$job: this account may not use $s: add it to the socket's group (packs/haproxy/README.md says how)" >&2; exit 1; }
            if command -v socat > /dev/null 2>&1; then
                printf '%s\n' "$1" | socat -t 10 - "UNIX-CONNECT:$s" > "$work/answer" 2> "$work/err" || return 2
            elif command -v nc > /dev/null 2>&1; then
                printf '%s\n' "$1" | nc -U "$s" > "$work/answer" 2> "$work/err" || return 2
            else
                echo "$job: socat or nc not found: needed to read $s (or give HAPROXY_SOCKET a TCP address)" >&2
                exit 1
            fi
            ;;
        *:*)
            host=${s%:*} port=${s##*:}
            { exec 3<> "/dev/tcp/$host/$port"; } 2> /dev/null || return 2
            printf '%s\n' "$1" >&3
            cat <&3 > "$work/answer"
            exec 3<&-
            ;;
        *) echo "$job: HAPROXY_SOCKET is neither a socket file nor host:port: $s" >&2; exit 1 ;;
    esac
    [ -s "$work/answer" ] || return 2
    if grep -q '^Permission denied\|^Unknown command' "$work/answer"; then
        echo "$job: HAProxy refused \"$1\": $(head -n 1 "$work/answer")" >&2
        exit 1
    fi
    return 0
}
# stat <awk program>: "show stat" as CSV, its columns by name: f("scur").
stat() {
    ask 'show stat'
    case $? in 0) ;; *) echo "metric up 0"; exit 0 ;; esac
    echo "metric up 1"
    awk -F, -v now="$now" '
        function f(k) { return (k in col) ? $col[k] : "" }
        # A number as HAProxy gave it: awk would print a large one as 3e+09.
        function num(x) { return (x ~ /^-?[0-9]+([.][0-9]+)?$/) ? x : 0 }
        function tag(s) { gsub(/[^A-Za-z0-9@._:\/+-]/, "_", s); s = substr(s, 1, 120); return s == "" ? "none" : s }
        NR == 1 { sub(/^# /, ""); for (i = 1; i <= NF; i++) col[$i] = i; next }
        $0 == "" { next }
        '"$1" "$work/answer"
}
