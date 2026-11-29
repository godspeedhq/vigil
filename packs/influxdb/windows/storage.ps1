#Requires -Version 5.1

<#
.SYNOPSIS
    storage.ps1 - an InfluxDB's series, shards, disk, write-ahead log and cache, on Windows
.NOTES
    Copyright (c) Bankole Ogundero and the Vigil contributors
    SPDX-License-Identifier: Apache-2.0

    Provided "AS IS", WITHOUT WARRANTIES OR CONDITIONS OF ANY KIND, express or
    implied. Run it at your own risk: review it first, and test it before you
    rely on it. In no event shall the authors or copyright holders be liable
    for any claim, damages or other liability arising from its use. See the
    LICENSE file for the full terms.
.DESCRIPTION
    Reports the databases (InfluxDB 1) or buckets (2), the series, and for
    InfluxDB 1 the database with the most, which its series limit counts; the
    shards and the bytes they take on disk, the write-ahead log and the cache;
    writes to the cache and the log that failed, and compactions that failed or
    wait; for InfluxDB 3, the Parquet files it keeps in memory and its object
    store's errors. Series that grow without end are InfluxDB 1's and 2's most
    common trouble: memory grows with them, and so does every restart. It only
    reads: every request is a GET, and it changes nothing.

    Reads INFLUXDB_URL (default http://localhost:8086): InfluxDB 1's
    /debug/vars, or InfluxDB 2's and 3's /metrics, with INFLUXDB_TOKEN when it
    is set.
    What the scripts share is in _influxdb.ps1, beside this one.

    Metrics:
      up                         1 when InfluxDB answered, else 0 (and nothing
                                 more is read)
      databases                  InfluxDB 1: databases (with _internal)
      series                     series, over every database or bucket (InfluxDB
                                 1 and 2)
      series_max_database        InfluxDB 1: the series of the database with the
                                 most: what max-series-per-database limits
      measurements               InfluxDB 1: measurements
      shards                     shards (InfluxDB 1 and 2)
      disk_bytes                 bytes its shards take on disk, their
                                 write-ahead logs included (InfluxDB 1 and 2)
      wal_bytes                  bytes its write-ahead logs take on disk
                                 (InfluxDB 1 and 2)
      cache_bytes                bytes of points in memory, not yet written to
                                 its shards (InfluxDB 1 and 2)
      cache_writes_failed_count  writes to its cache that failed or were dropped
                                 (InfluxDB 1 and 2; a running total)
      wal_writes_failed_count    writes to its write-ahead log that failed
                                 (InfluxDB 1 and 2; a running total)
      compactions_failed_count   compactions that failed (InfluxDB 1 and 2; a
                                 running total)
      buckets                    InfluxDB 2: buckets (with _monitoring and
                                 _tasks)
      compactions_queued         InfluxDB 2: compactions waiting
      parquet_cache_bytes        InfluxDB 3: bytes of Parquet files it keeps in
                                 memory
      object_store_errors_count  InfluxDB 3: requests to its object store that
                                 failed (a running total)

    Example output (the rest are in the same form):
      metric up 1
      metric databases 3
      metric series 46
      metric series_max_database 26
      metric measurements 14
      metric shards 3
      metric disk_bytes 11686
      metric wal_bytes 11686
      metric cache_bytes 52831
      metric cache_writes_failed_count 0
      metric wal_writes_failed_count 0
      metric compactions_failed_count 0

    Reading the results (starting points: tune them to your own):
      Healthy  series steady, or growing with your fleet; the failed counts
               flat; wal_bytes and cache_bytes rising and falling as the cache
               is written out.
      Watch    series growing without end: a tag with values that never repeat
               (a request ID, a timestamp, a container ID); series_max_database
               near max-series-per-database (InfluxDB 1: writes past it are
               dropped); compactions_queued staying up.
      Act      compactions_failed_count, wal_writes_failed_count or
               cache_writes_failed_count moving: a disk full or failing;
               cache_bytes near cache-max-memory-size (InfluxDB 1 and 2 refuse
               writes past it); object_store_errors_count moving (InfluxDB 3).

    Requires: Windows PowerShell 5.1 or PowerShell 7
    Exit code: 0, whatever it reads, and when InfluxDB does not answer (up 0 is
      the reading); 1 when it answers wrong (a login refused, not HTTP), said on
      stderr
#>

$Job = 'storage'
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
$r['databases'] = [double]($(V1Sum 'database:*' '' -Count))
Write-Output "metric databases $(Fmt $r['databases'])"
$r['series'] = [double]($(V1Sum 'database:*' 'numSeries'))
Write-Output "metric series $(Fmt $r['series'])"
$r['series_max_database'] = [double]($(V1Sum 'database:*' 'numSeries' -Max))
Write-Output "metric series_max_database $(Fmt $r['series_max_database'])"
$r['measurements'] = [double]($(V1Sum 'database:*' 'numMeasurements'))
Write-Output "metric measurements $(Fmt $r['measurements'])"
$r['shards'] = [double]($(V1Sum 'shard:*' '' -Count))
Write-Output "metric shards $(Fmt $r['shards'])"
$r['disk_bytes'] = [double]($(V1Sum 'shard:*' 'diskBytes'))
Write-Output "metric disk_bytes $(Fmt $r['disk_bytes'])"
$r['_w1'] = [double]($(V1Sum 'tsm1_wal:*' 'currentSegmentDiskBytes'))
$r['_w2'] = [double]($(V1Sum 'tsm1_wal:*' 'oldSegmentsDiskBytes'))
$r['wal_bytes'] = [double]($($r['_w1'] + $r['_w2']))
Write-Output "metric wal_bytes $(Fmt $r['wal_bytes'])"
$r['cache_bytes'] = [double]($(V1Sum 'tsm1_cache:*' 'memBytes'))
Write-Output "metric cache_bytes $(Fmt $r['cache_bytes'])"
$r['_ce1'] = [double]($(V1Sum 'tsm1_cache:*' 'writeErr'))
$r['_ce2'] = [double]($(V1Sum 'tsm1_cache:*' 'writeDropped'))
$r['cache_writes_failed_count'] = [double]($($r['_ce1'] + $r['_ce2']))
Write-Output "metric cache_writes_failed_count $(Fmt $r['cache_writes_failed_count'])"
$r['wal_writes_failed_count'] = [double]($(V1Sum 'tsm1_wal:*' 'writeErr'))
Write-Output "metric wal_writes_failed_count $(Fmt $r['wal_writes_failed_count'])"
$r['_k1'] = [double]($(V1Sum 'tsm1_engine:*' 'cacheCompactionErr'))
$r['_k2'] = [double]($(V1Sum 'tsm1_engine:*' 'tsmLevel1CompactionErr'))
$r['_k3'] = [double]($(V1Sum 'tsm1_engine:*' 'tsmLevel2CompactionErr'))
$r['_k4'] = [double]($(V1Sum 'tsm1_engine:*' 'tsmLevel3CompactionErr'))
$r['_k5'] = [double]($(V1Sum 'tsm1_engine:*' 'tsmFullCompactionErr'))
$r['_k6'] = [double]($(V1Sum 'tsm1_engine:*' 'tsmOptimizeCompactionErr'))
$r['_k12'] = [double]($($r['_k1'] + $r['_k2']))
$r['_k34'] = [double]($($r['_k3'] + $r['_k4']))
$r['_k56'] = [double]($($r['_k5'] + $r['_k6']))
$r['_k1234'] = [double]($($r['_k12'] + $r['_k34']))
$r['compactions_failed_count'] = [double]($($r['_k1234'] + $r['_k56']))
Write-Output "metric compactions_failed_count $(Fmt $r['compactions_failed_count'])"
exit 0
}
Read-Page '/metrics'
Get-Readings @'
buckets|sum?|influxdb_buckets_total
series|sum?|storage_shard_series
shards|count?|storage_shard_disk_size
disk_bytes|sum?|storage_shard_disk_size
wal_bytes|sum?|storage_wal_size
cache_bytes|sum?|storage_cache_inuse_bytes
_ce1|sum?|storage_cache_writes_err
_ce2|sum?|storage_cache_writes_dropped
cache_writes_failed_count|add|_ce1|_ce2
wal_writes_failed_count|sum?|storage_wal_writes_err
compactions_failed_count|sum?|storage_compactions_failed
compactions_queued|sum?|storage_compactions_queued
parquet_cache_bytes|sum?|influxdb3_parquet_cache_size_bytes
object_store_errors_count|sum?|object_store_op_duration_seconds_count|result=error
'@
exit 0
