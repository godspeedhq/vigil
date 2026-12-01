# vigil doctor --fix: build .NET's native images

A .NET update through Windows Update throws away .NET's native images and
queues new ones for when the machine is idle. A machine running Vigil is never
idle, so they are never built, and every Windows PowerShell start compiles
.NET itself. On a 4-core Server 2025 (2026-11-30) a start took 10.9 s, and the
machine sat at 100% CPU for 40 seconds of every minute. `vigil doctor` finds it
(16.7) and the README gives the two `ngen.exe executeQueuedItems` commands, but
the operator has to type them. Built with a script, they brought a start to
0.3 s (backlog notes for 1.5.6; the 1.5.6 release notes).

## Scope

`vigil doctor --fix` carries out the fixes doctor knows to be safe. Today
that is one: building .NET's queued native images.

- **What it runs:** `ngen.exe executeQueuedItems` from
  `%WINDIR%\Microsoft.NET\Framework64\v4.0.30319` and `Framework\v4.0.30319`,
  each where it exists. Microsoft's own tool, run again harmlessly, changing
  nothing but the images it builds.
- **Elevated only:** without an elevated prompt it says so and changes nothing.
- **Asks first:** it says what it will run and that it can take minutes at full
  CPU (12 on that server), then asks; `--yes` for scripts. Away from a console
  without `--yes`, it does nothing and says how.
- **Measures:** a PowerShell start before and after (median of 3), printed.
- **Progress:** a line while each ngen runs, so minutes with no output never
  look like a hang.
- **Never automatic:** the supervisor does not run it, though it runs as
  SYSTEM and could: minutes at full CPU at a time nobody chose is a surprise.
- **Both twins:** `vigil doctor --fix` exists on Linux and macOS too and says
  there is nothing to fix there.
- **Installers:** `install.ps1` runs elevated already; when the images are
  missing, it says so and names `vigil doctor --fix`. It does not run it.

## Questions

- Does any machine take long enough per ngen that a progress line should show
  more than that it is still running (ngen's own lines, say)?
- Any other doctor finding safe enough to fix the same way? None today:
  Defender exclusions and logging policies are the operator's (backlog 51).

## Done when

`vigil doctor --fix` builds the images on a machine without them, with a test
using `VIGIL_TEST_NGEN_MISSING` (22.4.6) for the asking, refusing and nothing-
to-fix paths, the specification (16.7) and the README's Windows section say
so, and the Server 2025 test machine has been fixed by it once.
