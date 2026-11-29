# The memcached pack

A Memcached server, on this machine or any it can reach (a container, another server, a managed service such as ElastiCache), from its `stats`: whether it answers, its connections against its limit and those it turned away, gets and how many found their item, stores it refused; and its memory against its limit, what it evicts, and how recently what it evicts had been used. The scripts speak Memcached's text protocol themselves, with bash's `/dev/tcp` on Linux and macOS and .NET on Windows, so there is nothing to install. They send `stats` requests only: they never read, write or flush an item. Linux, macOS and Windows.

1. `vigil pack enable memcached`. The jobs read `127.0.0.1:11211`.
2. For another server, edit the jobs' `env` lines (`MEMCACHED_HOST`, `MEMCACHED_PORT`) in `vigil.config`. For several servers, copy a job's section under a new name, as for postgres.

**TLS** (Memcached 1.6 started with `-Z`): give each job `env = MEMCACHED_TLS=1`, and `env = MEMCACHED_CACERT=<a CA file>` unless the server's certificate is from a CA the machine already trusts. The certificate must be from that CA and name the server as `MEMCACHED_HOST` gives it: a name for a name, an address for an address. On Linux and macOS the connection is made by `openssl`, which must be OpenSSL 1.1.1 or later. **macOS's own `openssl` cannot do it**: on macOS 12 it is LibreSSL 2.8.3, whose `s_client` has no way to stop at a certificate it cannot trust. The jobs check for that, and refuse with TLS there, saying why, rather than connect to a server they cannot check. Install OpenSSL (Homebrew's `openssl@3`) and name it in `env = MEMCACHED_OPENSSL=<its path>`. On Windows, .NET makes the connection.

**What it does not read:** a server that asks for a login (`-S`, SASL, which needs the binary protocol; `-Y`, the text protocol's login) refuses `stats` before one, and the run fails and says so. A server listening on a UNIX socket only (`-s`) is not reached: bash cannot connect to one. Memcached's proxy, and its `extstore` (items on flash), are read as any server, without their own statistics.

## What it needs

| | Linux | macOS | Windows |
| --- | --- | --- | --- |
| A client on the Vigil machine | None: bash and awk. For TLS, OpenSSL 1.1.1 or later | None: bash 3.2 and awk. For TLS, OpenSSL 1.1.1 or later, not macOS's own (`MEMCACHED_OPENSSL`) | None |
| The server | Memcached 1.5 or 1.6, over TCP, with or without TLS; tested with 1.5.22, 1.6.21 and 1.6.45 | | |
| A login | None: `stats` needs none, and a server that asks for one is not read | | |
| Where to connect | Each job's `env` lines: `MEMCACHED_HOST`, `MEMCACHED_PORT`; for TLS `MEMCACHED_TLS`, `MEMCACHED_CACERT`, and on macOS `MEMCACHED_OPENSSL` | | |

## Its jobs

| Job | Reports | Linux | macOS | Windows |
| --- | --- | --- | --- | --- |
| `memcached_status` | Up, its version, how long it has run, connections against its limit (`-c`), whether it accepts them, connections refused at the limit, gets, sets, hits, misses and expired items asked for, the hit rate, stores refused (out of memory, too large), bytes in and out | Yes | Yes | Yes |
| `memcached_memory` | Memory its items take, and the memory it has taken, against its limit (`-m`), evictions on or off, items, evictions and those never read, items that expired never read, stores with no memory to take, how long the last item evicted had gone unread, and the oldest item's idle time | Yes | Yes | Yes |

Each script's header says what its metrics mean and how to read them. Worth knowing:

- **Memcached takes its memory a page (1 MB) at a time, and keeps it.** `allocated_pct` reaches 100 long before `used_pct` does, and from then on every new item takes an old one's place. So a full cache is normal. What says it is too small is **`last_evicted_idle_seconds`**: how long the last item thrown out had gone unread. Hours, and it threw out what nobody wanted; seconds, and it is throwing out what is still in use, which comes back as misses.
- **At its limit of connections, Memcached answers a new one with an error and closes it.** That includes this pack's own. `memcached_status` then reads `up` 1 and `accepting` 0, and succeeds: it is a reading, not a failure. `memcached_memory` reads `up` 1 and nothing more.
- **`hit_pct` is since the server started**, so it moves slowly: graph `hits_count` and `misses_count` as rates to see the hit rate now.
- **Memcached 1.5 counts every connection that closes as rejected.** On 1.5.22, 11 ordinary connections made `rejected_connections` 11, with no limit near. So `rejected_connections_count` is left out before 1.6. The `store_` counters are 1.6's too.
- `connections` counts the server's own listening sockets, so an idle server reads 2 or so.

A server that cannot be reached (refused, no such name, packets dropped for 15 seconds) reports `memcached.up` 0, and `memcached.memory.up` 0, and the run succeeds: that is a reading. What answers but is not Memcached, a server that refuses `stats`, and a TLS handshake that fails (a certificate it cannot trust, or one that does not name the server) fail the run, and its log says why.


<!-- grid:start -->
## Every metric, at a glance

Every job, every metric it prints and what it measures, and what good, watch and bad look like. It is the header of each job's script, laid out (`tools/pack-grid.py` writes it), so it says what the scripts say. A metric's full name is its job's name, then its own: `memcached.up`.

```text
+--------------------------------------------------------------------------------------------------+
| memcached_status   memcached.<metric>   every 1m                                                 |
+----------------------------+---------------------------------------------------------------------+
| up                         | 1 when the server answers, else 0                                   |
| info                       | always 1, tagged version=<its version>                              |
| uptime_seconds             | how long it has run                                                 |
| accepting                  | 1 while it accepts connections; 0 when it has stopped listening at  |
|                            | its limit, or turned this run's connection away there               |
| connections                | connections open now (its own listening sockets among them)         |
| max_connections            | its limit (-c, maxconns)                                            |
| connections_pct            | connections as a percent of the limit                               |
| rejected_connections_count | connections refused at the limit (a running total; 1.6 on: 1.5      |
|                            | counts every connection that closes)                                |
| listen_disabled_count      | times it stopped listening at the limit (a running total)           |
| connections_total_count    | connections accepted (a running total)                              |
| threads                    | its worker threads                                                  |
| gets_count                 | get requests, each key counted (a running total)                    |
| sets_count                 | set requests (a running total)                                      |
| hits_count                 | gets that found their item (a running total)                        |
| misses_count               | gets that did not (a running total)                                 |
| expired_gets_count         | misses for an item found but past its time (a running total)        |
| hit_pct                    | hits as a percent of gets since the server started; left out before |
|                            | the first                                                           |
| store_no_memory_count      | stores refused, out of memory (evictions off, -M) (a running total; |
|                            | 1.6 on)                                                             |
| store_too_large_count      | stores refused, the item bigger than its largest (-I) (a running    |
|                            | total; 1.6 on)                                                      |
| read_bytes_count           | bytes read from clients (a running total)                           |
| written_bytes_count        | bytes sent to them (a running total)                                |
+----------------------------+---------------------------------------------------------------------+
| GOOD  up 1; connections_pct below 70; rejected_connections_count flat; hit_pct steady, at what   |
|       the application expects.                                                                   |
| WATCH connections_pct 70 to 90: raise -c before clients are turned away; hit_pct falling: the    |
|       cache holds less of what is asked for (memcached_memory says if it is full); misses_count  |
|       rising faster than usual: an application restart, a flush, or keys that changed.           |
| BAD   up 0; accepting 0, or rejected_connections_count or listen_disabled_count rising: clients  |
|       are turned away at -c; store_no_memory_count rising: sets fail (evictions are off, and the |
|       memory is full); store_too_large_count rising: items larger than -I are not cached. The    |
|       _count totals restart with the server: graph them as a rate.                               |
+--------------------------------------------------------------------------------------------------+

+--------------------------------------------------------------------------------------------------+
| memcached_memory   memcached.memory.<metric>   every 1m                                          |
+---------------------------+----------------------------------------------------------------------+
| up                        | 1 when the server answers, else 0                                    |
| used_bytes                | memory its items take                                                |
| max_bytes                 | its limit (-m), tagged evictions=<on, or off: -M, stores are refused |
|                           | when it is full>                                                     |
| used_pct                  | used_bytes as a percent of the limit                                 |
| allocated_bytes           | memory it has taken for items (it takes it a page at a time, and     |
|                           | keeps it)                                                            |
| allocated_pct             | allocated_bytes as a percent of the limit: at 100, every new item    |
|                           | takes an old one's place                                             |
| items                     | items it holds                                                       |
| evictions_count           | items thrown out to make room, before their time (a running total)   |
| evicted_unfetched_count   | of those, items never read once (a running total)                    |
| expired_unfetched_count   | items that ran out their time never read (a running total)           |
| reclaimed_count           | new items stored in an expired item's place (a running total)        |
| outofmemory_count         | stores that found no memory to take, of every item size (a running   |
|                           | total)                                                               |
| last_evicted_idle_seconds | how long the last item evicted had gone unread; left out before the  |
|                           | first eviction                                                       |
| oldest_item_seconds       | how long ago the least recently used item it holds was last used     |
+---------------------------+----------------------------------------------------------------------+
| GOOD  allocated_pct below 100, or at 100 with evictions_count flat or slow;                      |
|       last_evicted_idle_seconds long (hours): what it throws out had gone unused;                |
|       oldest_item_seconds longer than the items' time to live.                                   |
| WATCH evictions_count rising steadily; last_evicted_idle_seconds falling to minutes: items still |
|       in use are thrown out, and become misses (memcached_status's hit_pct);                     |
|       evicted_unfetched_count rising with evictions_count: items stored and never read, a waste  |
|       of the cache.                                                                              |
| BAD   last_evicted_idle_seconds near 0 with evictions_count rising fast: the cache is too small  |
|       for what it is given (raise -m, or add servers); outofmemory_count rising, or              |
|       evictions=off and allocated_pct at 100: stores fail. The _count totals restart with the    |
|       server: graph them as a rate.                                                              |
+--------------------------------------------------------------------------------------------------+
```
<!-- grid:end -->

## What to alert on

Starting points, from the same figures the scripts' headers explain; "In our tests" is what the servers in trouble on purpose (below) showed. *Watch* is a warning: someone looks today. *Act* is critical: someone acts now.

| Metric | Healthy | Watch | Act | In our tests |
| --- | --- | --- | --- | --- |
| `memcached.up` | 1 |  | 0 | 0 for a port where nothing listened, an address that dropped the packets (after 15 seconds) and a name that did not resolve |
| `memcached.accepting` | 1 |  | 0: clients are turned away at `-c` | 0 with 40 connections held against a limit of 32 |
| `memcached.connections_pct` | Below 70 | 70 to 90: raise `-c` before clients are turned away | Past 90 | 6 after the 40 had gone (2 of 32) |
| `memcached.rejected_connections_count`, `listen_disabled_count` | Flat |  | Rising: clients are turned away | 24 for the 40 connections asked of a limit of 32 |
| `memcached.hit_pct` (or `hits_count` and `misses_count` as rates) | Steady, at what the application expects | Falling: the cache holds less of what is asked for |  | 58: 100 hits, 70 misses (50 keys never stored, 20 expired) |
| `memcached.store_no_memory_count`, `memcached.memory.outofmemory_count` | Flat |  | Rising: stores fail (evictions off, `-M`, and the memory full) | 1696 refused of 4,000 stores into 8 MB with evictions off |
| `memcached.store_too_large_count` | Flat |  | Rising: items larger than `-I` are not cached | 1, for a 2 MB item past a 1 MB `-I` |
| `memcached.memory.allocated_pct` | Below 100, or at 100 with evictions slow | At 100 with `max_bytes` tagged `evictions=off`: the next stores fail |  | 100 for 12 MB stored into 8 MB |
| `memcached.memory.evictions_count` | Flat or slow | Rising steadily | Rising fast, with `last_evicted_idle_seconds` near 0 | 1696 of the 4,000 items stored into 8 MB, each never read |
| `memcached.memory.last_evicted_idle_seconds` | Hours: what it threw out had gone unused | Minutes: items still in use are thrown out | Near 0, with evictions rising: the cache is too small (raise `-m`, or add servers) | 0: items stored a second before were thrown out |

## How it was tested

**Tested** on 2026-11-29 by `tests/integration/backends/scripts/run-memcached.sh`, against `compose.memcached.yaml`: the official images of **Memcached 1.6.45, 1.6.21 and 1.5.22**, eight servers in trouble on purpose: **full**, 8 MB with 12 MB stored into it; **roomy**, 64 MB with hits, misses, items that expired and one too large; **noevict**, 8 MB with evictions off, filled until it refused; **conns**, a limit of 32 connections with 40 asked of it; **tls**, TLS only, its certificate for `localhost` from the run's own CA; **login**, a login asked for (`-Y`); and 1.5.22 and 1.6.21, each filled past 8 MB. The test's own client was bash's `/dev/tcp`.

- **On Fedora** (Fedora 44, bash 5.3, OpenSSL 3.5): both jobs against every server: full's evictions, each never read, the last one unread for 0 seconds; roomy's 100 hits and 70 misses, 20 of them expired, and the item too large; noevict's 1,696 refused stores, evictions off; conns at its limit (`up` 1, `accepting` 0, the run succeeding), then its 24 refused connections; TLS against the run's CA, and refused with no CA, by an address the certificate does not name, without TLS, and asked of a server without it; `MEMCACHED_OPENSSL` naming an `openssl`, and one not there; the login refused, and why; 1.5.22 (no rejected connections, no `store_` counters) and 1.6.21; then nothing listening, packets dropped (up 0 after 15 seconds), a name that does not resolve, and SSH's port (not Memcached): **33 passed, 0 failed**. Then `service-packs.sh` through Vigil, plain and TLS, and nothing listening: **11 passed, 0 failed** ([the console output](../../tests/integration/backends/reports/runs/2026-11-29/fedora/pack-memcached/console.txt)).
- **On macOS**, on the Intel Mac test machine (macOS 12.7.6, bash 3.2, its own `awk`, LibreSSL 2.8.3), against the same servers held on Fedora, through SSH tunnels: full, roomy, noevict, conns, the login, 1.5.22, and the four that cannot be reached or are not Memcached; TLS refused, saying macOS's own `openssl` cannot check the certificate: **13 passed, 0 failed**; through Vigil, **9 passed, 0 failed** ([the console output](../../tests/integration/backends/reports/runs/2026-11-29/macos/pack-memcached-macos/console.txt)).
- **On Windows**, on the HP test machine (Windows 11), under Windows PowerShell 5.1 and PowerShell 7, the same servers through SSH tunnels: the same as on Fedora, TLS among them, read and refused as there: **32 passed, 0 failed** (16 under each); through Vigil, **10 passed, 0 failed** under each ([the console output](../../tests/integration/backends/reports/runs/2026-11-29/windows/pack-memcached-windows/console.txt)).

**What the run taught the pack:**

- **A server that closes on an error loses the requests sent after it.** The pack first sent all its requests at once, then `quit`. Against a server asking for a login, Memcached answered `CLIENT_ERROR unauthenticated` and closed the connection with `quit` still unread on its side. That reset the connection, and the answer was lost before bash read it: the run said only "did not answer". Now the jobs send one request at a time, and stop at the first answer that is not stats.
- **At its limit, Memcached turns the monitor away too**, with `ERROR Too many open connections`. That is now a reading (`accepting` 0), not a failed run.
- **Memcached 1.5.22 counts every connection that closes as rejected**: hence `rejected_connections_count` from 1.6 on only.
- **`-c 16` is too few for Memcached 1.6 to start** with its four threads ("failed creating eventfd for worker thread: Too many open files"): the test's limit is 32, on one thread.
- **macOS's own `openssl` cannot check a certificate from `s_client`**: LibreSSL 2.8.3 on macOS 12 has neither `-verify_return_error` nor `-verify_hostname`, and would have connected to any server. The jobs look for both, and refuse TLS without them.
- **A full cache is normal**: 8 MB took 2,304 items of 3,000 bytes and threw out 1,696, every one of them never read.

---

[All packs](../README.md) · [Writing a pack](../../CONTRIBUTING.md#your-first-pack) · [The packs releases](https://github.com/godspeedhq/vigil/releases)

## Disclaimer

These scripts are provided "AS IS", WITHOUT WARRANTIES OR CONDITIONS OF ANY KIND, express or implied, including any warranty of title, non-infringement, merchantability or fitness for a particular purpose.

**Run them at your own risk.** Review them and test them on a non-production machine before you rely on them. You are responsible for deciding whether they are right for your systems.

In no event shall the authors, contributors or copyright holders be liable for any claim, damages or other liability, whether direct, indirect, incidental or consequential, including loss of data, downtime or business interruption, arising from the use of these scripts or the inability to use them.

The [Apache License 2.0](../../LICENSE) gives the full terms, and it takes precedence over this summary.
