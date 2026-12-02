# shellcheck shell=bash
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
# Vigil backends - bash 3.2 compatible.
#
# Datadog (Series API v2), OpenTelemetry (OTLP/HTTP, JSON encoding) and Splunk
# (HTTP Event Collector), SPECIFICATION.md 15.3; and the webhook and feed
# backends, below them. Builds one request from a batch of spool event
# files, sends it with the HTTPS client of stores.sh, and says what became
# of the batch. Must behave exactly as Backends.ps1 - tests/conformance/backend
# holds the shared cases.
#
#   vigil_backend_body <type> <now> <events file>...
#     The request body for the batch, into _vb_body, with _vb_points events
#     in it. The events left out are counted in _vb_drops ("<reason> <count>"
#     lines): invalid (not an event line, or one with a control character)
#     and, for datadog, too_old (more than an hour old, which Datadog would
#     discard without saying so). For otel, the running totals of counts
#     are read from _vb_totals and the new ones left in _vb_totals_new.
#   vigil_backend_send <root> <name> <type> <events file>...
#     Delivers the batch to [backend.<name>]. Returns 0 when the batch is
#     done with, with _vb_sent the events accepted and _vb_drops the events
#     left out, including those the backend rejected as malformed (rejected);
#     or 1, with _vb_why saying why, when it is to be retried later. The
#     credential reaches curl on its standard input only. For otel, the
#     caller keeps _vb_totals_new once the batch is done with, and passes
#     it back in _vb_totals with the next batch.
#   vigil_webhook_send <root> <name> <state file> <event file>...
#     The webhook backend: a JSON POST when a job's run ends differently
#     from its last one. Returns 1, with _vb_why set, to be tried again.
#   vigil_feed_send <root> <name> <state dir> <event file>...
#     The feed backend: the same changes, written to an Atom file.
#
# Requires config.sh, schedule.sh, secrets.sh, stores.sh and worker.sh.

# Datadog drops points older than this many seconds without an error.
VIGIL_DATADOG_MAX_AGE=3600

# Patterns kept in variables: bash 3.2 misreads some of them inline.
_vigil_backend_num='^-?(0|[1-9][0-9]*)(\.[0-9]+)?$'
_vigil_backend_epoch='^(0|[1-9][0-9]{0,11})$'
_vigil_backend_name='^[A-Za-z0-9_.]+$'
_vigil_backend_rejected='"rejectedDataPoints"[[:space:]]*:[[:space:]]*"?([0-9]+)'
# A count kept as a running total: whole, and small enough that a total of
# them stays exact.
_vigil_backend_whole='^(0|[1-9][0-9]{0,14})$'
_vigil_backend_nl=$'\n'
_vigil_backend_tab=$'\t'
# A line of running totals: "<series>\t<start ns>\t<total>\t<last ns>".
_vigil_backend_total=$'^[^\t]+\t-?[0-9]{1,19}\t[0-9]{1,19}\t[0-9]{1,19}$'

# The time requests are made at; replaced by the conformance runner.
_vigil_backend_now() {
    _vb_now=$(date '+%s')
}

# The name of a tag as a Splunk field, into _vb_key: a name Splunk keeps for
# itself gets a prefix.
_vigil_splunk_key() {
    case $1 in
        metric_name | source | sourcetype | index | time | host | _*) _vb_key=tag_$1 ;;
        *) _vb_key=$1 ;;
    esac
}

# $1 as a JSON string, into _vb_q: escaped only when it needs to be.
_vigil_backend_quote() {
    case $1 in
        *[\"\\]*) _vigil_json_quote "$1"; _vb_q=$_vh_enc ;;
        *) _vb_q="\"$1\"" ;;
    esac
}

# Appends $1 to the body, through a short buffer: appending to one long
# string copies all of it each time, and a batch of thousands of events
# would take minutes. vigil_backend_body adds what is left in the buffer.
_vigil_backend_add() {
    _vb_buf=$_vb_buf$1
    _vb_any=1
    if [ "${#_vb_buf}" -gt 8192 ]; then
        _vb_body=$_vb_body$_vb_buf
        _vb_buf=''
    fi
}

_vigil_backend_body_line() {
    local line=$1 epoch name value kind tag key val tags='' attrs='' res='' sep='' point IFS=' '
    case $line in
        '') return 0 ;;
        *[[:cntrl:]]*) _vb_invalid=$((_vb_invalid + 1)); return 0 ;;
    esac
    set -f
    # shellcheck disable=SC2086
    set -- $line
    set +f
    if [ "$#" -lt 4 ]; then _vb_invalid=$((_vb_invalid + 1)); return 0; fi
    epoch=$1 name=$2 value=$3 kind=$4
    shift 4
    case $kind in gauge | count) ;; *) _vb_invalid=$((_vb_invalid + 1)); return 0 ;; esac
    if ! [[ $epoch =~ $_vigil_backend_epoch ]] || ! [[ $value =~ $_vigil_backend_num ]] || ! [[ $name =~ $_vigil_backend_name ]]; then
        _vb_invalid=$((_vb_invalid + 1))
        return 0
    fi
    # Tags are key=value, keys [A-Za-z0-9_]+ and values non-empty.
    for tag in "$@"; do
        key=${tag%%=*}
        case $tag:$key in
            *=?*:?*) case $key in *[!A-Za-z0-9_]*) _vb_invalid=$((_vb_invalid + 1)); return 0 ;; esac ;;
            *) _vb_invalid=$((_vb_invalid + 1)); return 0 ;;
        esac
    done
    if [ "$_vb_type" = datadog ] && [ $((_vb_now - epoch)) -gt "$VIGIL_DATADOG_MAX_AGE" ]; then
        _vb_old=$((_vb_old + 1))
        return 0
    fi
    for tag in "$@"; do
        key=${tag%%=*}
        val=${tag#*=}
        if [ "$_vb_type" = otel ]; then
            _vigil_backend_quote "$val"
            attrs="$attrs${attrs:+,}{\"key\":\"$key\",\"value\":{\"stringValue\":$_vb_q}}"
        elif [ "$_vb_type" = splunk ]; then
            _vigil_backend_quote "$val"
            if [ "$key" = host ]; then
                res="\"host\":$_vb_q,"
            else
                _vigil_splunk_key "$key"
                tags="$tags,\"$_vb_key\":$_vb_q"
            fi
        elif [ "$key" = host ]; then
            # Datadog's host is a resource, not a tag.
            _vigil_backend_quote "$val"
            res=",\"resources\":[{\"name\":$_vb_q,\"type\":\"host\"}]"
        else
            _vigil_backend_quote "$key:$val"
            tags=$tags${tags:+,}$_vb_q
        fi
    done
    # HEC takes events one after another, not as a list.
    [ -n "$_vb_any" ] && [ "$_vb_type" != splunk ] && sep=,
    if [ "$_vb_type" = splunk ]; then
        _vigil_backend_add "{\"time\":$epoch,$res\"source\":\"vigil\",\"event\":\"metric\",\"fields\":{\"metric_name\":\"$name\",\"_value\":$value,\"metric_type\":\"$kind\"$tags}}"
    elif [ "$_vb_type" = datadog ]; then
        # Series API types: 1 count, 3 gauge.
        [ "$kind" = count ] && kind=1 || kind=3
        _vigil_backend_add "$sep{\"metric\":\"$name\",\"type\":$kind,\"points\":[{\"timestamp\":$epoch,\"value\":$value}]$res,\"tags\":[$tags]}"
    elif [ "$kind" = count ] && [[ $value =~ $_vigil_backend_whole ]]; then
        # A whole count joins its series' running total, sent once the
        # batch is read (vigil_backend_body).
        _vigil_backend_count "$epoch" "$name" "$value" "$@"
    else
        # A gauge, and a count that is not a whole number: a running total
        # of those would not be exact, so it goes as a gauge, as in the file
        # backend.
        point="{\"timeUnixNano\":\"${epoch}000000000\",\"asDouble\":$value,\"attributes\":[$attrs]}"
        _vigil_backend_add "$sep{\"name\":\"$name\",\"gauge\":{\"dataPoints\":[$point]}}"
    fi
    _vb_points=$((_vb_points + 1))
}

# OTLP counts are cumulative sums (15.3): Prometheus, and so every backend
# built on it, refuses delta sums, and an OpenTelemetry Collector answers
# 200 all the same. A series is a name and its tags sorted by key; its
# running total on this backend is kept in _vb_totals between batches.
#
# Adds whole count $3 of name $2 at epoch $1, tags $4..., to this batch's
# series, in the order first seen: _vb_cs the series, _vb_cf and _vb_cl its
# first and last epoch, _vb_cn its sum, _vb_ca its attributes. They are
# plain arrays compared with =: matching a pattern such as *"$series"*
# against one long string of them takes time that grows with the square of
# its length, and a batch of a backlog took minutes (backlog 68).
_vigil_backend_count() {
    local epoch=$1 name=$2 value=$3 key val attrs='' series i j t n
    local -a tags
    shift 3
    # The tags sorted by key, keeping their order otherwise.
    n=0
    for t in "$@"; do tags[$n]=$t; n=$((n + 1)); done
    i=1
    while [ "$i" -lt "$n" ]; do
        t=${tags[$i]}
        j=$((i - 1))
        while [ "$j" -ge 0 ] && [[ ${tags[$j]%%=*} > ${t%%=*} ]]; do
            tags[$((j + 1))]=${tags[$j]}
            j=$((j - 1))
        done
        tags[$((j + 1))]=$t
        i=$((i + 1))
    done
    series=$name
    i=0
    while [ "$i" -lt "$n" ]; do
        t=${tags[$i]}
        series="$series $t"
        key=${t%%=*}
        val=${t#*=}
        _vigil_backend_quote "$val"
        attrs="$attrs${attrs:+,}{\"key\":\"$key\",\"value\":{\"stringValue\":$_vb_q}}"
        i=$((i + 1))
    done
    i=0
    while [ "$i" -lt "${#_vb_cs[@]}" ]; do
        if [ "${_vb_cs[$i]}" = "$series" ]; then
            [ "$epoch" -gt "${_vb_cl[$i]}" ] && _vb_cl[$i]=$epoch
            _vb_cn[$i]=$((_vb_cn[i] + value))
            _vb_ca[$i]=$attrs
            return 0
        fi
        i=$((i + 1))
    done
    _vb_cs[$i]=$series
    _vb_cf[$i]=$epoch
    _vb_cl[$i]=$epoch
    _vb_cn[$i]=$value
    _vb_ca[$i]=$attrs
}

# The running totals after this batch, into _vb_totals_new, and a sum for
# each series counted in it appended to _vb_body. Totals are
# "<series>\t<start ns>\t<total>\t<last ns>" lines: a series starts one
# second before its first count, each point is stamped at the latest count
# it holds and at least a millisecond after the one before (Prometheus
# refuses a time it already has), and a series not counted for 7 days is
# forgotten, so it starts again from zero if it comes back. Kept in plain
# arrays, as the counts are.
_vigil_backend_totals() {
    local nl=$_vigil_backend_nl tab=$_vigil_backend_tab line series start total prev t i j n=0 keep=''
    local cutoff=$(((_vb_now - 604800) * 1000000000))
    local -a ts tstart ttotal tlast
    # The old totals, well-formed lines only and the first for each series.
    while IFS= read -r line; do
        [[ $line =~ $_vigil_backend_total ]] || continue
        series=${line%%"$tab"*}
        j=0
        while [ "$j" -lt "$n" ] && [ "${ts[$j]}" != "$series" ]; do j=$((j + 1)); done
        [ "$j" -lt "$n" ] && continue
        line=${line#*"$tab"}
        ts[$n]=$series
        tstart[$n]=${line%%"$tab"*}
        line=${line#*"$tab"}
        ttotal[$n]=${line%%"$tab"*}
        tlast[$n]=${line#*"$tab"}
        n=$((n + 1))
    done <<EOT
${_vb_totals-}
EOT
    i=0
    while [ "$i" -lt "${#_vb_cs[@]}" ]; do
        series=${_vb_cs[$i]}
        j=0
        while [ "$j" -lt "$n" ] && [ "${ts[$j]}" != "$series" ]; do j=$((j + 1)); done
        if [ "$j" -lt "$n" ]; then
            start=${tstart[$j]} total=${ttotal[$j]} prev=${tlast[$j]}
        else
            start=$(((_vb_cf[i] - 1) * 1000000000)) total=0 prev=0
            ts[$n]=$series
            n=$((n + 1))
        fi
        total=$((total + _vb_cn[i]))
        t=$((_vb_cl[i] * 1000000000))
        [ "$t" -lt $((prev + 1000000)) ] && t=$((prev + 1000000))
        tstart[$j]=$start
        ttotal[$j]=$total
        tlast[$j]=$t
        _vigil_backend_add "${_vb_any:+,}{\"name\":\"${series%% *}\",\"sum\":{\"aggregationTemporality\":2,\"isMonotonic\":true,\"dataPoints\":[{\"startTimeUnixNano\":\"$start\",\"timeUnixNano\":\"$t\",\"asDouble\":$total,\"attributes\":[${_vb_ca[$i]}]}]}}"
        i=$((i + 1))
    done
    # Forget the series not counted for 7 days.
    j=0
    while [ "$j" -lt "$n" ]; do
        [ "${tlast[$j]}" -ge "$cutoff" ] && keep="$keep${keep:+$nl}${ts[$j]}$tab${tstart[$j]}$tab${ttotal[$j]}$tab${tlast[$j]}"
        j=$((j + 1))
    done
    _vb_totals_new=$keep
}

vigil_backend_body() {
    local LC_ALL=C
    local f line
    _vb_type=$1
    _vb_now=$2
    shift 2
    _vb_body=''
    _vb_buf=''
    _vb_any=''
    _vb_points=0
    _vb_invalid=0
    _vb_old=0
    _vb_cs=() _vb_cf=() _vb_cl=() _vb_cn=() _vb_ca=()
    _vb_totals_new=${_vb_totals-}
    for f in "$@"; do
        [ -f "$f" ] || continue
        while IFS= read -r line || [ -n "$line" ]; do
            _vigil_backend_body_line "$line"
        done < "$f"
    done
    [ "$_vb_type" = otel ] && _vigil_backend_totals
    _vb_body=$_vb_body$_vb_buf
    _vb_buf=''
    if [ "$_vb_type" = datadog ]; then
        _vb_body="{\"series\":[$_vb_body]}"
    elif [ "$_vb_type" != splunk ]; then
        _vb_body="{\"resourceMetrics\":[{\"resource\":{\"attributes\":[{\"key\":\"service.name\",\"value\":{\"stringValue\":\"vigil\"}}]},\"scopeMetrics\":[{\"scope\":{\"name\":\"vigil\"},\"metrics\":[$_vb_body]}]}]}"
    fi
    _vb_drops=''
    [ "$_vb_invalid" -gt 0 ] && _vb_drops="invalid $_vb_invalid"
    [ "$_vb_old" -gt 0 ] && _vb_drops="$_vb_drops${_vb_drops:+$_vigil_backend_nl}too_old $_vb_old"
    return 0
}

vigil_backend_send() {
    local root=$1 name=$2 type=$3 endpoint='' key='' keyname=api_key ca='' timeout=10 url host meta=0 rejected i end
    shift 3
    _vb_sent=0
    _vb_why=''
    _vb_drops=''
    vigil_config_section "backend.$name"
    if [ "$VIGIL_CFG_SEC" -ge 0 ]; then
        i=${VIGIL_CFG_SEC_FIRST[$VIGIL_CFG_SEC]}
        end=$((i + VIGIL_CFG_SEC_COUNT[VIGIL_CFG_SEC]))
        while [ "$i" -lt "$end" ]; do
            case ${VIGIL_CFG_KEY[$i]} in
                endpoint) endpoint=${VIGIL_CFG_VALUE[$i]} ;;
                api_key) [ "$type" = splunk ] || key=${VIGIL_CFG_VALUE[$i]} ;;
                token) [ "$type" != splunk ] || key=${VIGIL_CFG_VALUE[$i]} ;;
                ca_file) ca=${VIGIL_CFG_VALUE[$i]} ;;
                timeout) _vigil_wk_secs "${VIGIL_CFG_VALUE[$i]}"; timeout=$_vw_secs ;;
            esac
            i=$((i + 1))
        done
    fi
    case $ca in '' | /*) ;; *) ca=$root/$ca ;; esac
    [ "$type" != splunk ] || keyname=token
    if [ -z "$endpoint" ]; then
        case $type in
            datadog) endpoint=https://api.datadoghq.com ;;
            otel) endpoint=http://localhost:4318/v1/metrics ;;
            splunk)
                _vb_why="the backend needs 'endpoint'"
                return 1
                ;;
        esac
    fi

    # https only; plain http only to a collector on this host, never
    # through a proxy (the request does not leave the machine).
    host=${endpoint#*://}
    host=${host%%/*}
    host=${host%%\?*}
    case $endpoint in
        https://*) ;;
        http://localhost | http://localhost[:/]* | http://127.0.0.1 | http://127.0.0.1[:/]* | 'http://[::1]' | 'http://[::1]'[:/]*) meta=1 ;;
        *)
            _vb_why="endpoint must be https (plain http only to this host)"
            return 1
            ;;
    esac
    case $host in *@*) _vb_why='endpoint must not hold credentials'; return 1 ;; esac
    # Datadog's endpoint is the site; the others' is the full URL, or a bare
    # address that gets the standard path.
    url=${endpoint%/}
    case $type:${url#*://} in
        datadog:*) url=$url/api/v2/series ;;
        otel:*/* | splunk:*/*) ;;
        otel:*) url=$url/v1/metrics ;;
        splunk:*) url=$url/services/collector/event ;;
    esac

    _vigil_backend_now
    vigil_backend_body "$type" "$_vb_now" "$@"
    if [ "$_vb_points" -eq 0 ]; then
        _vb_body=''
        return 0
    fi

    _vh_headers=('Content-Type: application/json')
    if [ -n "$key" ]; then
        if ! vigil_secret_resolve "$root" "$key"; then
            _vb_why="$keyname $key: $VIGIL_SECRET_WHY"
            _vb_body=''
            return 1
        fi
        case $VIGIL_SECRET_VALUE in
            *[[:cntrl:]]*)
                VIGIL_SECRET_VALUE=''
                _vb_why="$keyname $key: contains a control character"
                _vb_body=''
                return 1
                ;;
        esac
        case $type in
            datadog) _vh_headers[1]="DD-API-KEY: $VIGIL_SECRET_VALUE" ;;
            otel) _vh_headers[1]="Authorization: Bearer $VIGIL_SECRET_VALUE" ;;
            splunk) _vh_headers[1]="Authorization: Splunk $VIGIL_SECRET_VALUE" ;;
        esac
        VIGIL_SECRET_VALUE=''
    elif [ "$type" != otel ]; then
        _vb_why="the backend needs '$keyname'"
        _vb_body=''
        return 1
    fi

    _vh_body=$_vb_body
    _vb_body=''
    _vigil_http_send "$timeout" POST "$url" "$ca" "$meta"
    i=$?
    _vh_headers=()
    _vh_body=''
    if [ "$i" -ne 0 ]; then
        case $_vh_fail in
            nocurl) _vb_why='curl is not installed' ;;
            cafile) _vb_why="cannot read ca_file $ca" ;;
            resolve) _vb_why="cannot resolve $host" ;;
            connect) _vb_why="cannot connect to $host" ;;
            timeout) _vb_why="no answer from $host within ${timeout}s" ;;
            untrusted) _vb_why="the certificate of $host is not trusted" ;;
            tls) _vb_why="no secure connection to $host" ;;
            *) _vb_why="the request to $host failed" ;;
        esac
        return 1
    fi
    case $_vh_status in
        2??)
            # OTLP's partial success: the points it refused will never be
            # accepted, so they are dropped, not retried.
            rejected=0
            if [ "$type" = otel ] && [[ $_vh_resp =~ $_vigil_backend_rejected ]]; then
                rejected=${BASH_REMATCH[1]}
                if [ "${#rejected}" -gt 9 ]; then rejected=$_vb_points; else rejected=$((10#$rejected)); fi
            fi
            [ "$rejected" -gt "$_vb_points" ] && rejected=$_vb_points
            _vb_sent=$((_vb_points - rejected))
            [ "$rejected" -gt 0 ] && _vb_drops="$_vb_drops${_vb_drops:+$_vigil_backend_nl}rejected $rejected"
            ;;
        400 | 413)
            # Malformed or too large: sending it again cannot succeed.
            _vb_drops="$_vb_drops${_vb_drops:+$_vigil_backend_nl}rejected $_vb_points"
            ;;
        401 | 403) _vb_why="permission denied (HTTP $_vh_status)" ;;
        *) _vb_why="HTTP $_vh_status from $host" ;;
    esac
    _vh_resp=''
    [ -z "$_vb_why" ]
}

# vigil_webhook_send <root> <name> <state file> <event file>...
# The webhook backend (15.3): a JSON POST when a job's run ends differently
# from its last one. The run's outcome is the line straight after
# "<m>.runs", where the supervisor reads it too (11.3); in a run's own file
# only the first, since the job's own lines follow it. The first run seen for
# a job is posted only when it did not succeed. Each job's last outcome is
# kept in the state file, saved after each post, so a batch sent again never
# posts the same change twice. Sets _vb_sent, _vb_drops and, on failure,
# _vb_why; returns 1 when the batch is to be tried again.
# With _vb_feed set (by vigil_feed_send), it is the feed backend instead:
# each change is written down rather than posted, and the feed written
# once, from all of them, before the outcomes are kept.
vigil_webhook_send() {
    local root=$1 name=$2 sfile=$3 url='' hname='' hvalue='' ca='' timeout=10 i end f stem run line next m kind outcome
    local job host inst code epoch prev prevline t k v text body time state='' resolved=0 wurl='' whost='' wmeta=0
    shift 3
    _vb_sent=0
    _vb_why=''
    _vb_drops=''
    vigil_config_section "backend.$name"
    if [ "$VIGIL_CFG_SEC" -ge 0 ]; then
        i=${VIGIL_CFG_SEC_FIRST[$VIGIL_CFG_SEC]}
        end=$((i + VIGIL_CFG_SEC_COUNT[VIGIL_CFG_SEC]))
        while [ "$i" -lt "$end" ]; do
            case ${VIGIL_CFG_KEY[$i]} in
                endpoint) url=${VIGIL_CFG_VALUE[$i]} ;;
                header_name) hname=${VIGIL_CFG_VALUE[$i]} ;;
                header_value) hvalue=${VIGIL_CFG_VALUE[$i]} ;;
                ca_file) ca=${VIGIL_CFG_VALUE[$i]} ;;
                timeout) _vigil_wk_secs "${VIGIL_CFG_VALUE[$i]}"; timeout=$_vw_secs ;;
            esac
            i=$((i + 1))
        done
    fi
    case $ca in '' | /*) ;; *) ca=$root/$ca ;; esac
    # Each job's last outcome: "<job> <outcome>" lines.
    if [ -f "$sfile" ]; then
        while IFS= read -r line || [ -n "$line" ]; do
            [[ $line =~ ^[a-z0-9_]+\ [a-z_]+$ ]] && state=$state$line$_vigil_backend_nl
        done < "$sfile"
    fi
    for f in "$@"; do
        [ -f "$f" ] || continue
        stem=${f##*/}
        stem=${stem%.events}
        run=''
        if [[ $stem =~ ^[0-9]+-([a-z0-9_]+)-(.+)$ ]]; then
            case ${BASH_REMATCH[1]} in vigil_*) ;; *) run=${BASH_REMATCH[2]} ;; esac
        fi
        prevline=''
        while IFS= read -r line || [ -n "$line" ]; do
            next=$prevline
            prevline=$line
            # The pair: "<m>.runs ... count" then the outcome of <m>.
            set -f
            set -- $next
            set +f
            [ "$#" -ge 4 ] && [ "$4" = count ] || continue
            case $2 in *.runs) m=${2%.runs} ;; *) continue ;; esac
            set -f
            set -- $line
            set +f
            [ "$#" -ge 4 ] || continue
            case $2 in "$m".*) kind=${2#"$m".} ;; *) continue ;; esac
            case $kind in
                succeeded) outcome=succeeded ;;
                warnings) outcome=warning ;;
                failures) outcome=failed ;;
                timeouts) outcome=timed_out ;;
                crashes) outcome=crashed ;;
                *) continue ;;
            esac
            epoch=$1
            shift 4
            job='' host='' inst='' code=''
            for t in "$@"; do
                k=${t%%=*}
                v=${t#*=}
                case $k in job) job=$v ;; host) host=$v ;; instance) inst=$v ;; exit_code) code=$v ;; esac
            done
            if [ -n "$job" ]; then
                if ! _vigil_webhook_change; then
                    _vigil_webhook_save
                    return 1
                fi
            fi
            [ -n "$run" ] && break
        done < "$f"
    done
    # A feed's file is written before the outcomes are kept: if it cannot be,
    # the batch is read again later, and its entries' ids keep them single.
    if [ -n "${_vb_feed-}" ]; then
        _vigil_feed_write || return 1
        vigil_fault feed.after_write
    fi
    _vigil_webhook_save
    return 0
}

# One run's outcome, from vigil_webhook_send's variables: posted when it
# differs from the job's last one. Returns 1 when the post failed.
_vigil_webhook_change() {
    prev=''
    while IFS=' ' read -r k v; do
        [ "$k" = "$job" ] && prev=$v
    done <<EOF
$state
EOF
    [ "$prev" = "$outcome" ] && return 0
    if [ -z "$prev" ] && [ "$outcome" = succeeded ]; then
        _vigil_webhook_set
        return 0
    fi
    # A feed (vigil_feed_send) writes the change down instead of posting it.
    if [ -n "${_vb_feed-}" ]; then
        _vigil_feed_add
        _vigil_webhook_set
        return 0
    fi
    if [ "$resolved" = 0 ]; then
        # Resolved once, and only when there is something to post.
        _vigil_webhook_target || return 1
        resolved=1
    fi
    _vigil_sched_format "$epoch" utc
    time=$_vs_text
    text="vigil: $job on $host is now $outcome"
    [ -n "$code" ] && text="$text (exit code $code)"
    [ -n "$prev" ] && text="$text, was $prev"
    _vigil_json_quote "$text"; body="{\"text\":$_vh_enc,\"content\":$_vh_enc,\"vigil\":{"
    _vigil_json_quote "$inst"; body="$body\"instance\":$_vh_enc,"
    _vigil_json_quote "$host"; body="$body\"host\":$_vh_enc,"
    _vigil_json_quote "$job"; body="$body\"job\":$_vh_enc,"
    _vigil_json_quote "$outcome"; body="$body\"outcome\":$_vh_enc,"
    _vigil_json_quote "$prev"; body="$body\"previous\":$_vh_enc,"
    _vigil_json_quote "$code"; body="$body\"exit_code\":$_vh_enc,"
    _vigil_json_quote "$run"; body="$body\"run_id\":$_vh_enc,"
    _vigil_json_quote "$time"; body="$body\"time\":$_vh_enc}}"
    _vh_body=$body
    _vigil_http_send "$timeout" POST "$wurl" "$ca" "$wmeta"
    i=$?
    _vh_body=''
    if [ "$i" -ne 0 ]; then
        case $_vh_fail in
            nocurl) _vb_why='curl is not installed' ;;
            cafile) _vb_why="cannot read ca_file $ca" ;;
            resolve) _vb_why="cannot resolve $whost" ;;
            connect) _vb_why="cannot connect to $whost" ;;
            timeout) _vb_why="no answer from $whost within ${timeout}s" ;;
            untrusted) _vb_why="the certificate of $whost is not trusted" ;;
            tls) _vb_why="no secure connection to $whost" ;;
            *) _vb_why="the request to $whost failed" ;;
        esac
        return 1
    fi
    case $_vh_status in
        2??) _vb_sent=$((_vb_sent + 1)) ;;
        # Malformed or too large: sending it again cannot succeed.
        400 | 413) _vb_drops="$_vb_drops${_vb_drops:+$_vigil_backend_nl}rejected 1" ;;
        401 | 403) _vb_why="permission denied (HTTP $_vh_status)"; return 1 ;;
        *) _vb_why="HTTP $_vh_status from $whost"; return 1 ;;
    esac
    _vh_resp=''
    _vigil_webhook_set
    _vigil_webhook_save
}

# The job's last outcome is now $outcome, in $state.
_vigil_webhook_set() {
    local rest='' k v
    while IFS=' ' read -r k v; do
        [ -n "$k" ] && [ "$k" != "$job" ] && rest="$rest$k $v$_vigil_backend_nl"
    done <<EOF
$state
EOF
    state="$rest$job $outcome$_vigil_backend_nl"
}

# Writes $state to the state file, atomically.
_vigil_webhook_save() {
    mkdir -p "${sfile%/*}" && printf '%s' "$state" > "$sfile.tmp.$$" && mv -f "$sfile.tmp.$$" "$sfile"
}

# The webhook's URL and headers (15.3), into wurl, whost, wmeta and
# _vh_headers: url is an https URL, plain http to this host, or a reference
# to one (env:, secret:, store:), since a chat tool's webhook URL carries its
# secret; it is never shown. Returns 1 with _vb_why set.
_vigil_webhook_target() {
    wurl=$url
    if [ -z "$wurl" ]; then
        _vb_why="the backend needs 'endpoint'"
        return 1
    fi
    case $wurl in
        http://* | https://*) ;;
        *)
            if ! vigil_secret_resolve "$root" "$wurl"; then
                _vb_why="endpoint $url: $VIGIL_SECRET_WHY"
                return 1
            fi
            wurl=$VIGIL_SECRET_VALUE
            VIGIL_SECRET_VALUE=''
            case $wurl in *[[:cntrl:]]*) _vb_why="endpoint $url: contains a control character"; wurl=''; return 1 ;; esac
            ;;
    esac
    whost=${wurl#*://}
    whost=${whost%%/*}
    whost=${whost%%\?*}
    wmeta=0
    case $wurl in
        https://*) ;;
        http://localhost | http://localhost[:/]* | http://127.0.0.1 | http://127.0.0.1[:/]* | 'http://[::1]' | 'http://[::1]'[:/]*) wmeta=1 ;;
        *) _vb_why='endpoint must be https (plain http only to this host)'; return 1 ;;
    esac
    case $whost in *@*) _vb_why='endpoint must not hold credentials'; return 1 ;; esac
    _vh_headers=('Content-Type: application/json')
    if [ -n "$hname" ]; then
        if ! vigil_secret_resolve "$root" "$hvalue"; then
            _vb_why="header_value $hvalue: $VIGIL_SECRET_WHY"
            return 1
        fi
        case $VIGIL_SECRET_VALUE in
            *[[:cntrl:]]*) VIGIL_SECRET_VALUE=''; _vb_why="header_value $hvalue: contains a control character"; return 1 ;;
        esac
        _vh_headers[1]="$hname: $VIGIL_SECRET_VALUE"
        VIGIL_SECRET_VALUE=''
    fi
}

# vigil_feed_send <root> <name> <state dir> <event file>...
# The feed backend (15.3): the webhook's changes, by the same rules, written
# as an Atom feed (RFC 4287) at 'path' (default feed/<name>.atom) rather
# than posted. Atom is the one feed format written: RSS readers open it too.
# RSS 2.0 is not written. The newest 'entries' (default 50) are kept, newest
# first, in <state dir>/backends/<name>.feed, and the file is written from
# them, both atomically. An entry's id comes from the run and its outcome, so a batch
# read again replaces its entries instead of adding them twice. Sets what
# vigil_webhook_send sets.
vigil_feed_send() {
    local root=$1 name=$2 sdir=$3 rc
    shift 3
    _vb_feed=1
    _vb_feed_new=''
    _vb_feed_sdir=$sdir
    vigil_webhook_send "$root" "$name" "$sdir/backends/$name.jobs" "$@"
    rc=$?
    _vb_feed=''
    _vb_feed_new=''
    return "$rc"
}

# A UUID (RFC 9562 version 8, the variant for an application's own scheme)
# from $1: four FNV-1a hashes of its bytes, into _vb_uuid. The same text
# always gives the same id, on either twin.
_vigil_feed_uuid() {
    local LC_ALL=C s=$1 n h i c hex v
    hex=''
    for n in 1 2 3 4; do
        h=2166136261
        s="$n:$1"
        for ((i = 0; i < ${#s}; i++)); do
            printf -v c '%d' "'${s:i:1}"
            h=$((((h ^ (c & 255)) * 16777619) & 0xFFFFFFFF))
        done
        printf -v c '%08x' "$h"
        hex=$hex$c
    done
    printf -v v '%x' $(((0x${hex:16:1} & 3) | 8))
    _vb_uuid="${hex:0:8}-${hex:8:4}-8${hex:13:3}-$v${hex:17:3}-${hex:20:12}"
}

# One change, from vigil_webhook_send's variables, added to _vb_feed_new as a
# line of tab-separated fields: id, epoch, time, job, host, instance,
# outcome, previous, exit code, run id, title.
_vigil_feed_add() {
    local t
    _vigil_sched_format "$epoch" utc
    t="$job on $host is now $outcome"
    [ -n "$code" ] && t="$t (exit code $code)"
    [ -n "$prev" ] && t="$t, was $prev"
    _vigil_feed_uuid "$inst $host $job $run $epoch $outcome"
    # Newest first: a later change in the same second then stays ahead.
    _vb_feed_new="$_vb_uuid	$epoch	$_vs_text	$job	$host	$inst	$outcome	$prev	$code	$run	$t$_vigil_backend_nl$_vb_feed_new"
}

# Merges _vb_feed_new into the kept entries and writes the feed, from
# vigil_webhook_send's variables. Nothing is written when nothing changed and
# the feed is there already. Returns 1 with _vb_why set.
_vigil_feed_write() {
    local path="feed/$name.atom" keep=50 kfile="$_vb_feed_sdir/backends/$name.feed" i end finst fhost now
    vigil_config_section "backend.$name"
    if [ "$VIGIL_CFG_SEC" -ge 0 ]; then
        i=${VIGIL_CFG_SEC_FIRST[$VIGIL_CFG_SEC]}
        end=$((i + VIGIL_CFG_SEC_COUNT[VIGIL_CFG_SEC]))
        while [ "$i" -lt "$end" ]; do
            case ${VIGIL_CFG_KEY[$i]} in
                path) path=${VIGIL_CFG_VALUE[$i]} ;;
                entries) keep=${VIGIL_CFG_VALUE[$i]} ;;
            esac
            i=$((i + 1))
        done
    fi
    case $keep in '' | *[!0-9]*) keep=50 ;; esac
    keep=$((10#$keep))
    [ "$keep" -ge 1 ] || keep=1
    [ "$keep" -le 1000 ] || keep=1000
    case $path in /*) ;; *) path=$root/$path ;; esac
    [ -z "$_vb_feed_new" ] && [ -f "$path" ] && return 0
    _vigil_wk_get vigil instance vigil
    finst=$_vw_value
    fhost=${_vw_host:-$(hostname 2> /dev/null)}
    now=$(date -u '+%Y-%m-%dT%H:%M:%SZ')
    _vigil_feed_uuid "feed $finst $fhost $name"
    if ! mkdir -p "${kfile%/*}" "${path%/*}"; then
        _vb_why="cannot write $path"
        return 1
    fi
    # The new entries first, so a line read again replaces the one kept; then
    # newest first, at most keep. Only well-formed lines are kept.
    {
        printf '%s' "$_vb_feed_new"
        [ -f "$kfile" ] && cat "$kfile"
    } | awk -F '\t' 'NF == 11 && $2 ~ /^[0-9]+$/' | sort -t "$(printf '\t')" -k2,2nr -s |
        awk -F '\t' -v keep="$keep" '!seen[$1]++ { if (++n <= keep) print }' > "$kfile.tmp.$$" &&
        awk -F '\t' -v fid="$_vb_uuid" -v inst="$finst" -v host="$fhost" -v now="$now" -v nm="$name" '
        function esc(s) {
            gsub(/&/, "\\&amp;", s); gsub(/</, "\\&lt;", s); gsub(/>/, "\\&gt;", s); gsub(/"/, "\\&quot;", s)
            return s
        }
        NR == 1 { now = $3 }
        { e[NR] = $0 }
        END {
            print "<?xml version=\"1.0\" encoding=\"utf-8\"?>"
            print "<feed xmlns=\"http://www.w3.org/2005/Atom\">"
            print "  <id>urn:uuid:" fid "</id>"
            print "  <title>Vigil: " esc(inst) " on " esc(host) "</title>"
            print "  <subtitle>When a job&apos;s run ends differently from its last one (" esc(nm) ")</subtitle>"
            print "  <updated>" now "</updated>"
            print "  <author><name>Vigil</name></author>"
            print "  <generator uri=\"https://github.com/godspeedhq/vigil\">Vigil</generator>"
            for (i = 1; i <= NR; i++) {
                split(e[i], f, "\t")
                print "  <entry>"
                print "    <id>urn:uuid:" f[1] "</id>"
                print "    <title>" esc(f[11]) "</title>"
                print "    <updated>" f[3] "</updated>"
                print "    <category term=\"" esc(f[7]) "\"/>"
                # The details as HTML, each on a line, since readers run the
                # lines of plain text together; one that is empty is left out.
                # The HTML is escaped once more as the text of the element.
                c = "job: " esc(f[4]) "<br>\nhost: " esc(f[5]) "<br>\ninstance: " esc(f[6]) "<br>\noutcome: " esc(f[7])
                if (f[8] != "") c = c "<br>\nprevious: " esc(f[8])
                if (f[9] != "") c = c "<br>\nexit code: " esc(f[9])
                if (f[10] != "") c = c "<br>\nrun id: " esc(f[10])
                print "    <content type=\"html\">" esc(c "<br>\ntime: " f[3]) "</content>"
                print "  </entry>"
            }
            print "</feed>"
        }' "$kfile.tmp.$$" > "$path.tmp.$$" &&
        mv -f "$kfile.tmp.$$" "$kfile" && mv -f "$path.tmp.$$" "$path" && return 0
    rm -f "$kfile.tmp.$$" "$path.tmp.$$"
    _vb_why="cannot write $path"
    return 1
}
