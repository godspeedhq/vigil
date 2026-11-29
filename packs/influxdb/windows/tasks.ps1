#Requires -Version 5.1

<#
.SYNOPSIS
    tasks.ps1 - an InfluxDB's tasks, continuous queries and subscriptions, and those that fail, on Windows
.NOTES
    Copyright (c) Bankole Ogundero and the Vigil contributors
    SPDX-License-Identifier: Apache-2.0

    Provided "AS IS", WITHOUT WARRANTIES OR CONDITIONS OF ANY KIND, express or
    implied. Run it at your own risk: review it first, and test it before you
    rely on it. In no event shall the authors or copyright holders be liable
    for any claim, damages or other liability arising from its use. See the
    LICENSE file for the full terms.
.DESCRIPTION
    Reports, for InfluxDB 2, the task runs and those that failed, those running,
    how busy its workers are and how full its queue; for InfluxDB 1, the
    continuous queries run and those that failed, and the subscriptions, the
    points sent to them and the sends that failed. A task or a continuous query
    that fails writes nothing, and says so nowhere but here and its own log: the
    downsampled data a dashboard reads simply stops. InfluxDB 3 reads up only.
    It only reads: every request is a GET, and it changes nothing.

    Reads INFLUXDB_URL (default http://localhost:8086): InfluxDB 1's
    /debug/vars, or InfluxDB 2's and 3's /metrics, with INFLUXDB_TOKEN when it
    is set.
    What the scripts share is in _influxdb.ps1, beside this one.

    Metrics:
      up                               1 when InfluxDB answered, else 0 (and
                                       nothing more is read)
      continuous_queries_ok_count      InfluxDB 1: continuous queries run (a
                                       running total)
      continuous_queries_failed_count  InfluxDB 1: continuous queries that
                                       failed (a running total)
      subscriptions                    InfluxDB 1: subscriptions: where it sends
                                       a copy of what is written
      subscription_points_count        InfluxDB 1: points sent to them (a
                                       running total)
      subscription_failures_count      InfluxDB 1: sends to them that failed (a
                                       running total)
      task_runs_count                  InfluxDB 2: task runs finished (a running
                                       total)
      task_runs_failed_count           InfluxDB 2: of them, those that failed (a
                                       running total)
      task_runs_active                 InfluxDB 2: task runs running now
      task_workers_busy_pct            InfluxDB 2: its task workers busy
      task_queue_used_pct              InfluxDB 2: its queue of task runs, full
      task_schedule_failures_count     InfluxDB 2: tasks it failed to schedule
                                       (a running total)

    Example output (the rest are in the same form):
      metric up 1
      metric task_runs_count 3
      metric task_runs_failed_count 3
      metric task_runs_active 0
      metric task_workers_busy_pct 0
      metric task_queue_used_pct 0
      metric task_schedule_failures_count 0

    Reading the results (starting points: tune them to your own):
      Healthy  task_runs_failed_count and continuous_queries_failed_count flat;
               subscription_failures_count flat.
      Watch    task_workers_busy_pct or task_queue_used_pct high for long: more
               tasks than workers; subscription_points_count flat while points
               are written: a subscription that delivers nothing.
      Act      task_runs_failed_count or continuous_queries_failed_count moving:
               downsampled data is no longer written (a bucket or database
               renamed or deleted, a query that no longer compiles);
               subscription_failures_count moving: a Kapacitor or other
               subscriber that does not answer.

    Requires: Windows PowerShell 5.1 or PowerShell 7
    Exit code: 0, whatever it reads, and when InfluxDB does not answer (up 0 is
      the reading); 1 when it answers wrong (a login refused, not HTTP), said on
      stderr
#>

$Job = 'tasks'
. (Join-Path $PSScriptRoot '_influxdb.ps1')

# InfluxDB 1: what it counts is at /debug/vars (its /metrics has only its
# process). InfluxDB 2 and 3 have no such page: they go on to /metrics.
$vars = Get-Answer '/debug/vars'
if ($vars.State -eq 'down') { Write-Output 'metric up 0'; exit 0 }
if ($vars.State -eq 'ok' -and $vars.Body -match '(?m)^"system": ') {
Write-Output 'metric up 1'
$v1 = $vars.Body | ConvertFrom-Json
$r = @{}
function V1Sum([string]$k, [string]$f, [switch]$Max, [switch]$Count) {
    $s = 0.0; $m = $null; $c = 0
    foreach ($p in $v1.PSObject.Properties) {
        if ($p.Name -notlike $k) { continue }
        $c++
        if ($Count) { continue }
        $x = 0.0
        if ($p.Value.values -and $null -ne $p.Value.values.$f) { $x = [double]$p.Value.values.$f }
        $s += $x
        if ($null -eq $m -or $x -gt $m) { $m = $x }
    }
    if ($Count) { return [double]$c }
    if ($Max) { if ($null -eq $m) { return 0.0 } else { return $m } }
    return $s
}
$r['continuous_queries_ok_count'] = [double]($(V1Sum 'cq' 'queryOk'))
Write-Output "metric continuous_queries_ok_count $(Fmt $r['continuous_queries_ok_count'])"
$r['continuous_queries_failed_count'] = [double]($(V1Sum 'cq' 'queryFail'))
Write-Output "metric continuous_queries_failed_count $(Fmt $r['continuous_queries_failed_count'])"
$r['_sn'] = [double]($(V1Sum 'subscriber*' '' -Count))
$r['_one'] = [double]($(V1Sum 'subscriber' '' -Count))
$r['subscriptions'] = [double]($($r['_sn'] - $r['_one']))
Write-Output "metric subscriptions $(Fmt $r['subscriptions'])"
$r['subscription_points_count'] = [double]($(V1Sum 'subscriber' 'pointsWritten'))
Write-Output "metric subscription_points_count $(Fmt $r['subscription_points_count'])"
$r['subscription_failures_count'] = [double]($(V1Sum 'subscriber' 'writeFailures'))
Write-Output "metric subscription_failures_count $(Fmt $r['subscription_failures_count'])"
exit 0
}
Read-Page '/metrics'
Get-Readings @'
task_runs_count|sum?|task_executor_total_runs_complete
task_runs_failed_count|sum?|task_executor_total_runs_complete|status=failed
task_runs_active|sum?|task_executor_total_runs_active
task_workers_busy_pct|max?|task_executor_workers_busy
task_queue_used_pct|max?|task_executor_promise_queue_usage
task_schedule_failures_count|sum?|task_scheduler_total_schedule_fails
'@
exit 0
