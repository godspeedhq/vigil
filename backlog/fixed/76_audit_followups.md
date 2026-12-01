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

## Closed

2026-12-01, bundled with the webhook backend (#320).

1. Fixed. The forwarder deletes a checkpoint it cannot read before writing
   the new one, so the new file gets its folder's ACL, as bash's rename gives
   a new file. `tests/integration/Logs.ps1` now checks the checkpoint is
   written anew and readable ("checkpoint unreadable: written anew"), where it
   used to give the ACL back itself; it fails without the fix.
   `Write-VigilFileAtomic` keeps `File.Replace` everywhere else: setting an
   ACL on every write would cost every run, and no other file Vigil rewrites
   is one it may be denied.
2. Not a bug: not reproduced. The same pack and the same test pass on the
   Server 2025 machine (30 checks directly, 8 through Vigil; evidence in
   `tests/integration/backends/reports/runs/2026-12-01/windows-server-2025/pack-iis`).
   IIS wrote requests to its log within 10 seconds there. The failing run
   came straight after `Enable-IIS.ps1 -Reset` had recreated the sites and
   pools, which also explains its "slow requests running in a worker".
