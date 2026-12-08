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
# Vigil worker - bash 3.2 compatible.
#
# Runs one job once, end to end (SPECIFICATION.md 4.3): claims its launch
# record, records its state, runs the job through its runner, captures its
# output to the job log, classifies the outcome, writes the run's events to
# the spool, writes the final state and releases its run token.
#
#   vigil_launch <root> <job id>
#     Writes a launch record for a new run, as the supervisor does before it
#     starts a worker, then looks for another run of the job (8). Sets
#     VIGIL_RUN_ID. Returns 4 when it could not be made, and 5 when another
#     launcher's record or a token was there: its own record is removed.
#   vigil_worker <root> <job id> <run id> [<state dir>]
#     Returns the outcome as an exit code: 0 succeeded, 1 warning, 2 failed,
#     3 unknown, and 4 when the launch was abandoned or the configuration
#     could not be read (the job did not run).
#
# Linux and macOS only; Worker.ps1 is the Windows worker. The run token is
# held on file descriptor 9 for the worker's whole life (11.2).
#
# Requires config.sh, validate.sh, effective.sh, command.sh, outcome.sh,
# metrics.sh, events.sh, secrets.sh and fetch.sh.
#
# Core: the launch and its claim, giving way to another launcher (8), are
# modelled in verification/vigil-lean/Vigil/Launch.lean. A change to them is
# checked against the model by hand; a change to what they promise changes the
# model in the same pull request (CONTRIBUTING.md, "The core").

# Single-line, at most 500 characters (12.2). Result in _vw_value.
_vigil_wk_clean() {
    local v=$1
    v=${v//$'\r'/ }
    v=${v//$'\n'/ }
    _vw_value=${v:0:500}
}

# Atomically writes the [state] file $1 from "key value" pairs in
# _vw_state[i] (12.3): a temporary file in the same directory, then rename.
# Returns 1, and leaves what was there, when it cannot be written whole: a
# write that failed (a full disk) is never published over good state (V-05).
# Each printf is tested: the group's own status is only its last command's.
_vigil_wk_write_state() {
    local path=$1 tmp="$1.tmp.$$" i pair ok=1
    vigil_write_refused "$path" && ok=0
    [ "$ok" = 0 ] || {
        printf '[state]\n' || ok=0
        i=0
        while [ "$i" -lt "${#_vw_state[@]}" ]; do
            pair=${_vw_state[$i]}
            _vigil_wk_clean "${pair#* }"
            printf '%-16s = %s\n' "${pair%% *}" "$_vw_value" || ok=0
            i=$((i + 1))
        done
    } > "$tmp" || ok=0
    if [ "$ok" = 0 ]; then
        rm -f "$tmp"
        printf 'vigil: cannot write %s: what was there is kept\n' "$path" >&2
        return 1
    fi
    vigil_fault state.after_temp
    mv -f "$tmp" "$path"
}

# Writes $2 to file $1 whole (12.3): a temporary file in the same directory,
# then rename. Returns 1, and leaves what was there, when it cannot be
# written (a full disk): nothing half-written is published, and the caller
# decides what a write that failed means (21). Everything that was written
# as a group of printfs is written through here: a group's own status is
# only its last command's, so one that failed whole could still be
# published (V-05, backlog 82).
_vigil_wk_put() {
    local tmp="$1.tmp.$$"
    if vigil_write_refused "$1" || ! { printf '%s' "$2" > "$tmp"; } 2> /dev/null || ! mv -f "$tmp" "$1" 2> /dev/null; then
        rm -f "$tmp" 2> /dev/null
        return 1
    fi
    return 0
}

# The file for events of Vigil's own (4.5), into _vw_own: $3 says whose
# (vigil_supervisor, vigil_fetch, vigil_logs, vigil_sender), $2 is the
# second they are of, $1 the spool's incoming directory. Such a file is
# never written over. A supervisor that stops and one that starts can tick
# in the same second, and each can start a fetcher in it; the first one's
# file may still be there, with counts and with the zeros that lower a
# gauge, which are sent once. The name is then the first second after it
# that is free. A name is taken wherever a file of it is in the spool: in
# incoming/, or further on, in fanout/ or a backend's queue, where a sender
# puts a file under the name it had and would put the next one over it.
# They are looked at in the order a file moves, so one that moves meanwhile
# is still seen. One process writes a given name at a time, the supervisor
# under its lock and a worker under its token, so a name found free stays
# free until it is written (backlog 84). The second the file is named by is
# left in _vw_own_epoch.
_vigil_wk_own() {
    local e=$2 spool=${1%/*} d taken
    while :; do
        taken=''
        if [ -e "$1/$e-$3.events" ] || [ -e "$spool/fanout/$e-$3.events" ]; then
            taken=1
        else
            for d in "$spool"/backends/*/; do
                if [ -e "$d$e-$3.events" ]; then
                    taken=1
                    break
                fi
            done
        fi
        [ -n "$taken" ] || break
        e=$((e + 1))
    done
    _vw_own="$1/$e-$3.events"
    _vw_own_epoch=$e
}

# The events of a file of Vigil's own carry the second the file is named
# by (4.5). Where that is not the second they were made in ($2), those in
# file $1, written and not yet put in place, are given it: every other
# file in the spool is named by the second of its events, and so is this
# one. Two files of one kind then never say two things of one second. They
# did: a store that keeps one value for a series at one time kept the
# first, and what the later tick said of that second, a zero that lowers a
# gauge for one, was lost there (backlog 85).
_vigil_wk_own_stamp() {
    [ "$_vw_own_epoch" = "$2" ] && return 0
    if sed "s/^$2 /$_vw_own_epoch /" "$1" > "$1.s" && mv -f "$1.s" "$1"; then return 0; fi
    # Not written (a full disk): nothing of it is left, and the file
    # is not put in place by the caller.
    rm -f "$1.s"
    return 1
}

# Whether run $3 of job $2 is not concluded yet, in state directory $1: its
# token is there (its worker has not finished, or it died and the supervisor
# has not concluded the run), or its job's state still says running under
# its run id (its worker finished and could not write how, 4.3). Until it is
# concluded its events file may be the only record of how it ended (11.3):
# neither the sender nor the supervisor takes it. The token alone was not
# enough: a worker lets go of it whether or not its final state was written
# (backlog 82).
vigil_run_unconcluded() {
    local line rid='' status=''
    [ -e "$1/locks/$2.$3.token" ] && return 0
    [ -r "$1/jobs/$2.state" ] || return 1
    {
        while IFS= read -r line || [ -n "$line" ]; do
            line=${line%$'\r'}
            case $line in
                'run_id '*) rid=${line#*= } ;;
                'status '*) status=${line#*= } ;;
            esac
        done < "$1/jobs/$2.state"
    } 2> /dev/null
    [ "$status" = running ] && [ "$rid" = "$3" ]
}

# Whether run $3 of job $2 is the only one of the job with a launch record
# or a token in state directory $1 (8). Every launcher, the supervisor and
# vigil run alike, writes its own launch record first and then looks: of
# two launchers the second to write always sees the first, so two runs are
# never started beside each other. One that sees another gives way; when
# both look at the same moment, both do. Launch records are looked for
# before tokens: a worker claims by renaming one to the other, so a record
# that is not in the first list is in the second. A name that was listed
# counts whether or not it is still there: one that has gone since is a run
# that ended or a launcher that gave way, and giving way to it costs a run
# that was not needed, never a second one. With $4 set, the token of run $4
# does not count: an uncertain run, beside which this one is started on
# purpose (on_uncertain = replace, 11.4). Every other token does: one that
# vigil run claimed since the tick looked is a run (before 1.5.18, every
# token was passed over then).
vigil_launch_alone() {
    local f
    for f in "$1/locks/$2".*.launch "$1/locks/$2".*.token; do
        # A pattern nothing matched stays as it was written.
        case $f in *'*'*) continue ;; esac
        case ${f##*/} in "$2.$3.launch" | "$2.$3.token") continue ;; esac
        if [ -n "${4-}" ] && [ "${f##*/}" = "$2.$4.token" ]; then continue; fi
        return 1
    done
    return 0
}

# Waits while timed-out job $1's process group has a member, until grace $3
# has passed since the TERM recorded in timeout marker $2, then sends the
# group KILL (11.6).
_vigil_wk_group_end() {
    local term='' line
    while IFS= read -r line || [ -n "$line" ]; do
        case $line in 'term_epoch = '*) term=${line#*= } ;; esac
    done < "$2"
    _vigil_wk_secs "$3"
    _vigil_wk_now
    case $term in '' | *[!0-9]*) term=$_vw_epoch ;; esac
    while kill -0 -- "-$1" 2>/dev/null; do
        if [ $((_vw_epoch - term)) -ge "$_vw_secs" ]; then
            kill -KILL -- "-$1" 2>/dev/null
            return 0
        fi
        sleep 1
        _vigil_wk_now
    done
}

_vigil_wk_set() {
    local i=0
    while [ "$i" -lt "${#_vw_state[@]}" ]; do
        if [ "${_vw_state[$i]%% *}" = "$1" ]; then
            _vw_state[$i]="$1 $2"
            return
        fi
        i=$((i + 1))
    done
    _vw_state[${#_vw_state[@]}]="$1 $2"
}

# Seconds in a validated duration (30s, 5m, 2h, 7d). Result in _vw_secs.
_vigil_wk_secs() {
    local n=${1%?}
    n=$((10#$n))
    case $1 in
        *s) _vw_secs=$n ;;
        *m) _vw_secs=$((n * 60)) ;;
        *h) _vw_secs=$((n * 3600)) ;;
        *d) _vw_secs=$((n * 86400)) ;;
    esac
}

# The CPU this process and the children it has waited for have used, in
# seconds with two decimals, in _vw_cpu (12.2, cpu_seconds): bash's own
# times, which reads the kernel's figures (getrusage) on Linux and macOS.
# Each field is like 1m2.345s, with a comma for a decimal point in some
# locales. Read through a file: in a $(...) subshell, times would report
# the subshell's own. $1 is a file the worker may write and delete.
_vigil_wk_cpu() {
    local t='' ms=0 m s f
    times > "$1" 2>/dev/null && t=$(cat "$1")
    rm -f "$1"
    for f in $t; do
        f=${f%s}
        m=${f%%m*}
        s=${f#*m}
        s=${s/,/.}
        case $s in *.*) ;; *) s="$s.000" ;; esac
        f=${s#*.}000
        s=${s%%.*}
        ms=$((ms + 10#$m * 60000 + 10#$s * 1000 + 10#${f:0:3}))
    done
    ms=$((ms + 5))
    _vw_cpu="$((ms / 1000)).$(printf '%02d' $(((ms % 1000) / 10)))"
}

# The current time as "<epoch> <ISO 8601 UTC>", read once so both agree.
_vigil_wk_now() {
    set -- $(date -u '+%s %Y-%m-%dT%H:%M:%SZ')
    _vw_epoch=$1
    _vw_iso=$2
}

# This system's boot id (11.1). Result in _vw_boot.
_vigil_wk_boot_id() {
    local s
    _vw_boot=''
    if [ -r /proc/sys/kernel/random/boot_id ]; then
        read -r _vw_boot < /proc/sys/kernel/random/boot_id
    else
        # macOS: "{ sec = 1793300000, usec = 12345 } ..."
        s=$(sysctl -n kern.boottime 2>/dev/null)
        s=${s#*sec = }
        s=${s%%,*}
        case $s in *[!0-9]* | '') ;; *) _vw_boot="boot-$s" ;; esac
    fi
}

# Start time of process $1 as epoch seconds, where the platform gives it
# cheaply (Linux); empty elsewhere (12.2). Result in _vw_start.
_vigil_wk_start_time() {
    local stat ticks btime hz line
    _vw_start=''
    [ -r "/proc/$1/stat" ] || return 0
    read -r stat < "/proc/$1/stat" || return 0
    # Fields after the command name, which is in parentheses and may hold spaces.
    stat=${stat##*) }
    set -f
    # shellcheck disable=SC2086
    set -- $stat
    set +f
    ticks=${20}
    btime=''
    while read -r line; do
        case $line in btime\ *) btime=${line#btime } ;; esac
    done < /proc/stat
    hz=$(getconf CLK_TCK 2>/dev/null)
    if [ -n "$btime" ] && [ -n "$hz" ] && [ "$hz" -gt 0 ]; then
        _vw_start=$((btime + ticks / hz))
    fi
}

# Host name, short and lower case, and os (14.6). Sets _vw_host, _vw_os.
_vigil_wk_host() {
    _vw_host=$(uname -n)
    _vw_host=${_vw_host%%.*}
    _vw_host=$(printf '%s' "$_vw_host" | tr ABCDEFGHIJKLMNOPQRSTUVWXYZ abcdefghijklmnopqrstuvwxyz)
    case $(uname -s) in
        Darwin) _vw_os=macos ;;
        *) _vw_os=linux ;;
    esac
}

# Whether the parsed configuration enables any [backend.*] (4.5): without
# one, nothing would receive events, so none are sent.
vigil_backend_enabled() {
    local s=0 name
    while [ "$s" -lt "${#VIGIL_CFG_SEC_NAME[@]}" ]; do
        name=${VIGIL_CFG_SEC_NAME[$s]}
        s=$((s + 1))
        case $name in backend.*) ;; *) continue ;; esac
        _vigil_wk_get "$name" enabled true
        [ "$_vw_value" = false ] || return 0
    done
    return 1
}

# The first value of key $2 in section $1, or $3. Result in _vw_value.
_vigil_wk_get() {
    local i end
    _vw_value=$3
    vigil_config_section "$1"
    [ "$VIGIL_CFG_SEC" -ge 0 ] || return 0
    i=${VIGIL_CFG_SEC_FIRST[$VIGIL_CFG_SEC]}
    end=$((i + VIGIL_CFG_SEC_COUNT[VIGIL_CFG_SEC]))
    while [ "$i" -lt "$end" ]; do
        if [ "${VIGIL_CFG_KEY[$i]}" = "$2" ]; then
            _vw_value=${VIGIL_CFG_VALUE[$i]}
            return 0
        fi
        i=$((i + 1))
    done
}

# A directory setting resolved against the install root. Result in _vw_dir.
_vigil_wk_dir() {
    _vigil_wk_get "$1" "$2" "$3"
    case $_vw_value in
        /*) _vw_dir=$_vw_value ;;
        *) _vw_dir="$_vw_root/$_vw_value" ;;
    esac
}

# The log file of day $2 in directory $1 to write to, in _vw_logfile: the
# last one, or the next in sequence once it has reached [log] max_file_mb
# (13.1). Log files are never truncated or renamed.
_vigil_wk_logfile() {
    local n=0 max
    _vigil_wk_get log max_file_mb 50
    # 10#: a leading zero is not octal (V-03).
    max=$((10#$_vw_value * 1048576))
    _vw_logfile="$1/$2.log"
    while [ -f "$1/$2.$((n + 1)).log" ]; do
        n=$((n + 1))
        _vw_logfile="$1/$2.$n.log"
    done
    if [ -f "$_vw_logfile" ] && [ "$(wc -c < "$_vw_logfile")" -ge "$max" ]; then
        _vw_logfile="$1/$2.$((n + 1)).log"
    fi
}

# Appends lines to the job's daily log. Each argument is one line.
_vigil_wk_log() {
    local line
    for line in "$@"; do
        printf '%s %s\n' "$_vw_iso" "$line"
    done >> "$_vw_log" 2>/dev/null
}

# Whether the job's state file names a run other than $1: a later run of
# the job has taken it. One that is missing or cannot be read names none,
# and this run's final state repairs it (11.3).
_vigil_wk_state_taken() {
    local line rid=''
    [ -r "$_vw_statedir/jobs/$_vw_job.state" ] || return 1
    { while IFS= read -r line || [ -n "$line" ]; do
          line=${line%$'\r'}
          case $line in 'run_id '*) rid=${line#*= } ;; esac
      done < "$_vw_statedir/jobs/$_vw_job.state"; } 2> /dev/null
    [ -n "$rid" ] && [ "$rid" != "$1" ]
}

# Whether configuration $1, which a launch record names, can be used as it
# is. A stored copy of a fetched configuration (state/configs/<its
# SHA-256>.config, 16.5) is checked against its name, as the supervisor
# checked it when it loaded it: it may have been damaged since. Any other
# file has no name to be checked against.
_vigil_wk_stored() {
    local sha
    case $1 in */configs/*.config) ;; *) return 0 ;; esac
    sha=${1##*/}
    sha=${sha%.config}
    case $sha in *[!0-9a-f]*) return 0 ;; esac
    [ ${#sha} -eq 64 ] || return 0
    _vigil_fetch_stored "$1" "$sha"
}

# Loads and validates the configuration and resolves the directories.
# Returns 1, with a message in _vw_error, when the job cannot be run.
# A run uses the configuration its launch record names (4.3): the last
# valid local one (state/config.valid, 16.3), or with sources the active one
# and its cached scripts (16.5), whatever is saved or activated meanwhile.
# A launch without one (vigil run, or an older supervisor) gets the
# local file, or with sources the active one. The fetcher always works from
# the local file.
_vigil_wk_config() {
    local i line cfg='' src parsed=1 fetch=0
    _vw_error=''
    _vw_config=''
    _vw_script=''
    vigil_config_parse "$_vw_root/config/vigil.config" || parsed=0
    # The state directory is always this file's (6.8), unless the supervisor
    # that launched this worker named its own: a state_dir edited since it
    # started, or a file that can no longer be read, must not send the
    # worker looking for its launch record somewhere else (V-07).
    _vigil_wk_dir vigil state_dir state
    _vw_statedir=$_vw_dir
    [ -z "${_vw_statedir_given-}" ] || _vw_statedir=$_vw_statedir_given
    if [ "$_vw_job" != vigil_fetch ]; then
        vigil_fetch_mode && fetch=1
        if [ -n "${_vw_run-}" ] && [ -f "$_vw_statedir/locks/$_vw_job.$_vw_run.launch" ]; then
            while IFS= read -r line || [ -n "$line" ]; do
                case $line in
                    'config '*) cfg=${line#*= } ;;
                    'script '*) _vw_script=${line#*= } ;;
                esac
            done < "$_vw_statedir/locks/$_vw_job.$_vw_run.launch"
        fi
    fi
    # The last valid local configuration, while a newer edit is rejected.
    if [ "$fetch" = 0 ] && [ -n "$cfg" ]; then
        if ! vigil_config_parse "$cfg" || ! vigil_config_validate; then
            _vw_error="the configuration $cfg cannot be read"
            return 1
        fi
    elif [ -z "$cfg" ] && { [ "$parsed" = 0 ] || ! vigil_config_validate; }; then
        _vw_error='the configuration has errors; run vigil precheck'
        return 1
    fi
    if [ "$fetch" = 1 ]; then
        if [ -z "$cfg" ]; then
            if ! vigil_active_read "$_vw_statedir"; then
                if [ -n "$VIGIL_ACT_WHY" ]; then
                    _vw_error="the stored configuration $VIGIL_ACT_CONFIG is $VIGIL_ACT_WHY: nothing of it runs until a fetch has written it again"
                else
                    _vw_error='no configuration is active yet: the supervisor fetches it from its sources'
                fi
                return 1
            fi
            cfg=$VIGIL_ACT_CONFIG
        elif ! _vigil_wk_stored "$cfg"; then
            # The supervisor loaded this copy, and it has been damaged since
            # (16.5): a run is never made from a configuration that is not
            # the one that was activated.
            _vw_error="the stored configuration $cfg is damaged (its content does not match its name): nothing of it runs until a fetch has written it again"
            return 1
        fi
        if ! vigil_config_parse "$cfg" || ! vigil_config_validate; then
            _vw_error="the active configuration $cfg cannot be read"
            return 1
        fi
        _vw_config=$cfg
    fi
    vigil_config_section "job.$_vw_job"
    if [ "$VIGIL_CFG_SEC" -lt 0 ]; then
        case $_vw_job in
            vigil_sender | vigil_fetch | vigil_logs | vigil_update) ;;
            *)
                _vw_error="no job '$_vw_job' in the configuration"
                return 1
                ;;
        esac
    fi
    i=0
    while [ "$i" -lt "${#VIGIL_VAL_KIND[@]}" ]; do
        if [ "${VIGIL_VAL_KIND[$i]}" = INVALID ] && [ "${VIGIL_VAL_JOB[$i]}" = "$_vw_job" ]; then
            _vw_error="job '$_vw_job' is invalid: ${VIGIL_VAL_MSG[$i]}"
            return 1
        fi
        i=$((i + 1))
    done
    # A script from a source runs from the cache.
    if [ -n "$_vw_config" ] && [ -z "$_vw_script" ]; then
        _vigil_wk_get "job.$_vw_job" source ''
        if [ -n "$_vw_value" ]; then
            src=$_vw_value
            _vigil_wk_get "job.$_vw_job" file ''
            if ! vigil_active_read "$_vw_statedir" || ! vigil_active_script "$src" "$_vw_value"; then
                _vw_error="the script of job '$_vw_job' from source.$src is not fetched yet"
                return 1
            fi
            _vw_script=$_va_path
        fi
    fi
    _vigil_wk_dir log dir logs
    _vw_logdir=$_vw_dir
    _vigil_wk_dir spool dir spool
    _vw_spooldir=$_vw_dir
    return 0
}

vigil_launch() {
    _vw_root=$1
    _vw_job=$2
    local LC_ALL=C
    _vw_run=''
    _vigil_wk_config || { printf 'vigil: %s\n' "$_vw_error" >&2; return 4; }
    _vigil_wk_now
    _vigil_wk_boot_id
    VIGIL_RUN_ID="$(date -u '+%Y%m%dT%H%M%SZ')-$$"
    mkdir -p "$_vw_statedir/locks" || return 4
    local text
    printf -v text '[launch]\njob           = %s\nrun_id        = %s\nboot_id       = %s\nlaunch_epoch  = %s\nlaunch_at     = %s\n' \
        "$_vw_job" "$VIGIL_RUN_ID" "$_vw_boot" "$_vw_epoch" "$_vw_iso"
    if [ -n "$_vw_config" ]; then
        text="${text}config        = $_vw_config"$'\n'
        if [ -n "$_vw_script" ]; then text="${text}script        = $_vw_script"$'\n'; fi
    fi
    # Whole or not at all: a record with nothing in it must never start a
    # worker (backlog 82).
    if ! _vigil_wk_put "$_vw_statedir/locks/$_vw_job.$VIGIL_RUN_ID.launch" "$text"; then
        printf 'vigil: the launch record of %s could not be written (a full disk?); not starting\n' "$_vw_job" >&2
        return 4
    fi
    # Written, then looked for (8): a run of the job that the supervisor,
    # or another vigil run, is starting at this moment has its record
    # there too, and this one gives way to it.
    if ! vigil_launch_alone "$_vw_statedir" "$_vw_job" "$VIGIL_RUN_ID"; then
        rm -f "$_vw_statedir/locks/$_vw_job.$VIGIL_RUN_ID.launch"
        return 5
    fi
}

# Runs one of Vigil's own workers, already claimed: running state, the
# function $4 (which returns 0 on success and may set _vw_reason), final
# state, then the token released. Returns 0 succeeded or 2 failed.
_vigil_wk_internal() {
    local rid=$1 token=$2 started=$3 status=succeeded
    _vw_state=()
    _vigil_wk_set schema_version 1
    _vigil_wk_set job "$_vw_job"
    _vigil_wk_set run_id "$rid"
    _vigil_wk_set status running
    _vigil_wk_set reason ''
    _vigil_wk_set boot_id "$_vw_boot"
    _vigil_wk_set started_epoch "$started"
    _vigil_wk_set started_at "$_vw_iso"
    _vigil_wk_set worker_pid $$
    _vigil_wk_set worker_name bash
    _vigil_wk_set worker_start "$_vw_start"
    # The sender has a fixed max_runtime of 5 minutes (4.5): with one sender
    # at a time, a hung one would stop all delivery. It is its own job
    # process, so the supervisor ends it as it ends a job past its deadline
    # (10.3), proving it by the token it holds.
    # VIGIL_TEST_SENDER_LIMIT shortens it for the tests (22.4.7).
    if [ "$_vw_job" = vigil_sender ]; then
        local limit=300
        case ${VIGIL_TEST_SENDER_LIMIT-} in '' | *[!0-9]*) ;; *) limit=$VIGIL_TEST_SENDER_LIMIT ;; esac
        _vigil_wk_set deadline_epoch $((started + limit))
        _vigil_wk_set job_pid $$
        _vigil_wk_set job_name bash
        _vigil_wk_set job_start "$_vw_start"
    fi
    _vigil_wk_write_state "$_vw_statedir/jobs/$_vw_job.state"
    _vigil_wk_log "$rid run start"
    _vw_reason=''
    "$4" || status=failed
    _vigil_wk_now
    _vigil_wk_set status "$status"
    _vigil_wk_set reason "$_vw_reason"
    _vigil_wk_set ended_epoch "$_vw_epoch"
    _vigil_wk_set ended_at "$_vw_iso"
    _vigil_wk_set duration_seconds $((_vw_epoch - started))
    _vigil_wk_cpu "$_vw_statedir/locks/$_vw_job.$rid.cpu"
    _vigil_wk_set cpu_seconds "$_vw_cpu"
    _vigil_wk_write_state "$_vw_statedir/jobs/$_vw_job.state"
    if [ -n "$_vw_reason" ]; then
        _vigil_wk_log "$rid run end $status ($_vw_reason) in $((_vw_epoch - started))s, cpu ${_vw_cpu}s"
    else
        _vigil_wk_log "$rid run end $status in $((_vw_epoch - started))s, cpu ${_vw_cpu}s"
    fi
    exec 9<&-
    rm -f "$token"
    VIGIL_RUN_OUTCOME=$status
    VIGIL_RUN_REASON=$_vw_reason
    VIGIL_RUN_DURATION=$((_vw_epoch - started))
    [ "$status" = succeeded ] && return 0
    return 2
}

vigil_worker() {
    _vw_root=$1
    _vw_job=$2
    local rid=$3 launch token code=- outcome=failed reason='' rc mode exit_codes
    local i key value missing='' prog pid started duration out err stem spool maxrt='' deadline grace=30s timeout
    local required='' secret_error='' wrote=''
    local -a secrets snames svalues
    secrets=()
    local LC_ALL=C
    _vw_state=()

    _vw_run=$rid
    _vw_statedir_given=${4-}
    _vigil_wk_config || { printf 'vigil: %s\n' "$_vw_error" >&2; return 4; }
    launch="$_vw_statedir/locks/$_vw_job.$rid.launch"
    token="$_vw_statedir/locks/$_vw_job.$rid.token"

    # Claim (11.2): open the launch record, then rename it to the token. The
    # descriptor follows the file, so the token is held without a gap. If the
    # supervisor abandoned the launch first, either step fails and the job
    # does not run.
    vigil_fault worker.before_claim
    if ! exec 9< "$launch"; then
        printf 'vigil: launch %s of %s was abandoned; not running\n' "$rid" "$_vw_job" >&2
        return 4
    fi 2>/dev/null
    if ! mv "$launch" "$token" 2>/dev/null; then
        exec 9<&-
        printf 'vigil: launch %s of %s was abandoned; not running\n' "$rid" "$_vw_job" >&2
        return 4
    fi
    vigil_fault worker.after_claim

    mkdir -p "$_vw_statedir/jobs" "$_vw_logdir/jobs/$_vw_job" "$_vw_spooldir/incoming"
    _vigil_wk_logfile "$_vw_logdir/jobs/$_vw_job" "$(date '+%Y-%m-%d')"
    _vw_log=$_vw_logfile
    _vigil_wk_host
    _vigil_wk_boot_id
    _vigil_wk_start_time $$
    _vigil_wk_now
    started=$_vw_epoch

    # Vigil's own workers run a function, not a job command (4.5).
    case $_vw_job in
        vigil_fetch)
            _vigil_wk_internal "$rid" "$token" "$started" vigil_fetch
            return $?
            ;;
        vigil_logs)
            _vigil_wk_internal "$rid" "$token" "$started" vigil_logs
            return $?
            ;;
        vigil_update)
            _vigil_wk_internal "$rid" "$token" "$started" vigil_update
            return $?
            ;;
        vigil_sender)
            _vigil_wk_internal "$rid" "$token" "$started" vigil_send
            return $?
            ;;
    esac

    vigil_config_effective "$_vw_job"
    exit_codes=standard
    i=0
    while [ "$i" -lt "${#VIGIL_EFF_KEY[@]}" ]; do
        key=${VIGIL_EFF_KEY[$i]}
        value=${VIGIL_EFF_VALUE[$i]}
        case $key in
            exit_codes) exit_codes=$value ;;
            max_runtime) maxrt=$value ;;
            grace) grace=$value ;;
            secret) secrets[${#secrets[@]}]=$value ;;
            require_env) required="$required $value" ;;
        esac
        i=$((i + 1))
    done

    # Secrets for the job (6.5.4), resolved now, for this run only. A secret
    # that cannot be resolved fails the run before it starts; the reason
    # names the reference, never a value.
    snames=() svalues=()
    for value in ${secrets[@]+"${secrets[@]}"}; do
        if vigil_secret_resolve "$_vw_root" "${value#*=}"; then
            snames[${#snames[@]}]=${value%%=*}
            svalues[${#svalues[@]}]=$VIGIL_SECRET_VALUE
        else
            secret_error="secret ${value#*=} unavailable: $VIGIL_SECRET_WHY"
            break
        fi
    done
    # Cleared at once: the values now live only in svalues, until the job's
    # environment is built.
    VIGIL_SECRET_VALUE=''
    # require_env counts the variables those secrets provide.
    for value in $required; do
        case " ${snames[*]-} " in *" $value "*) continue ;; esac
        # eval is safe here: validation lets only variable names into require_env.
        if ! eval "[ -n \"\${$value+set}\" ]"; then
            missing="$missing $value"
        fi
    done
    mode=standard
    [ "$exit_codes" = nagios ] && mode=nagios

    _vigil_wk_set schema_version 1
    _vigil_wk_set job "$_vw_job"
    _vigil_wk_set run_id "$rid"
    _vigil_wk_get vigil instance vigil
    _vigil_wk_set instance "$_vw_value"
    _vigil_wk_set status running
    _vigil_wk_set reason ''
    _vigil_wk_set boot_id "$_vw_boot"
    _vigil_wk_set started_epoch "$started"
    _vigil_wk_set started_at "$_vw_iso"
    # The deadline the supervisor enforces (10.3); empty without max_runtime.
    deadline=''
    if [ -n "$maxrt" ]; then
        _vigil_wk_secs "$maxrt"
        deadline=$((started + _vw_secs))
    fi
    _vigil_wk_set deadline_epoch "$deadline"
    _vigil_wk_set worker_pid $$
    _vigil_wk_set worker_name bash
    _vigil_wk_set worker_start "$_vw_start"
    # The run goes on when its state cannot be written (a full disk): its
    # token still says it is alive, and its events and log say how it ended.
    if _vigil_wk_write_state "$_vw_statedir/jobs/$_vw_job.state"; then
        wrote=1
    else
        _vigil_wk_log "$rid state not written (a full disk?): the run goes on, held by its token"
    fi
    _vigil_wk_log "$rid run start"

    out="$_vw_logdir/jobs/$_vw_job/$rid.out"
    err="$_vw_logdir/jobs/$_vw_job/$rid.err"
    : > "$out"
    : > "$err"

    # A script from a source runs from its cached copy (16.5).
    VIGIL_CMD_FILE=$_vw_script
    vigil_job_command "$_vw_job" posix "$_vw_root"
    VIGIL_CMD_FILE=''
    prog=$VIGIL_CMD_PROGRAM
    if [ -n "$VIGIL_CMD_ERROR" ]; then
        reason=$VIGIL_CMD_MESSAGE
    elif [ -n "$secret_error" ]; then
        reason=$secret_error
    elif [ -n "$missing" ]; then
        reason="missing environment variable${missing}"
    elif [ ! -d "$VIGIL_CMD_CWD" ]; then
        reason="working directory not found: $VIGIL_CMD_CWD"
    else
        # The job's own file first, whatever runs it, as Worker.ps1 checks:
        # a pack's job that is not here then names the pack, not its runner.
        _vigil_wk_get "job.$_vw_job" file ''
        local jobfile=$_vw_value
        _vigil_cmd_path "$_vw_value" posix "$_vw_root"
        [ -n "$_vw_script" ] && _vc_path=$_vw_script
        if [ ! -f "$_vc_path" ]; then
            reason="file not found: $_vc_path"
            # A pack's job: whether the pack is here, and has it (backlog 67).
            if [ -z "$_vw_script" ] && vigil_pack_missing "$_vw_root" "$jobfile"; then reason="$reason ($_vc_pack_why)"; fi
        else
            case $prog in
                */*)
                    if [ ! -e "$prog" ]; then reason="not found: $prog"
                    elif [ ! -x "$prog" ] || [ -d "$prog" ]; then reason="not executable: $prog"
                    fi
                    ;;
                *) command -v "$prog" > /dev/null 2>&1 || reason="not found: $prog" ;;
            esac
        fi
    fi

    if [ -z "$reason" ]; then
        # Run the job in its own process group (10.3), with its environment,
        # never through a shell. The job inherits the run token on fd 9.
        # bash sets the group from both sides of the fork, so neither has to
        # win the race; on macOS the child's call can fail when the parent's
        # has already done it, and bash then prints "child setpgid ...:
        # Operation not permitted" on the stderr it has at that moment, the
        # worker's own. The braces send only that, at the fork, to /dev/null;
        # the job's own output goes where its redirections say.
        set -m
        {
        (
            cd "$VIGIL_CMD_CWD" || exit 126
            export VIGIL_RUN_ID="$rid"
            i=0
            while [ "$i" -lt "${#VIGIL_EFF_KEY[@]}" ]; do
                if [ "${VIGIL_EFF_KEY[$i]}" = env ]; then
                    export "${VIGIL_EFF_VALUE[$i]%%=*}=${VIGIL_EFF_VALUE[$i]#*=}"
                fi
                i=$((i + 1))
            done
            i=0
            while [ "$i" -lt "${#snames[@]}" ]; do
                export "${snames[$i]}=${svalues[$i]}"
                i=$((i + 1))
            done
            exec "$prog" ${VIGIL_CMD_ARGS[@]+"${VIGIL_CMD_ARGS[@]}"}
        ) > "$out" 2> "$err" < /dev/null &
        } 2> /dev/null
        pid=$!
        # Off again at once: the job has its group, and every command the
        # worker forks while job control is on would race the same way, with
        # the message on the worker's own stderr (backlog 19).
        set +m
        _vigil_wk_set job_pid "$pid"
        _vigil_wk_set job_name "${prog##*/}"
        _vigil_wk_start_time "$pid"
        _vigil_wk_set job_start "$_vw_start"
        _vigil_wk_write_state "$_vw_statedir/jobs/$_vw_job.state" && wrote=1
        # The worker waits for the job, not the supervisor, so a supervisor that
        # restarts or reloads never touches a running job.
        wait "$pid"
        code=$?
        # Stopped for max_runtime (11.6), the job's own process may end on the
        # TERM while something it started, in its group, ignores it. Once the
        # token is released the supervisor's KILL would never come, so the
        # worker, still holding it, sends it. While the group has a member its
        # id cannot be reused: it is still this run's.
        timeout="$_vw_statedir/locks/$_vw_job.$rid.timeout"
        if [ -e "$timeout" ] && kill -0 -- "-$pid" 2>/dev/null; then
            _vigil_wk_group_end "$pid" "$timeout" "$grace"
        fi
        vigil_outcome "$exit_codes" "$code"
        outcome=$VIGIL_OUTCOME
        case $outcome in
            succeeded) reason='' ;;
            *) reason="exit code $code" ;;
        esac
        # The supervisor writes a marker before it stops a run for
        # overrunning max_runtime (11.6): whatever the exit code, it timed out.
        if [ -e "$_vw_statedir/locks/$_vw_job.$rid.timeout" ]; then
            outcome=timed_out
            reason="stopped after max_runtime $maxrt"
        fi
    fi

    _vigil_wk_now
    duration=$((_vw_epoch - started))

    # Output reaches the job log only once the job has ended, copied from the
    # files above with the run id on each line. While the job runs, it is in
    # <run id>.out and <run id>.err.
    # The job log (13.1): its output, then how it ended.
    while IFS= read -r value || [ -n "$value" ]; do
        printf '%s %s out %s\n' "$_vw_iso" "$rid" "${value%$'\r'}"
    done < "$out" >> "$_vw_log"
    while IFS= read -r value || [ -n "$value" ]; do
        printf '%s %s err %s\n' "$_vw_iso" "$rid" "${value%$'\r'}"
    done < "$err" >> "$_vw_log"

    vigil_metrics_parse "$mode" "$VIGIL_METRIC_LINES_MAX" "$out"
    vigil_run_events "$_vw_job" "$_vw_epoch" "$outcome" "$code" "$duration" "$_vw_host" "$_vw_os"

    # Events before the final state (4.3, step 7).
    # The job and run id in the name are how the supervisor finds a run's events
    # when its state file cannot say how it ended.
    stem="$_vw_epoch-$_vw_job-$rid.events"
    spool="$_vw_spooldir/incoming/$stem"
    # Events that cannot be written whole are not published, and it is said:
    # the final state is written all the same, so the run's outcome is not
    # lost with its metrics (V-06).
    if ! { vigil_run_events_dump > "$spool.tmp.$$" && mv -f "$spool.tmp.$$" "$spool"; }; then
        rm -f "$spool.tmp.$$"
        _vigil_wk_log "$rid events not written to the spool (a full disk?): this run's metrics are lost"
    fi
    vigil_fault worker.after_spool

    _vigil_wk_set status "$outcome"
    _vigil_wk_set reason "$reason"
    _vigil_wk_set ended_epoch "$_vw_epoch"
    _vigil_wk_set ended_at "$_vw_iso"
    _vigil_wk_set duration_seconds "$duration"
    _vigil_wk_cpu "$_vw_statedir/locks/$_vw_job.$rid.cpu"
    _vigil_wk_set cpu_seconds "$_vw_cpu"
    _vigil_wk_set exit_code "${code#-}"
    _vigil_wk_set metric_lines "$VIGIL_MET_LINES"
    _vigil_wk_set invalid_lines "$VIGIL_MET_INVALID"
    _vigil_wk_set dropped_lines "$VIGIL_MET_DROPPED"
    _vigil_wk_set spool_file "$stem"
    # Said in the job's log when it cannot be written: the state then still
    # says running, and the supervisor takes the outcome from the spool
    # file, under this run's id (11.3).
    if [ -n "$wrote" ] && _vigil_wk_state_taken "$rid"; then
        # A later run has the state file: this one was taken for uncertain
        # and replaced (11.4), or concluded by vigil resolve, and its worker
        # lived on. The file is that run's now, with the deadline it is held
        # to, and is left alone: this run's outcome is in its events and in
        # this log. Only a run that has written the file can tell: one whose
        # every write failed finds the run before it there.
        _vigil_wk_log "$rid final state not written: the job's state file is a later run's (11.4); the outcome is in the spool file"
    else
        _vigil_wk_write_state "$_vw_statedir/jobs/$_vw_job.state" ||
            _vigil_wk_log "$rid final state not written (a full disk?): the outcome is in the spool file"
    fi
    vigil_fault worker.after_state
    if [ -n "$reason" ]; then
        _vigil_wk_log "$rid run end $outcome ($reason) in ${duration}s, cpu ${_vw_cpu}s"
    else
        _vigil_wk_log "$rid run end $outcome in ${duration}s, cpu ${_vw_cpu}s"
    fi
    rm -f "$out" "$err" "$_vw_statedir/locks/$_vw_job.$rid.timeout"

    # Release the token: close it, then delete it (4.3, step 9).
    exec 9<&-
    rm -f "$token"

    VIGIL_RUN_OUTCOME=$outcome
    VIGIL_RUN_REASON=$reason
    VIGIL_RUN_DURATION=$duration

    case $outcome in
        succeeded) rc=0 ;;
        warning) rc=1 ;;
        unknown) rc=3 ;;
        *) rc=2 ;;
    esac
    return "$rc"
}
