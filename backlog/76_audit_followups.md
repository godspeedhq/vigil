# What fixing the audit's bugs found

Two findings from fixing backlog 75 (#312), left for a branch of their own.
Each is to be confirmed first: a test that fails, then the fix.

## Scope

1. Windows: `Write-VigilFileAtomic` replaces a file with `File.Replace`, which
   carries the old file's ACL over. A log-forwarding checkpoint denied by an
   ACL stays unreadable after it is written again, so that file is sent from
   its start on every run (bash's rewrite makes it readable). (75.30)
2. `tests/windows-server/Run-Iis.ps1`: on Server 2025 on 2026-11-30 its eight
   log checks (and "slow requests running") failed, on main as on the fix
   branch, while the log job read the same traffic correctly by hand after
   IIS had flushed its log. The test's timing, not the pack: to look at.
   (75.31)

## Done when

Each is either fixed with a test that failed before it, both twins alike,
or shown not to be a bug.
