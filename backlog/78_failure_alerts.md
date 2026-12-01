# Being told when a job fails, with no monitoring backend

Vigil runs scripts reliably with no monitoring backend at all: schedules,
overlap, `max_runtime`, recovery and the service work the same, and since
the idle-sender fix nothing is sent when no backend is configured (4.5). What
it does not do then is tell anyone that a run failed. Without a backend, a
failure is found only by someone looking: `vigil status`, `jobs.log`, the
job's log. For someone using Vigil to run their scripts reliably, not to
monitor, that is the gap (user, 2026-12-01).

## Scope

A way to be told when a job's runs start failing, and when they recover,
that needs no monitoring stack.

- **When:** on a change, not on every run: the first run that ends badly
  (`failed`, `timed_out`, `crashed`, `abandoned`; `missed` too?) after one
  that did not, and the first good one after. A job failing every minute
  says so once, not 1,440 times a day.
- **What it carries:** the instance, host, job, outcome, reason, exit code,
  run id and time, and where the job's log is. Never a secret, never the
  job's output beyond what its log already holds.
- **How it is delivered** (to choose):
  1. **A command** the operator names (`notify_command`), run with those as
     environment variables: the most general (mail, `curl`, a ticket), no
     credentials in Vigil, but on Windows another PowerShell each time.
  2. **A webhook** (`notify_url`): an HTTPS POST of a small JSON body, which
     Slack, Teams, Discord, ntfy and most chat tools accept, with the URL
     from `env:` or `secret:` like a backend's credential.
  3. Both, the command for anything the webhook cannot do.
- **Never blocking:** delivered by Vigil's own worker, as the sender and the
  log forwarder are (4.5): detached, bounded in time, retried with backoff,
  so a notification that cannot be delivered never delays a tick or a run.
- **Both twins**, the same configuration and the same body.

## Questions

- Command, webhook or both? (Recommendation: the webhook first, since it
  needs nothing installed; the command after, if asked for.)
- Per job, in `[defaults]`, or one `[notify]` section for every job, with a
  job able to turn it off?
- Should `missed` (the supervisor was down past `late_start_window`) count?
- Should Vigil itself say when it cannot run: a configuration rejected at
  start, the supervisor restarting in a loop? (The supervisor is the one
  that would have to say it.)
- With a backend configured as well, does it still notify? (Recommendation:
  yes, if configured: alerting from metrics and a direct message are
  different things, and the operator chose both.)

## Done when

The chosen delivery works on Linux, macOS and Windows, both twins alike, with
a test that a failing job notifies once and its recovery once, and the
specification and README say how to set it up.
