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
  type     = webhook
  endpoint = env:ALERTS_WEBHOOK_URL
  ```

  It is a backend like the others: `enabled`, `timeout`, `ca_file`, the
  spool, the sender's retries and backoff, `max_age`, a job's `backends =`
  to choose which jobs it hears about. `endpoint` may be a secret reference,
  since a chat tool's webhook URL carries its secret; `header_name` and
  `header_value` add a header. With other backends configured too, each
  receives what it receives.
- **On a change of outcome, not every run, and Vigil does not judge.** A
  post whenever a job's run ends differently from its last one, the body
  saying both outcomes: the receiver decides what matters. The outcomes are
  the run's own: `succeeded`, `warning`, `failed`, `timed_out`, `crashed`.
  Vigil's own counters (`missed`, `abandoned_launches`) are not runs.
- **The body:** JSON with `text` (Slack, Mattermost) and
  `content` (Discord) holding the same sentence, and `vigil` with the details
  as strings: instance, host, job, outcome, previous, exit code, run id,
  time. (Google Chat refuses the extra fields: not supported, backlog 79.)
- **The first run seen for a job** (a new webhook, a new job): posted only
  if it did not succeed, so a webhook never announces every healthy job.

## Done when

`type = webhook` works on Linux, macOS and Windows, both twins alike, with
tests against a local HTTP listener that a failing job posts once, its
recovery once, a job that is fine nothing, and a webhook that is down is
retried without delaying runs; the specification (15.3) and README say how
to set it up.

## Closed

2026-12-01. Both twins (`Backends.ps1`, `backends.sh`, the senders and
validation); `tests/integration/webhook.sh` and `Webhook.ps1` (23 checks each,
against `mock-backend.py`), in CI; specification 15.3, README "Being told
when a job fails". The planned examples in `tests/mocks` already used
`endpoint` and a header, so the key is `endpoint`, as for every backend.
