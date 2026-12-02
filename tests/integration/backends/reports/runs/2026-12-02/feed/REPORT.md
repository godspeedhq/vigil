# The feed backend, in a real reader and on Fedora (2026-12-02)

**Question:** does `type = feed` (SPECIFICATION.md 15.3, backlog 80) write a feed that a real reader shows properly, and does it behave as the specification says outside the test suite: every outcome, a crash halfway, a quiet day, a web folder, and 50 entries?

## Setup

- **Build:** `main` after #324, the code tagged `v1.5.9`.
- **Fedora:** each script makes a throwaway Vigil root with `mktemp -d`, runs jobs with `vigil run` and ticks with `vigil supervise --once`, and deletes the root afterwards. `VIGIL_TEST_SENDER_BATCH=0` sends each tick's events at once.
- **The webhook beside the feed:** `tests/integration/mock-backend.py`, on 127.0.0.1.
- **Thunderbird on Windows 11:** a local feed account (New Account, Feeds) with no email account, subscribed to a feed made by the same kind of run on Fedora and served from the Windows machine at `http://127.0.0.1:8765/changes.atom` by `python -m http.server`.

## Results

| What | Where | Result |
| --- | --- | --- |
| Seven runs, a feed and a webhook side by side | `01-feed-and-webhook.txt` | 3 entries, 2 posts, as the rules say |
| The file read by Python's XML parser as Atom | `01-feed-and-webhook.txt` | root `{http://www.w3.org/2005/Atom}feed` |
| The sender stopped after writing the feed (`VIGIL_FAULT=feed.after_write`) | `01-feed-and-webhook.txt` | written once, read again, still 4 entries, 4 distinct ids |
| `entries = 2` | `01-feed-and-webhook.txt` | the 2 newest kept, newest first |
| One job through succeeded, warning, failed, timed_out, unknown and back | `02-outcomes-quiet-published-size.txt` | 5 entries; `unknown` counts as failed (15.3, 14.2), so it adds one only after a different outcome |
| Three successful runs on a quiet day | `02-outcomes-quiet-published-size.txt` | the file's modified time unchanged |
| `path` in a web server's folder | `02-outcomes-quiet-published-size.txt` | `200`, `Content-type: application/atom+xml` |
| 60 changes with the default `entries` | `02-outcomes-quiet-published-size.txt` | 50 entries, 50 distinct ids, 23,679 bytes |
| Thunderbird | `thunderbird.png` | 5 messages, newest first, the sentence as the subject, the details a line each; a new entry appeared on Get Messages |

![Thunderbird showing the Vigil feed: five messages, the newest open with its details a line each](thunderbird.png)

## Notes

- `vigil run` alone doesn't enforce `max_runtime`: the supervisor does, on its ticks (10.3). The timed-out run was started in the background and a tick ran 5 seconds in.
- Thunderbird is the only reader tested. The first version wrote the details as plain text, and Thunderbird ran them together on one line; they are HTML (`<br>`) since #323.
