# 12. Windows code signing: the scripts, then the MSI and winget (on hold)

One code-signing certificate does both jobs: Authenticode on Vigil's own
`.ps1` files, and signing an MSI. So they are one item. Backlog 33 (packages
that need a certificate) was folded in here on 2026-12-02.

On hold (owner, 2026-11-07): waits until a certificate is bought.

Backlog 11 (fixed) already signs every release with a project key, checked
by the installers and `vigil self update` on every platform. This item is the
signing Windows itself checks.

## The certificate

- Bought as an individual, so the publisher shown is the legal name;
  GodspeedHQ is not a registered company. Azure Artifact Signing takes
  individuals only in the US or Canada, so an OV certificate is the likely
  route from the UK.
- It must work from CI: certificates now need a token or cloud signing.

## 1. The scripts

Authenticode on every `.ps1` in a release, so Vigil runs on a host whose
execution policy is `AllSigned` (SPECIFICATION.md 17).

## 2. The MSI, then winget

| Format | Installs with | Needs |
| --- | --- | --- |
| MSI built with WiX, for Intune, Group Policy and SCCM | `msiexec /i vigil-….msi /qn` | the certificate |
| winget, from the MSI | `winget install GodspeedHQ.Vigil` | the MSI |

Not NSIS (an `.exe` wizard): companies ask for an MSI, and winget takes the
MSI. The macOS `.pkg` is not needed: MacPorts covers macOS (not_needed/34).

The groundwork from backlog 30 step 0 holds for an MSI as it does for Scoop:
a read-only program with an `app\PACKAGED` file naming the manager, the
upgrade command, the root and the service, so `vigil self update` and
`vigil service install` and `remove` refuse and name the MSI's way.

## Done when

- The certificate signs from CI.
- A release installs and runs on a Windows host set to `AllSigned`.
- A signed MSI installs, upgrades and removes Vigil silently on a clean
  Windows host, with the service registered and started.
- winget installs the MSI.
