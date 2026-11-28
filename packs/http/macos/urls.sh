#!/usr/bin/env bash
#
# urls.sh - HTTP and HTTPS URLs: whether each answers, its status code, why
# not, and how long the answer took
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
# Sends a GET to each URL in HTTP_TARGETS, as a client would, and reads the
# answer: its status code, and how long the whole answer took. A URL is up
# when it answers with a status below 400 (a redirect is an answer: it is
# not followed). One that does not answer says why: refused, no such host,
# unreachable, timeout, a TLS certificate it cannot trust or a handshake
# that failed, or an answer that is not HTTP. The answer's body is read and
# dropped. Each URL has HTTP_TIMEOUT seconds (10 by default).
#
# HTTP_TARGETS lists the URLs, separated by spaces: http:// or https://. A
# URL with a login in it (user:password@) is not checked: it would put the
# password where others read it. A URL's tag leaves out its query (after ?),
# which can hold a token. HTTPS is checked against the trusted CAs, and
# HTTP_CACERT, a CA file in PEM, for certificates from a private CA as well.
# For a certificate's days to expiry, the tls pack reads them.
#
# Metrics:
#   targets              the URLs in HTTP_TARGETS
#   targets_down         of those, how many were not up
#   up                   1 when it answered with a status below 400, else 0;
#                        tagged target=<the URL, without its query or a
#                        login> and
#                        reason=<ok, http_error, refused, no_such_host,
#                        unreachable, timeout, tls_failed, bad_answer,
#                        bad_target>. http_error: a status of 400 or more;
#                        tls_failed: a certificate not trusted or not for
#                        the name, or a handshake that failed; bad_answer:
#                        not HTTP, or closed before answering; bad_target:
#                        not an http:// or https:// URL, or one with a login
#   status_code          the status it answered with, when it answered
#   response_ms          the time from the start to the end of the answer
#                        (with the start of curl, a few ms), when it answered
#   targets_not_shown    URLs past the first 50, left out
#
# Example output:
#   metric up 1 target=https://example.com/ reason=ok
#   metric status_code 200 target=https://example.com/
#   metric response_ms 84 target=https://example.com/
#   metric up 0 target=https://shop.example.com/health reason=http_error
#   metric status_code 503 target=https://shop.example.com/health
#   metric response_ms 12 target=https://shop.example.com/health
#   metric up 0 target=http://10.0.0.9:8080/ reason=refused
#   metric targets 3
#   metric targets_down 2
#
# Reading the results (starting points: tune them to your sites):
#   Healthy  up 1, with the status_code you expect (a 200 from a health
#            endpoint; a 301 or 302 from a page that sends you on);
#            targets_down 0.
#   Watch    response_ms well above its usual; a status_code that changed
#            (a 200 that is now a 302 to a login page).
#   Act      up 0 (reason says why: http_error with its status_code, 5xx a
#            server broken, 4xx a page gone or refused; refused or timeout,
#            nothing answering; tls_failed, clients refusing it too);
#            targets_down above 0.
#
# Requires: bash (its /dev/tcp, to say why curl could not connect), curl,
#   awk
# Exit code: 0, whatever the URLs; 1 if curl is missing, or HTTP_CACERT
#   cannot be read
#
# Example (vigil.config):
#   [job.http_urls]
#   file        = packs/http/urls.sh
#   metric_name = http
#   run_every   = 1m
#   env         = HTTP_TARGETS=https://example.com/ https://shop.example.com/health http://10.0.0.9:8080/

set -u

job=urls
command -v curl > /dev/null 2>&1 || { echo "$job: curl not found" >&2; exit 1; }
ca=${HTTP_CACERT-}
if [ -n "$ca" ] && [ ! -r "$ca" ]; then echo "$job: HTTP_CACERT: cannot read $ca" >&2; exit 1; fi
limit=${HTTP_TIMEOUT:-10}
case $limit in '' | *[!0-9]*) limit=10 ;; esac
work=$(mktemp -d "${TMPDIR:-/tmp}/vigil-http.XXXXXX") || exit 1
trap 'rm -rf "$work"' EXIT

# The CAs to check against: the system's and HTTP_CACERT together (curl's
# --cacert alone would put the one in place of the others).
a=(-s -S -o /dev/null -w '%{http_code} %{time_total}' --max-time "$limit" -A 'vigil-http-pack/1.0')
if [ -n "$ca" ]; then
    for b in /etc/pki/tls/certs/ca-bundle.crt /etc/ssl/certs/ca-certificates.crt /etc/ssl/ca-bundle.pem /etc/ssl/cert.pem; do
        [ -r "$b" ] && { cat "$b"; echo; break; }
    done > "$work/ca.pem"
    cat "$ca" >> "$work/ca.pem"
    a+=(--cacert "$work/ca.pem")
fi

# tag <text>: as a tag's value: no spaces, quotes or control characters, at
# most 120 characters.
tag() {
    local t=${1//[^A-Za-z0-9@._:\/+-]/_}
    [ -n "$t" ] || t=none
    printf '%s' "${t:0:120}"
}

# within <seconds> <command>...: runs it, stopped (exit 143) when it takes
# longer.
within() {
    local t=$1 p w rc
    shift
    "$@" &
    p=$!
    (
        trap 'kill "$s" 2> /dev/null; exit 0' TERM
        sleep "$t" &
        s=$!
        wait "$s"
        : > "$work/late"
        kill "$p" 2> /dev/null
    ) &
    w=$!
    wait "$p"
    rc=$?
    kill "$w" 2> /dev/null
    wait "$w" 2> /dev/null
    # Stopped: bash 3.2 (macOS) reports a connect it was stopped in as an
    # error of its own, not as stopped.
    [ -e "$work/late" ] && { rm -f "$work/late"; return 143; }
    return "$rc"
}

# dial <host> <port>: connects, and closes at once (in its own subshell).
dial() { exec 3<> "/dev/tcp/$1/$2"; }

# not_connected <url>: why curl could not connect, which curl 8 does not
# say: a connection of its own to the URL's host and port.
not_connected() {
    local hp host port
    hp=${1#*://}
    hp=${hp%%[/?#]*}
    case $hp in
        \[*\]:*) host=${hp%%]*}; host=${host#[}; port=${hp##*]:} ;;
        \[*\]) host=${hp#[}; host=${host%]}; port='' ;;
        *:*) host=${hp%:*}; port=${hp##*:} ;;
        *) host=$hp; port='' ;;
    esac
    case $1 in https:*) port=${port:-443} ;; *) port=${port:-80} ;; esac
    within "$limit" dial "$host" "$port" 2> "$work/dial"
    if [ "$?" -ge 128 ] || grep -qi 'timed out' "$work/dial"; then echo timeout
    elif grep -qi 'refused' "$work/dial"; then echo refused
    else echo unreachable
    fi
}

# The URLs, one a line.
targets() {
    local t
    set -f
    # shellcheck disable=SC2086
    for t in ${HTTP_TARGETS-}; do printf '%s\n' "$t"; done
    set +f
}

n=0
down=0
while IFS= read -r e; do
    [ -n "$e" ] || continue
    n=$((n + 1))
    [ "$n" -gt 50 ] && continue
    # The tag: the URL without its query, and without a login, if it has one.
    u=${e%%[?#]*}
    rest=${u#*://}
    case ${rest%%/*} in *@*) u="${u%%://*}://${rest#*@}" ;; esac
    t="target=$(tag "$u")"
    rest=${e#*://}
    case $e in
        http://* | https://*)
            case ${rest%%/*} in *@*) why=bad_target ;; *) why='' ;; esac ;;
        *) why=bad_target ;;
    esac
    if [ -n "$why" ]; then
        echo "metric up 0 $t reason=$why"
        down=$((down + 1))
        continue
    fi
    out=$(curl "${a[@]}" -- "$e" 2> "$work/err")
    rc=$?
    code=${out%% *}
    secs=${out#* }
    case $code in '' | *[!0-9]* | 000) code='' ;; esac
    if [ -n "$code" ]; then
        if [ "$rc" = 28 ]; then why=timeout
        elif [ "$code" -lt 400 ]; then why=ok
        else why=http_error
        fi
    else
        case $rc in
            6) why=no_such_host ;;
            7) why=$(not_connected "$e") ;;
            28) why=timeout ;;
            35 | 51 | 53 | 54 | 58 | 59 | 60 | 64 | 66 | 77 | 80 | 82 | 83 | 90 | 91) why=tls_failed ;;
            *) why=bad_answer ;;
        esac
    fi
    if [ "$why" = ok ]; then echo "metric up 1 $t reason=ok"; else echo "metric up 0 $t reason=$why"; down=$((down + 1)); fi
    if [ -n "$code" ]; then
        echo "metric status_code $code $t"
        awk -v s="$secs" -v t="$t" 'BEGIN { printf "metric response_ms %d %s\n", s * 1000 + 0.5, t }'
    fi
done <<< "$(targets)"

echo "metric targets $n"
echo "metric targets_down $down"
[ "$n" -gt 50 ] && echo "metric targets_not_shown $((n - 50))"
exit 0
