# A feed backend: the webhook's changes, written as an Atom feed

The webhook backend (15.3, backlog 78) posts when a job's run ends
differently from its last one. Posting needs a receiver, and at work a
receiver may not be allowed: Teams' webhook workflow was suspended by an
organisation's data policy (backlog 79). A feed turns it round: Vigil writes
a file and sends nothing anywhere; whoever wants to know subscribes to it
(user, 2026-12-02).

## Decided

- **A backend type, `feed`**, like `webhook`: none configured, none written.

  ```ini
  [backend.changes]
  type = feed
  ; the default: feed/<backend name>.atom
  path = feed/changes.atom
  ; the newest kept, 1 to 1000
  entries = 50
  ```

- **The same changes as the webhook**, by the same rules: an entry when a
  job's run ends differently from its last one; a job's first run only if it
  did not succeed; the outcome read where the supervisor reads it (11.3).
  Each feed keeps its own last outcomes, in `state/backends/<name>.jobs`.
- **Written, never served.** Vigil runs no web server. The file is written
  atomically, like the `file` backend's; publishing it (a web server, a file
  share, a reader on the same machine) is up to whoever wants it.
- **Atom 1.0** (RFC 4287), not RSS 2.0: its ids and dates are defined, and
  every reader understands it. Each entry: a title with the webhook's
  sentence, a stable id, the time the run ended, and the details as HTML,
  a line each (Thunderbird runs the lines of plain text together).
  The newest first; at most `entries`.
- **Never twice.** An entry's id is derived from the job, the run and its
  outcome, so a batch read again after a crash replaces an entry rather than
  adding it twice. The entries are kept in `state/backends/<name>.feed` and
  the file is written from them.
- **A backend like any other:** the spool, fan-out, `max_age`, `enabled`, and
  a job's `backends =` choosing which jobs it hears about.

## Done when

`type = feed` works on Linux, macOS and Windows, both twins alike, with
tests that the file is well-formed Atom with the required elements, that a
failing job adds one entry and its recovery one more, that a healthy job adds
none, that `entries` caps the file, and that a batch read twice adds nothing
twice. The specification (15.3) and the README say how to set it up, and
which readers it has been tested with.

## Closed

2026-12-02. Both twins (`Backends.ps1`, `backends.sh`, the senders and
validation); `tests/integration/feed.sh` and `Feed.ps1` (31 checks each), in
CI on Linux, macOS and Windows (PowerShell 5.1 and 7); specification 15.3,
README "Or a feed you subscribe to" (#323). Tested in Thunderbird, as a feed
account with no email: the entries listed newest first, the details a line
each, and a new entry picked up when it fetched again. Other readers aren't
tested yet.
