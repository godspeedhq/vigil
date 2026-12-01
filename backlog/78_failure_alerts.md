# A webhook backend: told when a job fails, and when it recovers

Vigil runs scripts reliably with no monitoring backend at all, and with none
configured it sends nothing (4.5, #318). What it cannot do then is tell anyone
a run failed: that is found only by looking (`vigil status`, `jobs.log`, the
job's log). Someone using Vigil to run their scripts, not to monitor, may
still want to be told (user, 2026-12-01).

## Decided (user, 2026-12-01)

- **A backend type, `webhook`**, not a separate setting. No backend
  configured, nothing sends; a webhook is there only if someone writes one:

  ```ini
  [backend.alerts]
  type = webhook
  url  = env:ALERTS_WEBHOOK_URL
  ```

  It is a backend like the others: `enabled`, `timeout`, the URL from `env:`
  or `secret:`, a job's `backends =` to choose which jobs it hears about, the
  spool, the sender's retries and backoff, `max_age`. With other backends
  configured too, each receives what it receives; nothing special.
- **On a change, not every run.** The webhook keeps each job's last state
  and posts once when a job goes from good to bad, and once when it comes
  back. A job failing every minute says so once.
- **Bad is any run outcome but `succeeded`**: `failed`, `timed_out`,
  `crashed` (and whatever else a run ends as that is not success). Vigil's
  own counters (`missed`, `abandoned` launches) are left out at first.
- **The body:** JSON with both `text` (Slack, Mattermost, Google Chat) and
  `content` (Discord), a sentence a person reads, plus the details: instance,
  host, job, outcome, reason, exit code, run id, time. A format setting only
  if someone needs one.
- **The first event for a job** (a new webhook, a new job, a reset state):
  posted only if the job is failing; a job that is fine is not announced.

## Questions

- Nagios `warning` (exit 1 under `exit_codes = nagios`): bad, or a level of
  its own?
- Where the per-job state lives (`state/backends/<name>.jobs`?), and what
  happens to a job's entry when the job is removed.

## Done when

`type = webhook` works on Linux, macOS and Windows, both twins alike, with
tests against a local HTTP listener that a failing job posts once, its
recovery once, a job that is fine nothing, and a webhook that is down is
retried without delaying runs; the specification (6, 15) and README say how
to set it up.
