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
# Vigil supervisor - bash 3.2 compatible.
#
# The long-running tick loop the service manager runs (SPECIFICATION.md
# 4.1). Each tick it reloads the configuration when it changed, accounts
# for every job's latest run (11.3), reaches each job's schedule decision
# (7.9), starts every due run (8) as a detached worker (4.3), and writes
# jobs.log (13.2) and its own events.
#
#   vigil_supervise <root> <once: 0|1>
#     Returns 1 when another supervisor owns the state directory or the
#     configuration cannot be loaded at startup.
#
# Linux and macOS only; Supervisor.ps1 is the Windows supervisor. The
# supervisor lock is held on file descriptor 8 for its whole life (12.4).
#
# Requires config.sh, validate.sh, effective.sh, command.sh, schedule.sh,
# outcome.sh, metrics.sh, events.sh, recovery.sh, worker.sh, precheck.sh,
# fetch.sh, logs.sh, format.sh and selfupdate.sh.
#
# Core: three decisions here are modelled in verification/vigil-lean:
# admitting a held run (8, 9) in Vigil/Overlap.lean, which configuration is in
# force (16.1, 16.3, 16.5) in Vigil/Reload.lean, and the launch, which gives
# way to another launcher (8), in Vigil/Launch.lean. A change to them is
# checked against the model by hand; a change to what they promise changes the
# model in the same pull request (CONTRIBUTING.md, "The core").

# How long, in seconds, a launch record may wait for its worker to claim it
# before the supervisor goes looking for the worker's process (11.3). A worker
# carries its run id from the moment it starts, so this only has to cover
# starting the process; one that is slow to claim is found and kept. A
# worker that could not start (app/ was being swapped by an update) holds
# its job no longer than this.
VIGIL_LAUNCH_GRACE=30
# How often, in seconds, the sleep between ticks looks for a new version in
# app/.
VIGIL_RELOAD_CHECK=3

_vigil_sup_log() {
    local level=$1
    shift
    mkdir -p "$_su_logdir/supervisor" 2>/dev/null
    printf '%s %s supervisor %s\n' "$_su_iso" "$level" "$*" >> "${_su_logfile:-$_su_logdir/supervisor/$_su_date.log}" 2>/dev/null
}

# Whether a process other than this one holds file $1 open. Sets _su_held to
# yes, no or error (the probe could not be made). With $2, only a process
# that has it open for writing counts: that is how the supervisor's lock is
# looked at (12.4). A supervisor opens its lock for writing; a program that
# reads the file for a moment (an indexer, a backup, a virus scanner) is
# not one. A run token is looked at without it: a worker only reads its
# token, so there a reader counts, which errs towards leaving a run alone.
_vigil_sup_held() {
    local f pid out line
    _su_held=no
    case $_su_platform in
        linux)
            # -ef compares device and inode, so this finds the file whatever path a
            # process opened it by. Processes that end during the scan, or that this
            # account may not look at, are skipped.
            for f in /proc/[0-9]*/fd/*; do
                if [ "$f" -ef "$1" ]; then
                    pid=${f#/proc/}
                    pid=${pid%%/*}
                    [ "$pid" != "$$" ] || continue
                    if [ -n "${2-}" ] && ! _vigil_sup_writes "/proc/$pid/fdinfo/${f##*/}"; then continue; fi
                    _su_held=yes
                    return 0
                fi
            done 2>/dev/null
            ;;
        macos)
            if ! command -v lsof > /dev/null 2>&1; then _su_held=error; return 0; fi
            # The subshell and lsof would inherit the supervisor lock on fd 8,
            # and show up as other holders of it: closed for them first.
            if [ -n "${2-}" ]; then
                # One line for each process (p<pid>), then two for each of
                # its descriptors on the file: f<number>, and a<mode>, the
                # mode being r, w or u (both).
                out=$(exec 8>&-; lsof -F pa -- "$1" 2>/dev/null)
                pid=''
                for line in $out; do
                    case $line in
                        p*) pid=${line#p} ;;
                        aw | au) if [ "$pid" != "$$" ]; then _su_held=yes; return 0; fi ;;
                    esac
                done
                return 0
            fi
            out=$(exec 8>&-; lsof -t -- "$1" 2>/dev/null)
            for pid in $out; do
                if [ "$pid" != "$$" ]; then _su_held=yes; return 0; fi
            done
            ;;
        *) _su_held=error ;;
    esac
}

# Whether the descriptor that $1 describes (a /proc/<pid>/fdinfo/<fd>) is
# open for writing. Its flags are in octal, and the last digit says how it
# was opened: 0 or 4 for reading only. One that cannot be read counts as
# written to.
_vigil_sup_writes() {
    local key value
    while read -r key value; do
        if [ "$key" = flags: ]; then
            case $value in *[04]) return 1 ;; esac
            return 0
        fi
    done < "$1"
    return 0
}

# Whether process $1 holds file $2 open: yes, no or error. Result in _su_held.
_vigil_sup_holds() {
    local f out pid
    _su_held=no
    case $_su_platform in
        linux)
            [ -d "/proc/$1/fd" ] || return 0
            for f in /proc/"$1"/fd/*; do
                if [ "$f" -ef "$2" ]; then _su_held=yes; return 0; fi
            done 2>/dev/null
            ;;
        macos)
            if ! command -v lsof > /dev/null 2>&1; then _su_held=error; return 0; fi
            out=$(lsof -t -- "$2" 2>/dev/null)
            for pid in $out; do
                if [ "$pid" = "$1" ]; then _su_held=yes; return 0; fi
            done
            ;;
        *) _su_held=error ;;
    esac
}

# Writes timeout marker $1, with the time TERM is sent: to a temporary name,
# then renamed, as every file another process reads is (12.3), so a worker
# never reads half of one. Returns 1 when it could not be written; what was
# there, if anything, is kept.
_vigil_sup_marker() {
    _vigil_wk_put "$1" "term_epoch = $_su_epoch"$'\n'
}

# Writes file $2 whole, with $3 in it, and says so in the supervisor's log
# when it could not be ($1 names what it is). What a write that fails means
# is the caller's to decide, from the status (21): the tick always goes on.
_vigil_sup_put() {
    _vigil_wk_put "$2" "$3" && return 0
    _vigil_sup_log WARN "$1 could not be written (a full disk?): $2"
    return 1
}

# Stops run $2 of job $1, past its deadline (10.3, 11.5, 11.6): only once
# its job process is proven to belong to the run, by holding run token $3.
# TERM goes to the job's process group first, KILL after grace. A marker
# written before the first signal tells the worker its job timed out.
_vigil_sup_timeout() {
    local job=$1 rid=$2 token=$3 marker="$_su_statedir/locks/$1.$2.timeout" term='' line grace=30s i gone=''
    # TERM sent and the job's own process gone: its worker, which still holds
    # the token, ends the rest of its group after grace, then records the run.
    if [ -f "$marker" ] && [ -n "$_ss_job_pid" ] && ! kill -0 "$_ss_job_pid" 2>/dev/null; then
        [ "$_ss_job_pid" = "$_ss_worker_pid" ] || return 0
        # The sender is its own worker, so no worker is left to do it: what
        # still holds the token is in its process group, proven the run's when
        # TERM was sent, and a group's id is not reused while it has a member.
        # The group alone is sent KILL after grace, never the bare pid.
        gone=1
    fi
    if [ -n "$gone" ]; then
        _su_held=yes
    elif [ -z "$_ss_job_pid" ] || [ -z "$token" ]; then
        _su_held=no
    else
        _vigil_sup_holds "$_ss_job_pid" "$token"
    fi
    # Unproven: the caller holds the run as uncertain.
    [ "$_su_held" = yes ] || return 1
    if [ ! -f "$marker" ]; then
        # The run is stopped whether or not its marker can be written: without
        # one its worker records how the job ended, not that it timed out, and
        # TERM is sent again each tick until there is one to count grace from.
        _vigil_sup_marker "$marker" ||
            _vigil_sup_log WARN "job $job: run $rid: its timeout marker could not be written (a full disk?); TERM is sent all the same"
        # A negative pid signals the whole process group, which the worker gave the
        # job with set -m, so whatever the job started goes too. If the group is gone,
        # the job itself is tried.
        kill -TERM -- "-$_ss_job_pid" 2>/dev/null || kill -TERM "$_ss_job_pid" 2>/dev/null
        _vigil_sup_log WARN "job $job: run $rid passed max_runtime; sent TERM to its job"
        return 0
    fi
    while IFS= read -r line || [ -n "$line" ]; do
        case $line in 'term_epoch = '*) term=${line#*= } ;; esac
    done < "$marker"
    # A marker that cannot be read starts the grace again, rather than never
    # sending KILL.
    if ! _vigil_sup_isnum "$term"; then
        _vigil_sup_marker "$marker"
        return 0
    fi
    vigil_config_effective "$job"
    i=0
    while [ "$i" -lt "${#VIGIL_EFF_KEY[@]}" ]; do
        [ "${VIGIL_EFF_KEY[$i]}" = grace ] && grace=${VIGIL_EFF_VALUE[$i]}
        i=$((i + 1))
    done
    _vigil_wk_secs "$grace"
    if [ $((_su_epoch - term)) -ge "$_vw_secs" ] && [ -n "$gone" ]; then
        kill -KILL -- "-$_ss_job_pid" 2>/dev/null
        _vigil_sup_log WARN "job $job: run $rid: processes it started still running $grace after TERM; sent KILL to its group"
    elif [ $((_su_epoch - term)) -ge "$_vw_secs" ]; then
        kill -KILL -- "-$_ss_job_pid" 2>/dev/null || kill -KILL "$_ss_job_pid" 2>/dev/null
        _vigil_sup_log WARN "job $job: run $rid still running $grace after TERM; sent KILL"
    fi
}

# Whether a process carries run id $1 on its command line. Sets _su_proc to
# yes, no or error.
_vigil_sup_proc() {
    local d a out
    _su_proc=no
    # No run id, no evidence: an empty one would match anything.
    [ -n "$1" ] || return 0
    case $_su_platform in
        linux)
            for d in /proc/[0-9]*; do
                [ -r "$d/cmdline" ] || continue
                # cmdline is the arguments separated by NUL bytes: the run id has to be a
                # whole argument, never part of one.
                while IFS= read -r -d '' a; do
                    if [ "$a" = "$1" ]; then _su_proc=yes; return 0; fi
                done < "$d/cmdline"
            done 2>/dev/null
            ;;
        macos)
            # Matched in the shell, not with grep: a grep for the run id would
            # find its own command line.
            if ! out=$(ps -axww -o args= 2>/dev/null); then
                _su_proc=error
                return 0
            fi
            # As a whole argument: "--run-id ...-1" must not match
            # "--run-id ...-10". ps puts one process on each line.
            case $out in
                *"--run-id $1 "* | *"--run-id $1"$'\n'* | *"--run-id $1") _su_proc=yes ;;
            esac
            ;;
        *) _su_proc=error ;;
    esac
}

# Whether $1 is a whole number as Vigil writes one: digits, no leading zero,
# at most 18 of them ($2, 9 for a pid), so it fits 64 bits (a pid, 32). Anything
# else read from a file is damage, and must never reach arithmetic, where bash
# stops under set -u (44). The same rule as Test-VigilNumber.
_vigil_sup_isnum() {
    case $1 in '' | *[!0-9]* | 0?*) return 1 ;; esac
    [ ${#1} -le ${2:-18} ]
}

# Reads state file $1. Sets _ss (missing, unreadable, running or final),
# _ss_status, _ss_run_id, _ss_boot, _ss_started, _ss_deadline, _ss_job_pid,
# _ss_worker_pid, _ss_ended and _ss_duration.
_vigil_sup_read_state() {
    local line key value header=0
    _ss=missing _ss_status='' _ss_run_id='' _ss_boot='' _ss_started='' _ss_deadline='' _ss_job_pid='' _ss_worker_pid=''
    _ss_ended='' _ss_duration=''
    [ -e "$1" ] || return 0
    _ss=unreadable
    [ -r "$1" ] || return 0
    while IFS= read -r line || [ -n "$line" ]; do
        line=${line%$'\r'}
        case $line in
            '[state]') header=1; continue ;;
            *' = '* | *' =') ;;
            *) continue ;;
        esac
        key=${line%%=*}
        key=${key%"${key##*[! ]}"}
        value=${line#*=}
        value=${value# }
        case $key in
            # Another schema is left as unreadable rather than guessed at.
            schema_version) [ "$value" = 1 ] || return 0 ;;
            status) _ss_status=$value ;;
            run_id) _ss_run_id=$value ;;
            boot_id) _ss_boot=$value ;;
            started_epoch) _ss_started=$value ;;
            deadline_epoch) _ss_deadline=$value ;;
            job_pid) _ss_job_pid=$value ;;
            worker_pid) _ss_worker_pid=$value ;;
            ended_at) _ss_ended=$value ;;
            duration_seconds) _ss_duration=$value ;;
        esac
    done < "$1"
    [ "$header" -eq 1 ] || return 0
    # A number that is not one makes the record unreadable, like any other damage
    # (11.3); none of its numbers is used.
    if { [ -n "$_ss_started" ] && ! _vigil_sup_isnum "$_ss_started"; } ||
        { [ -n "$_ss_deadline" ] && ! _vigil_sup_isnum "$_ss_deadline"; } ||
        { [ -n "$_ss_job_pid" ] && ! _vigil_sup_isnum "$_ss_job_pid" 9; } ||
        { [ -n "$_ss_worker_pid" ] && ! _vigil_sup_isnum "$_ss_worker_pid" 9; }; then
        _ss_started='' _ss_deadline='' _ss_job_pid='' _ss_worker_pid=''
        return 0
    fi
    case $_ss_status in
        running) _ss=running ;;
        succeeded | warning | failed | unknown | timed_out | crashed) _ss=final ;;
    esac
}

# The outcome recorded in a run's spool file, if one exists. Sets _su_spool
# (yes or no), _su_spool_outcome and _su_spool_file.
_vigil_sup_spool() {
    local f name rest after_runs
    _su_spool=no _su_spool_outcome='' _su_spool_file=''
    # A worker writes its events before its final state (4.3), so events with an
    # outcome prove the run finished, whatever its state file says. The sender may
    # already have moved them on to a backend's queue.
    # In fanout/ too: the sender keeps a file there while it copies it to
    # each backend's queue.
    for f in "$_su_spooldir"/incoming/*-"$1"-"$2".events "$_su_spooldir"/fanout/*-"$1"-"$2".events \
        "$_su_spooldir"/backends/*/*-"$1"-"$2".events; do
        [ -f "$f" ] || continue
        # The outcome is the worker's own line, the one straight after the
        # run's "runs" line (events.sh writes them together). Nothing after it
        # is read: what follows is what the job printed, and a metric of its
        # own called steps.succeeded is not how the run ended (V-01).
        after_runs=0
        while read -r rest name rest; do
            if [ "$after_runs" = 1 ]; then
                case $name in
                    *.succeeded) _su_spool_outcome=succeeded ;;
                    *.warnings) _su_spool_outcome=warning ;;
                    *.failures) _su_spool_outcome=failed ;;
                esac
                break
            fi
            case $name in *.runs) after_runs=1 ;; esac
        done < "$f"
        if [ -n "$_su_spool_outcome" ]; then
            _su_spool=yes
            _su_spool_file=${f##*/}
            return 0
        fi
    done
}

# Records a concluded run whose worker can no longer write (12.3, VIGIL-005):
# finished (from its spool file), timed_out (its .timeout marker is there) or
# crashed. Quarantines an unreadable state file first.
# Returns 1 when the state could not be written (a full disk): the run is
# then not concluded (21). Nothing is counted or said of its outcome, an
# unreadable state file is put back, and the caller keeps the run's token,
# marker and events, so the next tick finds the same evidence and concludes
# it again (backlog 82).
# With $5, the run was set aside (11.4): the state file is a later run's by
# now, and is neither written nor quarantined; the rest is the same.
_vigil_sup_record() {
    local job=$1 rid=$2 conclusion=$3 why=${4-} apart=${5-} path="$_su_statedir/jobs/$1.state" kind quarantined=''
    if [ -z "$apart" ] && [ "$_ss" = unreadable ]; then
        mkdir -p "$_su_statedir/quarantine"
        mv -f "$path" "$_su_statedir/quarantine/$job.$_su_epoch.state" 2>/dev/null &&
            quarantined="$_su_statedir/quarantine/$job.$_su_epoch.state"
    fi
    _vw_state=()
    _vigil_wk_set schema_version 1
    _vigil_wk_set job "$job"
    _vigil_wk_set run_id "$rid"
    _vigil_wk_set instance "$_su_instance"
    if [ "$conclusion" = finished ]; then
        kind=finished
        _vigil_wk_set status "$_su_spool_outcome"
        _vigil_wk_set reason 'reconciled from the spool file'
        _vigil_wk_set spool_file "$_su_spool_file"
    elif [ -f "$_su_statedir/locks/$job.$rid.timeout" ]; then
        # Stopped for max_runtime, and its worker went too.
        kind=timed_out
        _vigil_wk_set status timed_out
        _vigil_wk_set reason 'stopped after max_runtime; its worker exited without a final state'
    else
        kind=crashed
        _vigil_wk_set status crashed
        _vigil_wk_set reason "${why:-worker vanished}"
    fi
    _vigil_wk_set boot_id "$_ss_boot"
    _vigil_wk_set started_epoch "$_ss_started"
    _vigil_wk_set ended_epoch "$_su_epoch"
    mkdir -p "$_su_statedir/jobs"
    if [ -z "$apart" ] && ! _vigil_wk_write_state "$path" 2> /dev/null; then
        [ -z "$quarantined" ] || mv -f "$quarantined" "$path" 2> /dev/null
        _vigil_sup_log WARN "job $job: run $rid: its outcome ($kind) could not be written (a full disk?); it is concluded again at the next tick"
        return 1
    fi
    if [ -n "$quarantined" ]; then
        _vigil_sup_event "$job" state_corrupt 1 count
        _vigil_sup_log WARN "job $job: unreadable state file quarantined"
    fi
    # A run whose outcome the supervisor records was a run all the same: its
    # worker, which would have counted it, never got that far (14.2).
    [ "$kind" = finished ] || _vigil_sup_event "$job" runs 1 count
    case $kind in
        finished) _vigil_sup_log INFO "job $job: run $rid finished ($_su_spool_outcome), reconciled from its spool file" ;;
        timed_out)
            _vigil_sup_event "$job" timeouts 1 count
            _vigil_sup_log WARN "job $job: run $rid timed out"
            ;;
        crashed)
            _vigil_sup_event "$job" crashes 1 count
            _vigil_sup_log WARN "job $job: run $rid crashed: worker vanished without an outcome"
            _su_crashed="$_su_crashed $job"
            ;;
    esac
    return 0
}

# Accounts for job $1's latest run (11.3). Sets _su_active to running when a
# run is alive or launching, an abandon could not be made, or an uncertain run
# is held (on_uncertain wait or manual); else - (none, or replace).
# _su_heldrun is set when the job is held (11.4).
_vigil_sup_account() {
    local job=$1 f rid='' launch='' token='' lstate=none tstate=none boot=same epoch lboot proc=- aside='' recorded=1 held
    _su_active=-
    _su_heldrun=
    for f in "$_su_statedir/locks/$job".*.launch; do [ -e "$f" ] && { launch=$f; break; }; done
    _vigil_sup_read_state "$_su_statedir/jobs/$job.state"
    # A run that was uncertain under on_uncertain = replace, and beside which
    # another has been started since, is not the job's latest run any more:
    # it is set aside (11.4), accounted for apart, and its token is not the
    # one looked at here. A later run is there when the job has a launch
    # record or a token of another run, or its state file names another.
    _vigil_sup_rec_read "$job"
    [ "$_rr_policy" = replace ] && [ "$_rr_conclusion" = uncertain ] && aside=$_rr_run_id
    for f in "$_su_statedir/locks/$job".*.token; do
        [ -e "$f" ] || continue
        [ -n "$aside" ] && [ "${f##*/}" = "$job.$aside.token" ] && continue
        token=$f
        break
    done
    if [ -n "$aside" ]; then
        if { [ -n "$launch" ] && [ "${launch##*/}" != "$job.$aside.launch" ]; } || [ -n "$token" ] ||
            { { [ "$_ss" = running ] || [ "$_ss" = final ]; } && [ "$_ss_run_id" != "$aside" ]; }; then
            _vigil_sup_aside "$job" "$aside" || aside=''
        else
            # No run since: it is still the job's latest, and looked at as one.
            [ ! -e "$_su_statedir/locks/$job.$aside.token" ] || token="$_su_statedir/locks/$job.$aside.token"
            aside=''
        fi
    fi

    if [ -n "$launch" ]; then
        rid=${launch##*/$job.}
        rid=${rid%.launch}
        _vigil_sup_held "$launch"
        if [ "$_su_held" = yes ]; then
            lstate=held
        else
            epoch='' lboot=''
            while IFS= read -r f || [ -n "$f" ]; do
                case $f in
                    'launch_epoch '*) epoch=${f##* } ;;
                    'boot_id '*) lboot=${f##* } ;;
                esac
            done < "$launch"
            # An age that cannot be read is treated as past the grace: the run id
            # is looked for, and the launch is held while anything carries it.
            _vigil_sup_isnum "$epoch" || epoch=''
            # A launch from before a reboot can never be claimed: its worker went with the
            # machine.
            if [ -n "$lboot" ] && [ "$lboot" != "$_su_boot" ]; then
                lstate=prevboot
            elif [ -n "$epoch" ] && [ $((_su_epoch - epoch)) -lt "$VIGIL_LAUNCH_GRACE" ]; then
                lstate=young
            else
                lstate=old
                _vigil_sup_proc "$rid"
                proc=$_su_proc
            fi
        fi
    else
        if [ -n "$token" ]; then
            rid=${token##*/$job.}
            rid=${rid%.token}
            _vigil_sup_held "$token"
            case $_su_held in yes) tstate=held ;; no) tstate=free ;; *) tstate=free; proc=error ;; esac
            # A worker writes its final state, then lets go of the token: read
            # after, or a run ending just now looks crashed.
            [ "$tstate" = held ] || _vigil_sup_read_state "$_su_statedir/jobs/$job.state"
        else
            rid=$_ss_run_id
        fi
        # A readable state of an earlier run says nothing about this one.
        if [ "$_ss" != missing ] && [ "$_ss" != unreadable ] && [ "$_ss_run_id" != "$rid" ]; then
            _ss=missing
        fi
        if [ -n "$_ss_boot" ] && [ "$_ss_boot" != "$_su_boot" ] && [ "$_ss" != missing ]; then
            boot=changed
        fi
        if [ "$proc" = - ] && [ "$tstate" != held ] && [ "$boot" = same ]; then
            if [ "$tstate" != none ] || [ "$_ss" = running ] || [ "$_ss" = unreadable ]; then
                _vigil_sup_proc "$rid"
                proc=$_su_proc
            fi
        fi
    fi

    _vigil_sup_spool "$job" "$rid"
    # Everything above only gathers evidence. The verdict is the table of 11.3,
    # kept in one place in recovery.sh.
    vigil_recovery_conclude "$lstate" "$tstate" "$proc" "$boot" "$_ss" "$_su_spool"
    local reason='' rec="$_su_statedir/recovery/$job.recovery" hold=0
    if [ "$VIGIL_RECOVERY" = alive ] && [ "$_ss" = running ] && [ -n "$_ss_deadline" ] &&
        [ "$_su_epoch" -ge "$_ss_deadline" ]; then
        if ! _vigil_sup_timeout "$job" "$rid" "$token"; then
            # The run may have ended since this tick looked: its worker sent the
            # KILL after grace, recorded the run and let go of the token. Then it
            # is left alone, and the next tick concludes it from its final state
            # (backlog 60). Otherwise: never kill what cannot be proven to be the
            # run's (VIGIL-007).
            _su_held=error
            [ -z "$token" ] || _vigil_sup_held "$token"
            if [ "$_su_held" != no ]; then
                VIGIL_RECOVERY=uncertain
                reason="past max_runtime, but its job process cannot be proven to be the run's"
            fi
        fi
    fi
    if [ "$VIGIL_RECOVERY" = uncertain ] && [ -z "$reason" ]; then
        reason='its liveness cannot be established: a probe failed or the evidence conflicts'
    fi

    # Uncertain runs (11.4): a supervisor-owned recovery record holds the job,
    # survives restarts, and is resolved by the evidence or by vigil resolve.
    _vigil_sup_rec_read "$job"
    # The record of a run set aside is that run's, not this one's.
    if [ -n "$aside" ]; then
        _rr_run_id='' _rr_conclusion='' _rr_reason='' _rr_first='' _rr_policy='' _rr_resolved_by='' _rr_resolved_at=''
    fi
    if [ "$VIGIL_RECOVERY" = uncertain ] && [ -n "$aside" ]; then
        # One run is started beside an uncertain one, never a third beside
        # two: this one holds the job, as wait does, until the run set aside
        # is over or resolved (11.4). The record stays that run's, so this
        # hold is made from the evidence at every tick, and said once by
        # each supervisor process.
        case " ${_su_too_said-} " in
            *" $job.$rid "*) ;;
            *)
                _su_too_said="${_su_too_said-} $job.$rid"
                _vigil_sup_log WARN "job $job: run $rid is uncertain too ($reason), while run $aside, replaced before it, still is: the job is held until that one is over or resolved (on_uncertain = replace starts one run beside an uncertain one, not a third)"
                ;;
        esac
        _su_uncertain="$_su_uncertain$job: run $rid is uncertain too ($reason); held until run $aside, replaced before it, is over or resolved"$'\n'
        _su_active=running
        _su_heldrun=uncertain
        return 0
    fi
    if [ "$VIGIL_RECOVERY" = uncertain ]; then
        if [ -n "$_rr_resolved_at" ] && [ "$_rr_run_id" = "$rid" ]; then
            _vigil_sup_resolve "$job" "$rid" "$token" || _vigil_sup_unwritten "$job" "$rid"
            return 0
        fi
        _vigil_sup_policy "$job"
        [ "$_rr_run_id" = "$rid" ] || _rr_first=''
        [ -n "$_rr_first" ] || _vigil_sup_log WARN "job $job: run $rid is uncertain ($reason); holding it, killing nothing (on_uncertain = $_su_policy)"
        _vigil_sup_rec_write "$job" "$rid" uncertain "$reason" "$_su_policy" || recorded=''
        _su_uncertain="$_su_uncertain$job: $reason"$'\n'
        _vigil_sup_event "$job" uncertain 1 gauge
        # Not recorded, not replaced (21): once a run has been started
        # beside this one, the record is all that tells the two apart.
        if [ "$_su_policy" = replace ] && [ -n "$recorded" ]; then
            _su_replacing="$_su_replacing $job"
            _su_asides="$_su_asides $job/$rid"
        else
            _su_active=running
            _su_heldrun=uncertain
        fi
        return 0
    fi
    if [ -n "$_rr_run_id" ]; then
        if [ "$_rr_policy" = manual ] && [ -z "$_rr_resolved_at" ]; then
            # The evidence cleared; the run is concluded below, but the job
            # stays held until an operator confirms it (11.4).
            hold=1
        else
            [ -n "$_rr_resolved_at" ] && _vigil_sup_log INFO "job $job: hold on run $_rr_run_id released, resolved by $_rr_resolved_by"
            rm -f "$rec" "$_su_statedir/recovery/$job.resolved"
        fi
    fi

    case $VIGIL_RECOVERY in
        alive | launching)
            _su_active=running
            # Orphaned (11.3): the token is held, so the run lives, but its
            # worker is gone: its job, which inherited fd 9, still runs. No
            # replacement while it does. A worker's process id taken by another
            # process since only hides this report.
            if [ "$VIGIL_RECOVERY" = alive ] && [ "$tstate" = held ] && [ "$_ss" = running ]; then
                case $_ss_worker_pid in
                    '' | *[!0-9]*) ;;
                    *)
                        if ! kill -0 "$_ss_worker_pid" 2>/dev/null && [ "$_ss_worker_pid" = "$_ss_job_pid" ]; then
                            # Vigil's own worker is its own job: what lives on is
                            # something it started.
                            _su_orphaned="$_su_orphaned$job: run $rid, its worker (pid $_ss_worker_pid) is gone, but processes it started still hold the run, so it is not started again until they end"$'\n'
                        elif ! kill -0 "$_ss_worker_pid" 2>/dev/null; then
                            _su_orphaned="$_su_orphaned$job: run $rid, its worker (pid $_ss_worker_pid) is gone; its job (pid $_ss_job_pid) still runs, so it is not started again until it ends"$'\n'
                        fi
                        ;;
                esac
            fi
            ;;
        abandon)
            # Abandon by renaming the launch record: only one of this and the
            # worker's claim can succeed (11.2).
            if mv "$launch" "${launch%.launch}.abandoned" 2>/dev/null; then
                rm -f "${launch%.launch}.abandoned"
                _vigil_sup_event "$job" abandoned_launches 1 count
                _vigil_sup_log WARN "job $job: launch $rid abandoned: its worker never claimed it"
            else
                _su_active=running
            fi
            ;;
        finished | crashed)
            if [ "$_ss" != final ]; then
                [ "$VIGIL_RECOVERY" = finished ] || _su_spool_outcome=''
                if ! _vigil_sup_record "$job" "$rid" "$VIGIL_RECOVERY"; then
                    # Not written, not concluded (21): its token and marker
                    # stay, and with them its events (4.5), so the next tick
                    # finds what this one found.
                    _vigil_sup_unwritten "$job" "$rid"
                    return 0
                fi
            fi
            [ -n "$token" ] && rm -f "$token"
            rm -f "$_su_statedir/locks/$job.$rid.timeout"
            ;;
    esac
    if [ "$hold" -eq 1 ]; then
        # The run the job is held for is the one just accounted for, or one
        # that was set aside and has been concluded (11.4): that one keeps
        # how it ended, whatever the job's latest run is doing.
        held=$VIGIL_RECOVERY
        [ "$_rr_run_id" = "$rid" ] || held=$_rr_conclusion
        case $held in
            alive | launching) ;;
            *)
                _vigil_sup_rec_write "$job" "$_rr_run_id" "$held" "$_rr_reason" manual
                _su_heldrun=manual
                ;;
        esac
        _su_active=running
        _su_uncertain="$_su_uncertain$job: run $_rr_run_id $held; held until vigil resolve (on_uncertain = manual)"$'\n'
        _vigil_sup_event "$job" uncertain 1 gauge
    fi
}

# Reads job $1's recovery record (11.4) and any resolution vigil resolve
# left beside it. Sets _rr_run_id (empty when there is none), _rr_conclusion,
# _rr_reason, _rr_first, _rr_policy, _rr_resolved_by and _rr_resolved_at.
_vigil_sup_rec_read() {
    local line key value f
    _rr_run_id='' _rr_conclusion='' _rr_reason='' _rr_first='' _rr_policy='' _rr_resolved_by='' _rr_resolved_at=''
    for f in "$_su_statedir/recovery/$1.recovery" "$_su_statedir/recovery/$1.resolved"; do
        [ -f "$f" ] || continue
        while IFS= read -r line || [ -n "$line" ]; do
            case $line in *' = '* | *' =') ;; *) continue ;; esac
            key=${line%%=*}
            key=${key%"${key##*[! ]}"}
            value=${line#*=}
            value=${value# }
            case $key in
                run_id) _rr_run_id=$value ;;
                conclusion) _rr_conclusion=$value ;;
                reason) _rr_reason=$value ;;
                first_seen) _rr_first=$value ;;
                policy) _rr_policy=$value ;;
                resolved_by) _rr_resolved_by=$value ;;
                resolved_at) _rr_resolved_at=$value ;;
            esac
        done < "$f"
    done
}

# Writes job $1's recovery record: run $2, conclusion $3, reason $4, policy
# $5, keeping first_seen and any resolution.
_vigil_sup_rec_write() {
    local f="$_su_statedir/recovery/$1.recovery" text
    mkdir -p "$_su_statedir/recovery"
    printf -v text '[recovery]\njob          = %s\nrun_id       = %s\nconclusion   = %s\nreason       = %s\nfirst_seen   = %s\nlast_checked = %s\npolicy       = %s\nresolved_by  = %s\nresolved_at  = %s\n' \
        "$1" "$2" "$3" "$4" "${_rr_first:-$_su_epoch}" "$_su_epoch" "$5" "$_rr_resolved_by" "$_rr_resolved_at"
    # Not written, the hold is still made, from the evidence, at every tick:
    # only what the record keeps between ticks is lost (first_seen). Returns
    # 1 then: under replace, nothing is started beside a run with no record.
    _vigil_sup_put "job $1: its recovery record" "$f" "$text"
}

# Job $1's on_uncertain policy (6.6). Result in _su_policy.
_vigil_sup_policy() {
    local i=0
    _su_policy=wait
    vigil_config_effective "$1"
    while [ "$i" -lt "${#VIGIL_EFF_KEY[@]}" ]; do
        [ "${VIGIL_EFF_KEY[$i]}" = on_uncertain ] && _su_policy=${VIGIL_EFF_VALUE[$i]}
        i=$((i + 1))
    done
}

# Run $2 of job $1 is over, and its outcome could not be written (21): the
# job is held, as for an uncertain run, until a tick can write it. A new run
# started meanwhile would write the job's one state file over the outcome
# that is still to be recorded.
_vigil_sup_unwritten() {
    _su_active=running
    _su_heldrun=unwritten
    _su_uncertain="$_su_uncertain$1: run $2 is over, but its outcome could not be written; held until it can be"$'\n'
    _vigil_sup_event "$1" uncertain 1 gauge
}

# Run $2 of job $1 was uncertain, and under on_uncertain = replace a run has
# been started beside it since (11.4): it is set aside. The job's state file
# is the later run's, so nothing of this one is derived again: it stays
# uncertain, and is reported at every tick, for as long as its token is
# held or a process carries its run id, or either cannot be told. Then it is
# over, and is concluded without the state file. vigil resolve concludes it
# sooner. Nothing is killed. Uses the record and the state just read (_rr_*,
# _ss*). Returns 0 while it stays set aside, 1 once it has been concluded.
# The job's on_uncertain is read at every tick, as for any uncertain run: no
# longer replace, it holds the job while this run is uncertain, and manual
# keeps it held once the run is over, until vigil resolve.
_vigil_sup_aside() {
    local job=$1 rid=$2 token="$_su_statedir/locks/$1.$2.token" over='' how
    _vigil_sup_policy "$job"
    if [ -n "$_rr_resolved_at" ]; then
        over=resolved
    else
        _vigil_sup_held "$token"
        if [ "$_su_held" = no ]; then
            _vigil_sup_proc "$rid"
            [ "$_su_proc" != no ] || over=evidence
        fi
    fi
    # The state file can still be this run's for a moment: the run started
    # beside it has not written its own yet. Nothing is concluded then, or
    # the conclusion and that run's first write would cross in the one file:
    # the next tick finds the later run's state, or, that run never having
    # started, this one as the job's latest again.
    if [ "$_ss" = running ] && [ "$_ss_run_id" = "$rid" ]; then over=''; fi
    if [ -z "$over" ]; then
        # The record keeps saying replace: that is what says this run was
        # set aside, whatever the job's setting is by now.
        _vigil_sup_rec_write "$job" "$rid" uncertain "$_rr_reason" replace
        _su_uncertain="$_su_uncertain$job: $_rr_reason"$'\n'
        _vigil_sup_event "$job" uncertain 1 gauge
        if [ "$_su_policy" = replace ]; then
            _su_replacing="$_su_replacing $job"
            _su_asides="$_su_asides $job/$rid"
        else
            _su_active=running
            _su_heldrun=uncertain
        fi
        return 0
    fi
    _vigil_sup_spool "$job" "$rid"
    if [ "$_ss" = final ] && [ "$_ss_run_id" = "$rid" ]; then
        how=$_ss_status
    elif [ ! -e "$token" ]; then
        # A worker removes its token as the last thing it does (4.3): this
        # one ended its run itself, and counted it in its own events. It
        # did not write its state over the later run's (12.3).
        how='ended by its worker'
    elif [ "$_su_spool" = yes ]; then
        # Its token is still there, so its events are too (4.5).
        how="$_su_spool_outcome, by its events"
    else
        # No outcome anywhere: crashed, or timed out, counted and said as
        # for any run, and not written.
        how=crashed
        [ ! -f "$_su_statedir/locks/$job.$rid.timeout" ] || how='timed out'
        _su_spool_outcome=''
        _vigil_sup_record "$job" "$rid" crashed '' apart
    fi
    rm -f "$token" "$_su_statedir/locks/$job.$rid.timeout" "$_su_statedir/recovery/$job.resolved"
    if [ "$over" = resolved ]; then
        rm -f "$_su_statedir/recovery/$job.recovery"
        _vigil_sup_log INFO "job $job: uncertain run $rid concluded, resolved by $_rr_resolved_by"
    elif [ "$_su_policy" = manual ]; then
        # The job is manual by now: its record stays, as a manual one, and
        # holds the job from here until vigil resolve.
        case $how in crashed | 'timed out') how=crashed ;; *) how=finished ;; esac
        _vigil_sup_rec_write "$job" "$rid" "$how" "$_rr_reason" manual
        _vigil_sup_log INFO "job $job: uncertain run $rid is over ($how); the job is held until vigil resolve (on_uncertain = manual)"
    else
        rm -f "$_su_statedir/recovery/$job.recovery"
        _vigil_sup_log INFO "job $job: uncertain run $rid is over ($how); the job's runs are no longer possible duplicates"
    fi
    return 1
}

# An operator confirmed with vigil resolve that uncertain run $2 of job $1
# is over: record it as such and release the hold. Nothing is killed.
# Returns 1, with everything left as it was, when its outcome could not be
# written.
_vigil_sup_resolve() {
    local job=$1 rid=$2 token=$3
    if [ "$_ss" != final ]; then
        if [ "$_su_spool" = yes ]; then
            _vigil_sup_record "$job" "$rid" finished || return 1
        else
            _su_spool_outcome=''
            _vigil_sup_record "$job" "$rid" crashed "concluded by vigil resolve ($_rr_resolved_by)" || return 1
        fi
    fi
    [ -n "$token" ] && rm -f "$token"
    rm -f "$_su_statedir/locks/$job.$rid.timeout" "$_su_statedir/recovery/$job.recovery" "$_su_statedir/recovery/$job.resolved"
    _vigil_sup_log INFO "job $job: uncertain run $rid concluded, resolved by $_rr_resolved_by"
    # Concluded, whether or not the log could be written.
    return 0
}

# Queues one event of job $1 (or the supervisor's own when $1 is empty):
# name suffix $2, value $3, type $4.
_vigil_sup_event() {
    local tags=$_su_tags name
    if [ -n "$1" ]; then
        name=$(_vigil_sup_metric "$1").$2
        tags="$tags job=$1"
        # A job's state gauges, raised this tick: lowered with a 0 once they
        # are not (_vigil_sup_lower).
        case $4:$2 in
            gauge:running | gauge:uncertain | gauge:file_missing | gauge:invalid_config)
                [ "$3" = 0 ] || _su_raised="$_su_raised $2:$1"
                ;;
        esac
    else
        name=vigil.supervisor.$2
    fi
    _su_events[${#_su_events[@]}]="$_su_epoch $name $3 $4 $tags"
}

# A job's metric_name (6.6): the key, else the job id.
_vigil_sup_metric() {
    _vigil_wk_get "job.$1" metric_name "$1"
    printf '%s' "$_vw_value"
}

# A job's state gauges (running, uncertain, file_missing, invalid_config)
# raised last tick and not this one are sent once as 0, so a backend that
# keeps a gauge's last value, as the file does, does not keep the 1 (14.2).
# Those raised are kept in state/gauges.raised, so a supervisor that
# restarts still lowers them; with none kept, the first tick lowers every
# configured job's.
_vigil_sup_lower() {
    local s w g f="$_su_statedir/gauges.raised"
    if [ -z "${_su_lowered-}" ]; then
        _su_lowered=1
        _su_raised_last=''
        if [ -f "$f" ]; then
            read -r _su_raised_last < "$f" || :
        else
            s=0
            while [ "$s" -lt "${#VIGIL_CFG_SEC_NAME[@]}" ]; do
                case ${VIGIL_CFG_SEC_NAME[$s]} in
                    job.*) for g in running uncertain file_missing invalid_config; do _su_raised_last="$_su_raised_last $g:${VIGIL_CFG_SEC_NAME[$s]#job.}"; done ;;
                esac
                s=$((s + 1))
            done
        fi
    fi
    for w in $_su_raised_last; do
        _vigil_sup_contains "$_su_raised" "$w" || _vigil_sup_event "${w#*:}" "${w%%:*}" 0 gauge
    done
    if [ "$_su_raised" != "$_su_raised_last" ] || [ ! -f "$f" ]; then
        # Not written, a supervisor that restarts lowers every job's again.
        _vigil_wk_put "$f" "$_su_raised"$'\n'
    fi
    _su_raised_last=$_su_raised
}

# jobs.log's line (13.2) for job $1, its run accounted active: its PID, how
# long it has run, and how long until max_runtime; a run whose worker has
# not written its state yet is starting. A job held after its run ended,
# for vigil resolve, is shown under UNCERTAIN only, and is not a worker.
_vigil_sup_show_running() {
    local sl i
    [ -n "$_su_heldrun" ] && [ "$_ss" != running ] && return 0
    # A run that is over, whose outcome is still to be written: not a
    # worker either, whatever its state file still says.
    [ "$_su_heldrun" = unwritten ] && return 0
    _su_running=$((_su_running + 1))
    sl="$1: starting"
    if [ -n "$_ss_started" ] && [ "$_ss" = running ]; then
        # The tick's time is read once, at its start, and a run
        # launched by the last tick can start after it: never below 0.
        i=$((_su_epoch - _ss_started))
        [ "$i" -ge 0 ] || i=0
        _vigil_sup_event "$1" running "$i" gauge
        sl="$1:"
        [ -n "$_ss_job_pid" ] && sl="$sl pid $_ss_job_pid,"
        sl="$sl running for ${i}s"
        if [ -n "$_ss_deadline" ]; then
            i=$((_ss_deadline - _su_epoch))
            if [ "$i" -gt 0 ]; then sl="$sl, max_runtime in ${i}s"; else sl="$sl, past max_runtime"; fi
        fi
    fi
    _su_status_running="$_su_status_running$sl$2"$'\n'
}

# The jobs with a run Vigil still answers for, but which this tick did not
# account for: removed from the configuration, or invalid in it, since the
# run started. Each is accounted for until its run ends, so it is still held
# to its max_runtime, and its outcome recorded. Vigil's own workers are
# accounted for apart. Printed one to a line.
_vigil_sup_leftover() {
    local f j seen=" $1 "
    for f in "$_su_statedir"/locks/*.launch "$_su_statedir"/locks/*.token "$_su_statedir"/recovery/*.recovery "$_su_statedir"/jobs/*.state; do
        [ -e "$f" ] || continue
        j=${f##*/}
        j=${j%%.*}
        case $j in vigil_* | '') continue ;; esac
        case $seen in *" $j "*) continue ;; esac
        case $f in
            *.state) grep '^status *= *running *$' "$f" > /dev/null 2>&1 || continue ;;
        esac
        seen="$seen$j "
        printf '%s\n' "$j"
    done
}

# Loads the configuration when it changed. An invalid configuration is
# rejected and the last valid one stays active (16.3): in state/config.valid,
# or with sources, the one state/config.active names (16.5). Returns 1 when
# there is no valid configuration at all.
_vigil_sup_config() {
    local sum damaged=''
    # Compared by content, not modification time, so a change saved within the
    # same second is still seen.
    sum=$(cksum < "$_su_root/config/vigil.config" 2>/dev/null)
    if [ "$sum" != "${_su_cfgsum-}" ]; then
        _su_cfgsum=$sum
        _vw_root=$_su_root
        _vw_job=-
        if ! vigil_config_parse "$_su_root/config/vigil.config" || ! vigil_config_validate; then
            _su_error='the configuration has errors; run vigil precheck'
            # Every problem, each on its own line (16.3).
            _su_report=$(vigil_config_report)
            [ -n "${_su_mode-}" ] || return 1
            _vigil_sup_log ERROR "configuration rejected, the last valid one stays active: $_su_error"
            while IFS= read -r _su_line; do
                [ -n "$_su_line" ] && _vigil_sup_log ERROR "  $_su_line"
            done <<EOF_REPORT
$_su_report
EOF_REPORT
            _su_reload_failed=1
            if [ "$_su_mode" = fetch ]; then
                _su_actsum=-
            else
                vigil_config_parse "$_su_valid" && vigil_config_validate
                return 0
            fi
        else
            _su_reload_failed=0
            _vigil_wk_dir vigil state_dir state
            # The state directory is the one the supervisor started with: its
            # lock is there (12.4), and so are the tokens of the runs in
            # progress. Moving to another while it runs would lose sight of
            # them and start their jobs again beside them, so a state_dir
            # changed in the configuration waits for the next start, and is
            # said once (V-07).
            if [ -z "${_su_statedir-}" ]; then
                _su_statedir=$_vw_dir
            elif [ "$_vw_dir" != "$_su_statedir" ] && [ "$_vw_dir" != "${_su_statedir_said-}" ]; then
                _su_statedir_said=$_vw_dir
                _vigil_sup_log WARN "state_dir is now $_vw_dir in the configuration: it takes effect when Vigil is next started; until then the state stays in $_su_statedir"
            fi
            if vigil_fetch_mode; then
                # What the fetcher last saw of this file tells whether it
                # must look again.
                _su_mode=fetch
                _su_local=$(_vigil_fetch_digest < "$_su_root/config/vigil.config")
                _su_actsum=-
                # Its settings apply while nothing runs (below), until a
                # valid file replaces it: kept, as it was validated, so a
                # rejected edit's never apply. They did: the file was read
                # again for them, and it was the one just rejected
                # (Vigil-Lean, Reload.lean).
                mkdir -p "$_su_statedir"
                if cp "$_su_root/config/vigil.config" "$_su_statedir/config.local.tmp.$$" 2> /dev/null &&
                    [ "$({ cksum < "$_su_statedir/config.local.tmp.$$"; } 2> /dev/null)" = "$sum" ]; then
                    _su_pointer=$(cat "$_su_statedir/config.local.tmp.$$")
                else
                    # Saved again since: read again at the next tick.
                    _su_cfgsum=''
                fi
                rm -f "$_su_statedir/config.local.tmp.$$"
            else
                _su_mode=local
                _su_waiting=0
                _su_first=0
                # This copy is the newest valid configuration again: nothing
                # fetched has been in force since it was made (see below).
                rm -f "$_su_statedir/config.fetched"
                # Nor is anything fetched in force any more, and the
                # activation records go too. They stayed, and a source
                # added again later brought back the configuration last
                # fetched, however old, until its first fetch, where the
                # local one that was in force stays (16.5, backlog 86).
                rm -f "$_su_statedir/config.active" "$_su_statedir/config.previous"
                _su_local=$(_vigil_fetch_digest < "$_su_root/config/vigil.config")
                # A purely local configuration has a revision too (16.5).
                _su_revision=$(printf 'config %s\n' "$(_vigil_fetch_digest < "$_su_root/config/vigil.config")" | _vigil_fetch_digest)
                _su_revision=${_su_revision:0:12}
                _su_valid="$_su_statedir/config.valid"
                mkdir -p "$_su_statedir"
                vigil_config_history "$_su_statedir" "$_su_revision"
                # Kept so a later bad edit falls back to this copy while the supervisor runs.
                # At startup there is nothing to fall back to: a bad file stops it there.
                # Kept only when it is still what was validated: an edit
                # saved in between was copied unvalidated, and a later
                # rejected edit fell back to it, into force (Vigil-Lean,
                # Reload.lean). Then the file is read again at the next
                # tick, and runs launched meanwhile validate the local file
                # themselves (4.3).
                _su_validok=0
                if cp "$_su_root/config/vigil.config" "$_su_valid.tmp.$$" &&
                    [ "$({ cksum < "$_su_valid.tmp.$$"; } 2> /dev/null)" = "$sum" ]; then
                    mv -f "$_su_valid.tmp.$$" "$_su_valid" && _su_validok=1
                else
                    rm -f "$_su_valid.tmp.$$"
                    _su_cfgsum=''
                fi
                _vigil_sup_settings
                _vigil_sup_log INFO "configuration loaded"
                return 0
            fi
        fi
    fi
    [ "$_su_mode" = fetch ] || return 0
    sum=$({ cksum < "$_su_statedir/config.active"; } 2>/dev/null)
    # The same record as at the last tick. The stored copy it names is
    # looked at all the same: it can be damaged after it was loaded, and
    # every worker reads it (16.5, backlog 83). One that is no longer what
    # was loaded is read again below, where it is checked against its name.
    if [ "$sum" = "$_su_actsum" ]; then
        [ -n "${_su_actck-}" ] || return 0
        [ "$({ cksum < "$VIGIL_ACT_CONFIG"; } 2>/dev/null)" != "$_su_actck" ] || return 0
    fi
    _su_actsum=$sum
    _su_actck=''
    _su_copy_why=''
    if vigil_active_read "$_su_statedir" && vigil_config_parse "$VIGIL_ACT_CONFIG" && vigil_config_validate; then
        _su_waiting=0
        _su_first=0
        _su_damaged=''
        _su_actck=$({ cksum < "$VIGIL_ACT_CONFIG"; } 2>/dev/null)
        # A fetched configuration has been in force: the last valid local one
        # is from before it, and is never gone back to (below).
        [ -e "$_su_statedir/config.fetched" ] || : > "$_su_statedir/config.fetched"
        _vigil_sup_settings
        if [ "$VIGIL_ACT_REVISION" != "${_su_revision-}" ]; then
            _su_revision=$VIGIL_ACT_REVISION
            _vigil_sup_log INFO "configuration revision $_su_revision loaded ($VIGIL_ACT_ORIGIN)"
            vigil_config_history "$_su_statedir" "$_su_revision"
        fi
    else
        VIGIL_ACT_SRC=() VIGIL_ACT_FILE=() VIGIL_ACT_ENTRY=() VIGIL_ACT_SHA=()
        # A stored configuration that is gone, or is not the one its record
        # names (a power cut can leave it empty or cut short, 24), is never
        # loaded: the record is as unusable as a lost one (16.5). It is
        # looked at again at every tick, so a copy written again, or one
        # that was only misread, is loaded at the next. The first time, and
        # again when the local file changes (what follows depends on it), it
        # is said, below, where the log's directory is known, and a fetch is
        # made due now, not at a source's next check: the fetcher writes the
        # copy again. Its revision is logged again when it is loaded.
        if [ -n "$VIGIL_ACT_WHY" ]; then
            _su_actsum=-
            _su_copy_why=$VIGIL_ACT_WHY
            [ "${_su_damaged-}" != "$_su_cfgsum $VIGIL_ACT_CONFIG $VIGIL_ACT_WHY" ] || return 0
            _su_damaged="$_su_cfgsum $VIGIL_ACT_CONFIG $VIGIL_ACT_WHY"
            damaged="the stored configuration $VIGIL_ACT_CONFIG is $VIGIL_ACT_WHY: nothing of it runs until a fetch has written it again"
            rm -f "$_su_statedir/fetch.next"
            _su_revision=''
        else
            _su_damaged=''
        fi
        # Nothing fetched yet. Where a local configuration was valid and in
        # force before a source was added, it stays in force until the first
        # fetch has brought everything the new one needs: a source that
        # cannot be reached must not stop what was running (16.5, VIGIL-010).
        # Not once a fetched configuration has been in force: the local copy
        # is then from before it, however old, and nothing runs until the
        # sources answer.
        if [ ! -e "$_su_statedir/config.fetched" ] && [ -f "$_su_statedir/config.valid" ] &&
            vigil_config_parse "$_su_statedir/config.valid" && vigil_config_validate && ! vigil_fetch_mode; then
            _su_waiting=0
            _su_first=1
            _su_valid="$_su_statedir/config.valid"
            _su_revision=$(printf 'config %s\n' "$(_vigil_fetch_digest < "$_su_valid")" | _vigil_fetch_digest)
            _su_revision=${_su_revision:0:12}
            _vigil_sup_settings
            [ -z "$damaged" ] || _vigil_sup_log ERROR "$damaged"
            _vigil_sup_log INFO "waiting for the first fetch from the configuration's sources: the last valid configuration stays active until then"
            return 0
        fi
        # No such configuration: no job runs until everything it needs is
        # present and verified.
        _su_waiting=1
        _su_first=0
        # Under the settings of the last valid local file, as it was
        # validated: never those of an edit since, rejected or not yet
        # read (above).
        if [ -n "${_su_pointer+set}" ] &&
            printf '%s\n' "$_su_pointer" > "$_su_statedir/config.local.tmp.$$" 2> /dev/null; then
            vigil_config_parse "$_su_statedir/config.local.tmp.$$"
        else
            vigil_config_parse "$_su_root/config/vigil.config"
        fi
        rm -f "$_su_statedir/config.local.tmp.$$"
        vigil_config_validate
        _vigil_sup_settings
        # A copy that cannot be used is not a first fetch awaited: what is
        # said of it says what is awaited too.
        if [ -n "$damaged" ]; then
            _vigil_sup_log ERROR "$damaged"
        else
            _vigil_sup_log INFO "waiting for the first fetch from the configuration's sources"
        fi
    fi
}

# The settings of the active configuration; the state directory is always
# the local file's.
_vigil_sup_settings() {
    _vigil_wk_dir log dir logs
    _su_logdir=$_vw_dir
    _vigil_wk_dir spool dir spool
    _su_spooldir=$_vw_dir
    _vigil_wk_get vigil instance vigil
    _su_instance=$_vw_value
    _vigil_wk_get scheduler tick 60s
    # In base 10 whatever its digits: bash reads 08 as octal, and a number
    # it cannot read ends the script (V-03).
    _vigil_sched_dur "$_vw_value"
    _su_tick=$_vs_dur

    # Tags of every supervisor event: host, os, instance, then [tags].
    _su_tags="host=$_vw_host os=$_vw_os instance=$_su_instance"
    local i=0
    vigil_config_section tags
    if [ "$VIGIL_CFG_SEC" -ge 0 ]; then
        i=${VIGIL_CFG_SEC_FIRST[$VIGIL_CFG_SEC]}
        while [ "$i" -lt $((VIGIL_CFG_SEC_FIRST[VIGIL_CFG_SEC] + VIGIL_CFG_SEC_COUNT[VIGIL_CFG_SEC])) ]; do
            _su_tags="$_su_tags ${VIGIL_CFG_KEY[$i]}=${VIGIL_CFG_VALUE[$i]}"
            i=$((i + 1))
        done
    fi
}

# Runs waiting for a slot survive a restart (8): a job's cursor has already
# moved past them, so nothing else would bring them back. Keeps only jobs
# the active configuration still names.
_vigil_sup_queue_load() {
    local line job key
    _su_restored=1
    [ -f "$_su_statedir/pending" ] || return 0
    while IFS= read -r line || [ -n "$line" ]; do
        key=${line%%=*}
        for job in ${line#*=}; do
            vigil_config_section "job.$job"
            [ "$VIGIL_CFG_SEC" -ge 0 ] || continue
            case $key in
                pending) _vigil_sup_contains "$_su_pending" "$job" || _su_pending="$_su_pending $job" ;;
                queued) _vigil_sup_contains "$_su_queued" "$job" || _su_queued="$_su_queued $job" ;;
            esac
        done
    done < "$_su_statedir/pending"
}

# Saved before this tick's runs start, so it never names one of them: a
# crash after a launch then cannot start a held run a second time (backlog
# 58). The runs about to start are not saved: one a crash stops before its
# launch is lost, never run twice. The pending= line stays for files written
# before.
_vigil_sup_queue_save() {
    local f="$_su_statedir/pending"
    case $_su_queued in
        # Not written, the held runs are still started by this supervisor;
        # one that restarts meanwhile does not know of them.
        *[![:space:]]*) _vigil_sup_put 'the runs held for a slot' "$f" "pending="$'\n'"queued=$_su_queued"$'\n' ;;
        *) rm -f "$f" ;;
    esac
}

# A job's script: its cached copy when its file comes from a source, else
# its local file, resolved against the root as the worker resolves it
# (6.4). Returns 1 when it is missing (FILE MISSING, 16.3); sets
# _su_script (empty for a local file) otherwise.
_vigil_sup_script() {
    _su_script=''
    if [ "$_su_mode" = fetch ]; then
        _vigil_wk_get "job.$1" source ''
        if [ -n "$_vw_value" ]; then
            local src=$_vw_value
            _vigil_wk_get "job.$1" file ''
            vigil_active_script "$src" "$_vw_value" && [ -f "$_va_path" ] || return 1
            _su_script=$_va_path
            return 0
        fi
    fi
    _vigil_wk_get "job.$1" file ''
    [ -n "$_vw_value" ] || return 0
    _vigil_cmd_path "$_vw_value" posix "$_su_root"
    [ -f "$_vc_path" ]
}

# Whether the fetcher should run: when no fetch has been made, when the
# local file changed since the last, or when a source is due (16.5).
_vigil_sup_fetch_due() {
    local line next='' local=''
    [ -f "$_su_statedir/fetch.next" ] || return 0
    while IFS= read -r line; do
        case $line in
            'next_epoch = '*) next=${line#*= } ;;
            'local = '*) local=${line#*= } ;;
        esac
    done < "$_su_statedir/fetch.next"
    _vigil_sup_isnum "$next" || next=''
    [ "$local" != "$_su_local" ] && return 0
    [ -z "$next" ] || [ "$_su_epoch" -ge "$next" ]
}

# Whether anything is left of sources the configuration no longer has,
# where it is local again: the fetcher is started until it has forgotten
# them. It was not started any more, and the last source taken out left
# its cache and its state for good (16.5, backlog 86).
_vigil_sup_fetch_left() {
    local f
    for f in "$_su_statedir"/sources/*.state "$_su_root"/cache/*; do
        [ -e "$f" ] && return 0
    done
    return 1
}

# Whether the forwarder should run: at each check_every, once any backoff is
# over, when a log has grown since its last run (13.4.3).
_vigil_sup_logs_due() {
    local line checked=0 next=0 total=''
    if [ -f "$_su_statedir/logs/forwarder.state" ]; then
        while IFS= read -r line; do
            case $line in
                'checked_epoch = '*) checked=${line#*= } ;;
                'next_try = '*) next=${line#*= } ;;
                'total = '*) total=${line#*= } ;;
            esac
        done < "$_su_statedir/logs/forwarder.state"
        _vigil_sup_isnum "$checked" || checked=0
        _vigil_sup_isnum "$next" || next=0
    fi
    _vigil_wk_get log_forward check_every 30s
    _vigil_wk_secs "$_vw_value"
    [ "$_su_epoch" -ge $((checked + _vw_secs)) ] || return 1
    [ "$_su_epoch" -ge "$next" ] || return 1
    vigil_logs_total "$_su_logdir"
    [ "$_vl_total" != "$total" ]
}

# Whether job $1 is INVALID in the active configuration.
_vigil_sup_invalid() {
    local i=0
    while [ "$i" -lt "${#VIGIL_VAL_KIND[@]}" ]; do
        if [ "${VIGIL_VAL_KIND[$i]}" = INVALID ] && [ "${VIGIL_VAL_JOB[$i]}" = "$1" ]; then
            _su_invalid_msg=${VIGIL_VAL_MSG[$i]}
            return 0
        fi
        i=$((i + 1))
    done
    return 1
}

# Starts a launched run as a detached worker: it outlives this process
# (4.3), and nothing ties it to the supervisor's terminal or signals.
# Returns 1 when its launch record could not be written, and 2 when another
# run of the job was being started at the same moment and this one gave way
# (8): nothing is started in either case.
_vigil_sup_start() {
    local job=$1 rid text only=''
    # Between the tick's look at the job and its launch record: where a run
    # vigil run starts meanwhile is seen only by the launch (8).
    case $job in vigil_*) ;; *) vigil_fault launch.before_record ;; esac
    _su_seq=$((_su_seq + 1))
    # The time, this process and a counter: unique even for two launches in the
    # same second.
    rid="$(date -u '+%Y%m%dT%H%M%SZ')-$$-$_su_seq"
    mkdir -p "$_su_statedir/locks"
    printf -v text '[launch]\njob           = %s\nrun_id        = %s\nboot_id       = %s\nlaunch_epoch  = %s\n' \
        "$job" "$rid" "$_su_boot" "$_su_epoch"
    # The configuration and script the run uses (16.3, 16.5), whatever
    # is saved or activated while it runs.
    if [ "$_su_mode" = fetch ] && [ "${_su_first-0}" = 1 ] && [ "$job" != vigil_fetch ]; then
        # The last valid local configuration, until the first fetch.
        text="${text}config        = $_su_valid"$'\n'
    elif [ "$_su_mode" = fetch ] && [ "$job" != vigil_fetch ]; then
        text="${text}config        = $VIGIL_ACT_CONFIG"$'\n'
        if [ -n "${2-}" ]; then text="${text}script        = $2"$'\n'; fi
    elif [ "$_su_mode" = local ] && [ "${_su_validok-0}" = 1 ]; then
        text="${text}config        = $_su_valid"$'\n'
    fi
    # Whole or not at all. Written as a group of printfs, the group's status
    # was its last command's: on a full disk, with sources, that was an if
    # that ran nothing, so a record with nothing in it was published and its
    # worker started (backlog 82).
    _vigil_wk_put "$_su_statedir/locks/$job.$rid.launch" "$text" || return 1
    # Written, then looked for (8): vigil run takes no part in the tick, and
    # may have started a run of the job since this tick accounted for it.
    # Whoever writes second sees the first, and gives way. Vigil's own
    # workers are started by the supervisor alone.
    case $job in
        vigil_*) ;;
        *)
            # Beside an uncertain run (11.4): its token, and only its, is
            # passed over.
            if _vigil_sup_contains "$_su_replacing" "$job"; then
                for only in $_su_asides; do
                    case $only in "$job/"*) only=${only#"$job/"}; break ;; esac
                    only=''
                done
            fi
            if ! vigil_launch_alone "$_su_statedir" "$job" "$rid" "$only"; then
                rm -f "$_su_statedir/locks/$job.$rid.launch"
                return 2
            fi
            ;;
    esac
    vigil_fault launch.after_record
    # The worker must not inherit the supervisor lock (fd 8), or it would
    # keep the lock held after the supervisor exits. It is told the state
    # directory: its launch record is there, whatever the configuration
    # says by now (V-07).
    if [ "$job" = vigil_sender ]; then
        # The sender is its own job process (4.5), so it gets its own process
        # group, as a worker gives its job: past its deadline, TERM and KILL
        # then reach what it started (curl, subshells), which would otherwise
        # hold its token and its run after it had gone (11.6).
        ( set -m
          ( trap '' HUP; exec 8>&-; exec "$BASH" "$_su_app/vigil" --root "$_su_root" worker "$job" --run-id "$rid" --state-dir "$_su_statedir" ) \
              < /dev/null > /dev/null 2>&1 & ) < /dev/null > /dev/null 2>&1
    else
        ( trap '' HUP; exec 8>&-; exec "$BASH" "$_su_app/vigil" --root "$_su_root" worker "$job" --run-id "$rid" --state-dir "$_su_statedir" ) \
            < /dev/null > /dev/null 2>&1 &
    fi
    vigil_fault launch.after_spawn
    _su_running=$((_su_running + 1))
    # The forwarder's own starts are not logged: each would give it
    # something new to forward.
    case $job in
        vigil_sender | vigil_logs) ;;
        *) _vigil_sup_log INFO "job $job: run $rid started" ;;
    esac
    # Started beside an uncertain run under on_uncertain = replace (11.4).
    if _vigil_sup_contains "$_su_replacing" "$job"; then
        _vigil_sup_event "$job" possible_duplicates 1 count
        _vigil_sup_log WARN "job $job: run $rid started beside an uncertain run (on_uncertain = replace)"
    fi
    # Started, whether or not the log could be written.
    return 0
}

_vigil_sup_contains() {
    case " $1 " in *" $2 "*) return 0 ;; esac
    return 1
}

# Removes word $2 from the list in variable $1.
_vigil_sup_remove() {
    local out='' w
    for w in ${!1}; do
        [ "$w" = "$2" ] || out="$out $w"
    done
    printf -v "$1" '%s' "${out# }"
}

_vigil_sup_tick() {
    local s name job cursor cfile active next i ok sl due why accounted='' send
    # Read once: every job in a tick is decided against the same moment.
    set -- $(date '+%s %Y-%m-%dT%H:%M:%S%z %Y-%m-%d')
    _su_epoch=$1
    _su_now=$2
    _su_date=$3
    _su_logfile=''
    _su_iso=$(date -u '+%Y-%m-%dT%H:%M:%SZ')
    _su_events=()
    _su_raised=''
    _su_running=0
    _su_uncertain=''
    _su_replacing=''
    _su_asides=''
    _su_crashed=''
    _su_orphaned=''
    _su_status_running=''
    _su_status_waiting=''
    _su_status_disabled=''
    _su_status_invalid=''
    _su_status_last=''

    _su_status_missing=''

    _vigil_sup_config
    _vigil_wk_logfile "$_su_logdir/supervisor" "$_su_date"
    _su_logfile=$_vw_logfile
    if [ "$_su_waiting" = 0 ] && [ "${_su_restored-0}" = 0 ]; then _vigil_sup_queue_load; fi

    s=0
    while [ "$s" -lt "${#VIGIL_CFG_SEC_NAME[@]}" ]; do
        name=${VIGIL_CFG_SEC_NAME[$s]}
        s=$((s + 1))
        case $name in job.*) ;; *) continue ;; esac
        [ "$_su_waiting" = 1 ] && break
        job=${name#job.}
        if _vigil_sup_invalid "$job"; then
            _vigil_sup_event "$job" invalid_config 1 gauge
            _su_status_invalid="$_su_status_invalid$job: $_su_invalid_msg"$'\n'
            continue
        fi

        _vigil_sup_account "$job"
        accounted="$accounted $job"
        active=$_su_active
        if [ "$active" = running ]; then
            _vigil_sup_show_running "$job" ''
        else
            # A run held by queue_one is admitted once the active run ends.
            if _vigil_sup_contains "$_su_queued" "$job"; then
                _vigil_sup_remove _su_queued "$job"
                _su_pending="$_su_pending $job"
            fi
            if [ "$_ss" = final ]; then
                # jobs.log (13.2): its outcome, when it ended, how long it took.
                sl="$job: $_ss_status"
                [ -n "$_ss_ended" ] && sl="$sl at $_ss_ended"
                [ -n "$_ss_duration" ] && sl="$sl, took ${_ss_duration}s"
                _su_status_last="$_su_status_last$sl"$'\n'
            fi
        fi
        _vigil_sup_contains "$_su_queued" "$job" && active=queued
        _vigil_sup_contains "$_su_pending" "$job" && active=running

        # A script from a source that is not cached: FILE MISSING until it
        # is fetched again (16.3, 16.5).
        if ! _vigil_sup_script "$job"; then
            _vigil_sup_event "$job" file_missing 1 gauge
            _su_status_missing="$_su_status_missing $job"
            continue
        fi

        cfile="$_su_statedir/schedule/$job.cursor"
        cursor=-
        [ -f "$cfile" ] && read -r cursor < "$cfile"
        if ! vigil_schedule_decide "$job" "$_su_now" "$_su_prev" "$cursor" "$active" && [ "$cursor" != - ]; then
            # A cursor of the other kind (run_every changed to run_at): new.
            cursor=-
            vigil_schedule_decide "$job" "$_su_now" "$_su_prev" "$cursor" "$active"
        fi
        case $VIGIL_SCHED_DECISION in
            disabled)
                rm -f "$cfile"
                _su_status_disabled="$_su_status_disabled $job"
                # A run queue_one held for it is not started once the job is
                # disabled: the change applies from the next run (16.1, V-08).
                if _vigil_sup_contains "$_su_queued $_su_pending" "$job"; then
                    _vigil_sup_remove _su_queued "$job"
                    _vigil_sup_remove _su_pending "$job"
                    _vigil_sup_log INFO "job $job: the run held for it is dropped: the job is disabled"
                fi
                continue
                ;;
            error) continue ;;
        esac
        # The cursor first (7.9): it is what makes a slot dealt with once. A
        # slot whose cursor could not be moved is not dealt with (21):
        # nothing is started, counted or said of it, and the next tick
        # decides it again. Started all the same, it was still due at the
        # next tick, and the job ran again at every one (backlog 82).
        ok=1
        if [ "$VIGIL_SCHED_CURSOR" != "$cursor" ]; then
            mkdir -p "$_su_statedir/schedule"
            if ! _vigil_wk_put "$cfile" "$VIGIL_SCHED_CURSOR"$'\n'; then
                ok=0
                if [ "$VIGIL_SCHED_SLOT" = - ]; then
                    _vigil_sup_log WARN "job $job: its schedule cursor could not be written (a full disk?): the next tick looks at the job again"
                else
                    _vigil_sup_log WARN "job $job: its schedule cursor could not be written (a full disk?), so slot $VIGIL_SCHED_SLOT is not dealt with: nothing is started, and the next tick looks at it again"
                fi
            fi
        fi
        if [ "$ok" = 1 ]; then
            case $VIGIL_SCHED_DECISION in
                missed)
                    _vigil_sup_event "$job" missed 1 count
                    _vigil_sup_log INFO "job $job: slot $VIGIL_SCHED_SLOT missed"
                    ;;
                skip)
                    _vigil_sup_event "$job" skipped 1 count
                    _vigil_sup_log INFO "job $job: slot $VIGIL_SCHED_SLOT skipped: a run is still active"
                    ;;
                run) _su_pending="$_su_pending $job" ;;
                queue) _su_queued="$_su_queued $job" ;;
            esac
        fi
        [ "$VIGIL_SCHED_NEXT" != - ] && _su_status_waiting="$_su_status_waiting$job: next $VIGIL_SCHED_NEXT"$'\n'
    done

    # A held run is its job's next run: one whose job has left the
    # configuration, or is invalid in it, is dropped, not started when the
    # active run ends, nor kept for the day the job comes back (16.1, V-08).
    if [ "$_su_waiting" = 0 ]; then
        for job in $_su_queued $_su_pending; do
            _vigil_sup_contains "$accounted" "$job" && continue
            _vigil_sup_remove _su_queued "$job"
            _vigil_sup_remove _su_pending "$job"
            _vigil_sup_log INFO "job $job: the run held for it is dropped: the job is no longer in the configuration, or invalid in it"
        done
    fi

    # Runs of jobs removed from the configuration, or now invalid in it, are
    # still Vigil's: accounted for until they end (11.3), never started again.
    # While the configuration waits for its first fetch no job is scheduled,
    # but a run that was already in progress is Vigil's too: it is accounted
    # for in the same way, each tick, and held to its max_runtime (V-04).
    if [ "$_su_waiting" = 0 ]; then
        why=' (no longer in the configuration, or invalid in it)'
    else
        why=' (started before the configuration came to wait for its first fetch)'
    fi
    for job in $(_vigil_sup_leftover "$accounted"); do
        _vigil_sup_account "$job"
        [ "$_su_active" = running ] && _vigil_sup_show_running "$job" "$why"
    done

    _vigil_sup_queue_save

    # Admission (8): every due run starts now, oldest first. Vigil sets no
    # limit on how many run at once: the machine is its operator's.
    # The list is emptied before anything starts, as on Windows (V-02): a
    # job already started is never found in it again. A launch whose record
    # cannot be written is that job's alone, and is said: the run is lost,
    # not retried, its slot being dealt with (8).
    due=$_su_pending
    _su_pending=''
    for job in $due; do
        # A held run admitted while its file is missing (FILE MISSING,
        # above) is dropped. It went without a word (Vigil-Lean,
        # Overlap.lean).
        if ! _vigil_sup_script "$job"; then
            _vigil_sup_log INFO "job $job: its run is not started: its file is missing"
            continue
        fi
        _vigil_sup_start "$job" "$_su_script"
        case $? in
            0) _su_status_running="$_su_status_running$job: starting"$'\n' ;;
            2)
                # A run of the job started by vigil run since this tick
                # accounted for it: this slot's run gives way to it (8).
                _vigil_sup_event "$job" skipped 1 count
                _vigil_sup_log INFO "job $job: not started: another run of it is being started (vigil run); this slot's run gives way"
                ;;
            *) _vigil_sup_log ERROR "job $job: could not be launched: its launch record could not be written" ;;
        esac
    done

    _vigil_sup_event '' up 1 gauge
    _vigil_sup_event '' workers "$_su_running" gauge
    _vigil_sup_event '' config_reload_failed "$_su_reload_failed" gauge
    # The active revision, and how long since each source was last
    # checked successfully (14.5).
    if [ "$_su_waiting" = 0 ]; then
        _su_events[${#_su_events[@]}]="$_su_epoch vigil.config.info 1 gauge $_su_tags revision=$_su_revision"
        vigil_logs_enabled && _su_events[${#_su_events[@]}]="$_su_epoch vigil.logs.enabled 1 gauge $_su_tags"
    fi
    if [ "$_su_mode" = fetch ]; then
        for i in "$_su_statedir"/sources/*.state; do
            [ -f "$i" ] || continue
            ok=$(sed -n 's/^ok_epoch *= *//p' "$i")
            _vigil_sup_isnum "$ok" || continue
            name=${i##*/}
            _su_events[${#_su_events[@]}]="$_su_epoch vigil.source.check_age $((_su_epoch - ok)) gauge $_su_tags source=${name%.state}"
        done
    fi

    [ "$_su_waiting" = 1 ] || _vigil_sup_lower

    # The supervisor's events for this tick (4.5). With no backend enabled
    # nothing would receive them: it writes none, and starts no sender below.
    # Not while it waits for the first fetch (16.5): the configuration that
    # decides is not here yet.
    send=1
    [ "$_su_waiting" = 1 ] || vigil_backend_enabled || send=0
    mkdir -p "$_su_spooldir/incoming"
    if [ "$send" = 1 ]; then
        i=''
        s=0
        while [ "$s" -lt "${#_su_events[@]}" ]; do
            i="$i${_su_events[$s]}"$'\n'
            s=$((s + 1))
        done
        # A spool that cannot be written costs this tick's own metrics, and
        # nothing else (VIGIL-009).
        _vigil_wk_own "$_su_spooldir/incoming" "$_su_epoch" vigil_supervisor
        # In a file named by a later second, its events carry that second
        # (_vigil_wk_own_stamp, 4.5).
        if [ "$_vw_own_epoch" != "$_su_epoch" ]; then
            i=$(printf '%s' "$i" | sed "s/^$_su_epoch /$_vw_own_epoch /")$'\n'
        fi
        _vigil_sup_put "the supervisor's own events" "$_vw_own" "$i"
    fi

    # The sender (4.5): one at a time, started once a file in the spool has
    # waited 30 seconds or three ticks, whichever is less, so what arrives
    # meanwhile goes in the same run. It is Vigil's own worker. A file's name
    # starts with its epoch; one whose epoch is in the future (a clock set
    # back) or unreadable has waited long enough. VIGIL_TEST_SENDER_BATCH
    # takes the wait's place in the tests (22.4.8).
    _vigil_sup_account vigil_sender
    if [ "$_su_active" = - ] && [ "$send" = 0 ]; then
        # Nothing would receive them: what a sender would take is deleted
        # instead, a run's events once the run is concluded (until then its
        # file may be the only record of how it ended, 4.3, 11.3), and what a
        # backend since removed left queued.
        for i in "$_su_spooldir"/incoming/*.events; do
            [ -f "$i" ] || continue
            s=${i##*/}
            s=${s%.events}
            s=${s#*-}
            case $s in *-*) vigil_run_unconcluded "$_su_statedir" "${s%%-*}" "${s#*-}" && continue ;; esac
            rm -f "$i"
        done
        for i in "$_su_spooldir"/fanout/* "$_su_spooldir"/backends/*; do
            [ -e "$i" ] && rm -rf "${i:?}"
        done
    elif [ "$_su_active" = - ] && [ "$_su_waiting" = 1 ]; then
        # Waiting for the first fetch, no sender is started (16.5), and only
        # a sender keeps the spool within its limits. What has waited longer
        # than max_age (4.5) is dropped here instead, so the spool is bounded
        # however long the sources stay away (VIGIL-014). A run's events
        # stay while the run is not concluded, as above.
        _vigil_wk_get spool max_age 6h
        why=$_vw_value
        if ! [[ $why =~ ^0+[smhd]$ ]]; then
            _vigil_sched_dur "$why"
            s=$((_su_epoch - _vs_dur))
            ok=0
            for i in "$_su_spooldir"/incoming/*.events; do
                [ -f "$i" ] || continue
                name=${i##*/}
                # A file's name starts with its epoch; one that cannot be
                # read is left for the sender, which counts what it drops.
                sl=${name%%-*}
                case $sl in '' | *[!0-9]* | 0?*) continue ;; esac
                [ "${#sl}" -le 18 ] && [ "$sl" -lt "$s" ] || continue
                name=${name%.events}
                name=${name#*-}
                case $name in *-*) vigil_run_unconcluded "$_su_statedir" "${name%%-*}" "${name#*-}" && continue ;; esac
                rm -f "$i" && ok=$((ok + 1))
            done
            if [ "$ok" -gt 0 ] && [ -z "${_su_aged_said-}" ]; then
                _su_aged_said=1
                _vigil_sup_log INFO "waiting for the first fetch: events older than max_age ($why) are dropped from the spool until a sender can run"
            fi
        fi
    elif [ "$_su_active" = - ] && [ "$_su_waiting" = 0 ]; then
        s=$((3 * _su_tick))
        [ "$s" -le 30 ] || s=30
        case ${VIGIL_TEST_SENDER_BATCH-} in '' | *[!0-9]*) ;; *) s=$((10#$VIGIL_TEST_SENDER_BATCH)) ;; esac
        for i in "$_su_spooldir"/incoming/*.events "$_su_spooldir"/fanout/*.events "$_su_spooldir"/backends/*/*.events; do
            [ -f "$i" ] || continue
            i=${i##*/}
            i=${i%%-*}
            case $i in '' | *[!0-9]* | 0?*) ;; *) [ "${#i}" -le 18 ] && [ "$i" -le "$_su_epoch" ] && [ $((_su_epoch - i)) -lt "$s" ] && continue ;; esac
            _vigil_sup_start vigil_sender
            break
        done
    fi

    # The fetcher (16.5): like the sender, one at a time, started apart from
    # the jobs, so a slow source never delays a tick.
    if [ "$_su_mode" = fetch ] || _vigil_sup_fetch_left; then
        _vigil_sup_account vigil_fetch
        if [ "$_su_active" = - ] && _vigil_sup_fetch_due; then
            _vigil_sup_start vigil_fetch
        fi
    fi

    # Vigil's own version (18.11): the same again, when the configuration
    # names another release than the one installed.
    _vigil_sup_update_report
    if [ "$_su_waiting" = 0 ] && _vigil_sup_update_due; then
        _vigil_sup_account vigil_update
        if [ "$_su_active" = - ]; then
            _vigil_sup_log INFO "updating Vigil ${_su_cur:-(no release)} to $_su_want, as the configuration asks"
            _vigil_sup_start vigil_update
        fi
    fi

    # Retention (13.1): at the start, then once a day.
    if [ "$_su_waiting" = 0 ] && [ "${_su_retained-}" != $((_su_epoch / 86400)) ]; then
        _su_retained=$((_su_epoch / 86400))
        vigil_logs_retention "$_su_logdir" "$_su_epoch" "$_su_statedir"
        [ "$_vl_removed" -eq 0 ] || _vigil_sup_log INFO "retention: deleted $_vl_removed old log files"
    fi

    # The log forwarder (13.4.3): the same again, on its own schedule.
    if [ "$_su_waiting" = 0 ] && vigil_logs_enabled; then
        _vigil_sup_account vigil_logs
        if [ "$_su_active" = - ] && _vigil_sup_logs_due; then
            _vigil_sup_start vigil_logs
        fi
    fi

    _vigil_sup_status
    _su_prev=$_su_now
}

# state/update.state, the last update the configuration asked for, in
# _su_uv (version), _su_ur (result), _su_ue (epoch) and _su_uw (reason).
_vigil_sup_update_read() {
    local line
    _su_uv='' _su_ur='' _su_ue=0 _su_uw=''
    [ -f "$_su_statedir/update.state" ] || return 0
    while IFS= read -r line || [ -n "$line" ]; do
        case $line in
            'version '*) _su_uv=${line#*= } ;;
            'result '*) _su_ur=${line#*= } ;;
            'epoch '*) _su_ue=${line#*= } ;;
            'reason '*) _su_uw=${line#*= } ;;
        esac
    done < "$_su_statedir/update.state"
    case $_su_ue in '' | *[!0-9]*) _su_ue=0 ;; esac
}

# Whether vigil_update should run (18.11): [vigil] version names another
# release than app/VERSION, and that release has not failed, nor failed to
# download in the last VIGIL_UPDATE_RETRY seconds. Sets _su_want and _su_cur.
_vigil_sup_update_due() {
    _su_cur=''
    _vigil_wk_get vigil version ''
    _su_want=$_vw_value
    [ -n "$_su_want" ] || return 1
    [ -f "$_su_app/VERSION" ] && read -r _su_cur < "$_su_app/VERSION"
    [ "$_su_want" != "$_su_cur" ] || return 1
    _vigil_sup_update_read
    if [ "$_su_uv" = "$_su_want" ]; then
        [ "$_su_ur" = failed ] && return 1
        [ "$_su_ur" = unavailable ] && [ $((_su_epoch - _su_ue)) -lt "$VIGIL_UPDATE_RETRY" ] && return 1
    fi
    return 0
}

# Logs the outcome of an update once, when vigil_update has written it.
# What was reported is kept on disk: a successful update is written after
# the supervisor has reloaded, so by a process that did not start it. An
# outcome is its epoch, version and result: two can share a second, as a
# release that fails just after one that succeeded. Before 0.5.1 it was the
# epoch alone, still taken as seen.
_vigil_sup_update_report() {
    local seen='' key
    _vigil_sup_update_read
    [ "$_su_ue" != 0 ] || return 0
    key="$_su_ue $_su_uv $_su_ur"
    [ -f "$_su_statedir/update.reported" ] && read -r seen < "$_su_statedir/update.reported"
    [ "$seen" != "$key" ] && [ "$seen" != "$_su_ue" ] || return 0
    printf '%s\n' "$key" > "$_su_statedir/update.reported.tmp.$$" &&
        mv -f "$_su_statedir/update.reported.tmp.$$" "$_su_statedir/update.reported"
    case $_su_ur in
        succeeded) _vigil_sup_log INFO "Vigil is now $_su_uv, as the configuration asks" ;;
        unavailable) _vigil_sup_log WARN "Vigil $_su_uv, which the configuration asks for, could not be downloaded: $_su_uw; staying on ${_su_version:-this version}, trying again in $((VIGIL_UPDATE_RETRY / 60)) minutes" ;;
        failed) _vigil_sup_log ERROR "Vigil $_su_uv, which the configuration asks for, could not be installed: $_su_uw; staying on ${_su_version:-this version} until the configuration names another version" ;;
    esac
}

# jobs.log (13.2): rewritten every tick. Put together first, then written
# whole: one that cannot be written leaves the last one there, and it is
# said (21).
_vigil_sup_status() {
    local text
    mkdir -p "$_su_logdir/supervisor"
    text=$(_vigil_sup_status_text)
    _vigil_sup_put jobs.log "$_su_logdir/supervisor/jobs.log" "$text"$'\n'
}

# What jobs.log says, on standard output. A function of its own: bash 3.2
# cannot read a case statement inside $( ).
_vigil_sup_status_text() {
    local j
    {
        printf 'Vigil %s at %s\n' "$_su_instance" "$_su_iso"
        [ "$_su_reload_failed" -eq 1 ] && printf '\nCONFIGURATION REJECTED - the last valid configuration is active\n'
        if [ "$_su_mode" = fetch ]; then
            printf '\nSOURCES\n'
            if [ "$_su_waiting" = 1 ] && [ -n "${_su_copy_why-}" ]; then
                # A configuration was active, and its stored copy cannot be
                # used: not a first fetch, and said as what it is.
                printf '  waiting for a fetch: the stored configuration is %s\n' "$_su_copy_why"
            elif [ "$_su_waiting" = 1 ]; then
                printf '  waiting for the first fetch\n'
            elif [ "${_su_first-0}" = 1 ]; then
                printf '  waiting for the first fetch: the last valid configuration stays active\n'
            else
                printf '  revision %s (%s)\n' "$_su_revision" "$VIGIL_ACT_ORIGIN"
            fi
            j=''
            if [ -f "$_su_statedir/jobs/vigil_fetch.state" ] &&
                grep '^status *= *failed' "$_su_statedir/jobs/vigil_fetch.state" > /dev/null 2>&1; then
                j=$(sed -n 's/^reason *= *//p' "$_su_statedir/jobs/vigil_fetch.state")
                printf '  last fetch failed: %s\n' "$j"
            fi
        fi
        # Only while this is not the release the configuration asks for (18.11).
        _vigil_wk_get vigil version ''
        if [ -n "$_vw_value" ]; then
            j=''
            [ -f "$_su_app/VERSION" ] && read -r j < "$_su_app/VERSION"
            if [ "$_vw_value" != "$j" ]; then
                printf '\nVERSION\n  the configuration asks for %s; this is %s\n' "$_vw_value" "${j:-a copy from the repository}"
                _vigil_sup_update_read
                if [ "$_su_uv" = "$_vw_value" ]; then
                    case $_su_ur in
                        failed) printf '  could not be installed: %s; not tried again until the version changes\n' "$_su_uw" ;;
                        unavailable) printf '  could not be downloaded: %s; trying again\n' "$_su_uw" ;;
                    esac
                fi
            fi
        fi
        if [ -n "$_su_status_missing" ]; then
            printf '\nFILE MISSING\n'
            for j in $_su_status_missing; do printf '  %s\n' "$j"; done
        fi
        if [ -n "$_su_uncertain" ]; then
            printf '\nUNCERTAIN\n'
            printf '%s' "$_su_uncertain" | sed 's/^/  /'
        fi
        if [ -n "$_su_crashed" ]; then
            printf '\nCRASHED\n'
            for j in $_su_crashed; do printf '  %s\n' "$j"; done
        fi
        if [ -n "$_su_orphaned" ]; then
            printf '\nORPHANED\n'
            printf '%s' "$_su_orphaned" | sed 's/^/  /'
        fi
        if [ -n "$_su_status_invalid" ]; then
            printf '\nINVALID\n'
            printf '%s' "$_su_status_invalid" | sed 's/^/  /'
        fi
        if [ -n "$_su_status_running" ]; then
            printf '\nRUNNING\n'
            printf '%s' "$_su_status_running" | sed 's/^/  /'
        fi
        if [ -n "$_su_status_waiting" ]; then
            printf '\nWAITING\n'
            printf '%s' "$_su_status_waiting" | sed 's/^/  /'
        fi
        if [ -n "$_su_status_disabled" ]; then
            printf '\nDISABLED\n'
            for j in $_su_status_disabled; do printf '  %s\n' "$j"; done
        fi
        if [ -n "$_su_status_last" ]; then
            printf '\nLAST RUN\n'
            printf '%s' "$_su_status_last" | sed 's/^/  /'
        fi
    }
}

vigil_supervise() {
    local once=$2 deadline now rc
    local LC_ALL=C
    _su_root=$1
    _su_app=$_su_root/app
    [ -n "${VIGIL_APP-}" ] && _su_app=$VIGIL_APP
    _su_prev=-
    _su_pending=''
    _su_queued=''
    _su_seq=0
    _su_reload_failed=0
    _su_refused=''
    _su_stop=0
    _su_logdir=$_su_root/logs
    _su_iso=$(date -u '+%Y-%m-%dT%H:%M:%SZ')
    _su_date=$(date '+%Y-%m-%d')
    case $(uname -s) in
        # Git Bash and Cygwin have a Linux-like /proc; used for development only,
        # since Windows runs the PowerShell supervisor.
        Linux | MINGW* | MSYS* | CYGWIN*) _su_platform=linux ;;
        Darwin) _su_platform=macos ;;
        *) _su_platform=other ;;
    esac
    _vigil_wk_host
    _vigil_wk_boot_id
    _su_boot=$_vw_boot

    if ! _vigil_sup_config; then
        printf 'vigil: %s\n' "$_su_error" >&2
        [ -z "${_su_report-}" ] || printf '%s\n' "$_su_report" | sed 's/^/  /' >&2
        return 1
    fi

    # One supervisor per state directory (12.4). The lock is held by a
    # process that has it open for writing: a reader of the file is not a
    # supervisor (backlog 83).
    mkdir -p "$_su_statedir"
    if [ -e "$_su_statedir/supervisor.lock" ]; then
        _vigil_sup_held "$_su_statedir/supervisor.lock" writer
        if [ "$_su_held" = yes ]; then
            printf 'vigil: another supervisor owns %s\n' "$_su_statedir" >&2
            return 1
        fi
    fi
    # An open file, not a pid file: a supervisor that crashed holds nothing, so
    # the next one starts without anyone cleaning up.
    exec 8> "$_su_statedir/supervisor.lock"
    # Opening is not claiming: two supervisors started at the same moment could
    # both have passed the check above. Whoever now finds another holder gives
    # way, so at most one carries on. If both open before either looks, both
    # give way, and the service manager starts one again: better than two
    # supervisors launching every job twice. On Windows the open is exclusive,
    # so this is one step there.
    _vigil_sup_held "$_su_statedir/supervisor.lock" writer
    if [ "$_su_held" = yes ]; then
        exec 8>&-
        printf 'vigil: another supervisor owns %s\n' "$_su_statedir" >&2
        return 1
    fi
    # Temporary files a killed supervisor left mid-write (12.3). The supervisor
    # writes these, and it now holds the lock. A launch record's may also be
    # vigil run's, which takes no lock, so one in flight could go with them.
    rm -f "$_su_statedir"/schedule/*.tmp.* "$_su_statedir"/config.valid.tmp.* "$_su_statedir"/config.local.tmp.* \
        "$_su_statedir"/locks/*.launch.tmp.* \
        "$_su_logdir"/supervisor/jobs.log.tmp.* "$_su_spooldir"/incoming/*-vigil_supervisor.events.tmp.*
    printf 'pid = %s\nstarted_epoch = %s\n' "$$" "$(date '+%s')" >&8
    if ! vigil_format_migrate "$_su_app" "$_su_statedir" "$_su_spooldir" "$_su_logdir"; then
        printf 'vigil: %s\n' "$_vf_error" >&2
        _vigil_sup_log ERROR "cannot start: $_vf_error"
        exec 8>&-
        return 1
    fi
    # What is running, for vigil self update to wait for (18.7).
    _su_version=''
    [ -f "$_su_app/VERSION" ] && read -r _su_version < "$_su_app/VERSION"
    printf '%s\n' "$_su_version" > "$_su_statedir/supervisor.version.tmp.$$" &&
        mv -f "$_su_statedir/supervisor.version.tmp.$$" "$_su_statedir/supervisor.version"
    _vigil_sup_log INFO "supervisor started, pid $$"
    # Crash points are for the tests only (22.4.1).
    [ -z "${VIGIL_FAULT-}" ] || _vigil_sup_log WARN "VIGIL_FAULT is set ($VIGIL_FAULT): crash points are for tests only"

    # A stop ends the loop after the current tick or sleep. Workers are detached
    # and carry on (4.3).
    trap '_su_stop=1' TERM INT
    while :; do
        _vigil_sup_tick
        [ "$once" = 1 ] && break
        [ "$_su_stop" -eq 1 ] && break
        deadline=$((_su_epoch + _su_tick))
        now=$(date '+%s')
        # Slept in slices, so a new version is picked up within seconds
        # whatever the tick.
        while [ "$now" -lt "$deadline" ]; do
            _vigil_sup_new_version && break
            # sleep runs in the background and is waited for because bash runs a trap only
            # once a foreground command ends, while wait returns as soon as a signal
            # arrives. A stop is seen at once, not at the end of the sleep.
            # The sleep closes the lock: on a stop it outlives the supervisor
            # (KillMode=process), and a supervisor started meanwhile would
            # find the lock held by it.
            if [ $((deadline - now)) -gt "$VIGIL_RELOAD_CHECK" ]; then sleep "$VIGIL_RELOAD_CHECK" 8>&- & else sleep $((deadline - now)) 8>&- & fi
            wait $!
            [ "$_su_stop" -eq 1 ] && break
            now=$(date '+%s')
        done
        [ "$_su_stop" -eq 1 ] && break
        if _vigil_sup_new_version; then
            # The new version's migrations run first, so if they cannot, this
            # version carries on and the installer puts it back. 64 is a
            # version from before formats, which has nothing to migrate.
            _su_why=$("$BASH" "$_su_app/vigil" --root "$_su_root" format-migrate "$_su_statedir" "$_su_spooldir" "$_su_logdir" 2>&1 < /dev/null 8>&-)
            rc=$?
            if [ "$rc" -ne 0 ] && [ "$rc" -ne 64 ]; then
                _su_refused=$_su_next
                _vigil_sup_log ERROR "staying on Vigil $_su_version, not reloading to $_su_next: $_su_why"
                continue
            fi
            # Hot reload (18.7): this process becomes the new version, with
            # the same pid, so the service manager sees nothing and no admin
            # right is needed. Everything else is on disk.
            _vigil_sup_log INFO "reloading: Vigil $_su_version to $_su_next"
            exec 8>&-
            exec "$BASH" "$_su_app/vigil" --root "$_su_root" supervise
        fi
    done
    _vigil_sup_log INFO "supervisor stopped; running workers continue"
    exec 8>&-
    return 0
}

# Whether app/ now holds another version than the one running. An update
# swaps app/ by renaming it, so VERSION is absent for a moment, never partial.
_vigil_sup_new_version() {
    _su_next=''
    [ -f "$_su_app/VERSION" ] || return 1
    read -r _su_next < "$_su_app/VERSION" 2>/dev/null
    if [ "$_su_next" = "$_su_version" ]; then
        _su_refused=''
        return 1
    fi
    [ -n "$_su_next" ] && [ "$_su_next" != "$_su_refused" ]
}
