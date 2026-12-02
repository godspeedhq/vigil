# Two webhooks beside Datadog, on Fedora (2026-12-02)

**Question:** with a Datadog backend and two webhooks on the same jobs, does each get what it should, and does one being down leave the others alone?

## Setup

- **Build:** Vigil 1.5.8, on Fedora.
- **Script:** `webhooks-and-datadog.sh`, with `report.py`. A throwaway Vigil root, three jobs, and three stand-ins from `tests/integration/mock-backend.py` on 127.0.0.1: one for Datadog, one for each webhook (`alerts`, `oncall`).
- **Jobs:** `backup_check` tells all three; `disk_report` tells Datadog and `alerts`; `cpu` tells Datadog only.

## Results

All in `console.txt`.

| Scene | Result |
| --- | --- |
| All succeed | Datadog gets the runs; the webhooks post nothing |
| All fail | Datadog gets the failures; `alerts` posts two changes, `oncall` one |
| They fail again | Datadog gets the runs; the webhooks post nothing |
| `alerts` answers 500, `backup_check` recovers | Datadog and `oncall` get it; `alerts` keeps it queued |
| `alerts` is back | it posts the recovery once |
| Datadog answers 503, `disk_report` recovers | `alerts` posts it; Datadog keeps it queued |
| Datadog is back | it gets the queued runs |
| A misspelt backend name in `backends` | precheck refuses it |

`oncall` was not taken down.
