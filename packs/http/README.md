# The http pack

HTTP and HTTPS URLs, checked the way a client meets them. For each URL you list, anywhere this machine can reach, the pack sends a GET and reads the answer: its **status code**, and how long the whole answer took. A URL is **up** when it answers with a status below 400. One that does not answer says why: an error status (**http_error**, with its code), **refused**, **no such host**, **unreachable**, **timeout**, a TLS certificate it cannot trust or a handshake that failed (**tls_failed**), or an answer that is not HTTP at all (**bad_answer**).

It is the check every site needs and most monitoring skips, because the server's own metrics are fine: nginx is up, the process is running, the port is open. Meanwhile the health endpoint answers 503 because the database behind it is gone, the login page redirects in a loop, the API returns 500 to every request after a deploy, the load balancer sends half the traffic to a backend that only answers with errors. The pack sees what the user sees.

**A redirect is an answer.** It is not followed: a 301 or 302 is up, with its status code, so a page that starts sending everyone to a login page shows as a status that changed. **The body is read and dropped**: nothing in it is checked, and nothing of it is kept.

**No login, and no secrets in tags.** The pack sends no credentials. A URL with a login in it (`https://user:password@host/`) is not checked at all (`bad_target`): it would put the password in the command line and in the tags. A URL's tag leaves out its query (after `?`), which can hold a token. Our test puts a password in one URL and a token in another, and finds neither in anything the pack printed or Vigil wrote.

1. `vigil pack enable http`, then in `vigil.config` set the job's `HTTP_TARGETS`: the URLs, separated by spaces.

   ```ini
   env = HTTP_TARGETS=https://example.com/ https://shop.example.com/health http://10.0.0.9:8080/status
   ```

   Each URL is tagged `target=<the URL, without its query or a login>`.

2. **For HTTPS from a private CA** (an internal CA, a Kubernetes cluster's, a Caddy or Traefik local CA), give the job the CA's certificate, in PEM. It is checked as well as the CAs the system trusts, not in their place:

   ```ini
   env = HTTP_CACERT=/etc/ssl/private/internal-ca.pem
   ```

   On Windows, trust the CA in Windows itself (the machine's Trusted Root Certification Authorities), which the job uses as it is: `HTTP_CACERT` is for Linux and macOS.

3. Each URL has `HTTP_TIMEOUT` seconds (10 by default) for the whole answer. The job runs every minute; `max_runtime = 10m` covers fifty URLs that all time out.

**A URL that is down is a reading**, `up 0` with why, and the run succeeds: alert on it in your backend. A run fails only when `curl` is missing, or `HTTP_CACERT` names a file that cannot be read.

**For a certificate's days to expiry**, the [tls](../tls/README.md) pack reads them; this pack says only whether HTTPS worked. For a port with no HTTP on it, the [tcp](../tcp/README.md) pack.

## What it needs

| | Linux | macOS | Windows |
| --- | --- | --- | --- |
| On the Vigil machine | `bash`, `curl`, `awk` (nearly every Linux has them) | the same: macOS has them | Nothing: PowerShell 5.1 or later |
| The targets | any HTTP or HTTPS URL that answers a GET | | |
| Access | network access to each URL, as a client would have; a proxy set for `curl` in the environment, or in Windows, is used as for any client | | |

## Its jobs

| Job | Reports | Every |
| --- | --- | --- |
| `http_urls` | For each URL: up or not, why not, the status code, how long the answer took. In all: the URLs, and those down | minute |

**`status_code` is there whenever an answer came**, up or not. Alert on `up 0`; graph `status_code` to see what changed: a health endpoint whose 200 turned into a 503, a page whose 200 turned into a 302.

**`response_ms` is the whole answer**, from connecting to the last byte. On Linux and macOS it is `curl`'s own measure. A URL that takes much longer than its habit is a server, or what is behind it, under strain.

**The reason is the same everywhere.** `curl` (Linux and macOS) and Windows' own HTTP client say why in their own words; the pack turns both into the same reasons. One difference we found: on Windows PowerShell 5.1, a server that closes the connection in an unusual way after an error page can read `bad_answer` where curl reads the error status.

<!-- grid:start -->
## Every metric, at a glance

Every job, every metric it prints and what it measures, and what good, watch and bad look like. It is the header of each job's script, laid out (`tools/pack-grid.py` writes it), so it says what the scripts say. A metric's full name is its job's name, then its own: `http.targets`.

```text
+--------------------------------------------------------------------------------------------------+
| http_urls   http.<metric>   every 1m                                                             |
+---------------+----------------------------------------------------------------------------------+
| targets       | the URLs in HTTP_TARGETS                                                         |
| targets_down  | of those, how many were not up                                                   |
| up            | 1 when it answered with a status below 400, else 0; tagged target=<the URL,      |
|               | without its query or a login> and reason=<ok, http_error, refused, no_such_host, |
|               | unreachable, timeout, tls_failed, bad_answer, bad_target>. http_error: a status  |
|               | of 400 or more; tls_failed: a certificate not trusted or not for the name, or a  |
|               | handshake that failed; bad_answer: not HTTP, or closed before answering;         |
|               | bad_target: not an http:// or https:// URL, or one with a login                  |
| status_code   | the status it answered with, when it answered                                    |
| response_ms   | the time from the start to the end of the answer (with the start of curl, a few  |
|               | ms), when it answered                                                            |
| ..._not_shown | how many a list left out past its limit (targets; the limit is in the script's   |
|               | header)                                                                          |
+---------------+----------------------------------------------------------------------------------+
| GOOD  up 1, with the status_code you expect (a 200 from a health endpoint; a 301 or 302 from a   |
|       page that sends you on); targets_down 0.                                                   |
| WATCH response_ms well above its usual; a status_code that changed (a 200 that is now a 302 to a |
|       login page).                                                                               |
| BAD   up 0 (reason says why: http_error with its status_code, 5xx a server broken, 4xx a page    |
|       gone or refused; refused or timeout, nothing answering; tls_failed, clients refusing it    |
|       too); targets_down above 0.                                                                |
+--------------------------------------------------------------------------------------------------+
```
<!-- grid:end -->

## What to alert on

Starting points, from the same figures the script's header explains; "In our tests" is what the targets made on purpose (below) showed. *Watch* is a warning: someone looks today. *Act* is critical: someone acts now.

| Metric | Healthy | Watch | Act | In our tests |
| --- | --- | --- | --- | --- |
| `http.up` (by `target`) | 1 |  | 0: `reason` says why | `http_error` (404 and 500), `timeout` (a page that waits forever, and a port that takes the connection and never answers), `tls_failed` (a certificate for another name; on Windows, a private CA's), `bad_answer` (a port that answers, not in HTTP), `refused`, `no_such_host`, `bad_target` (`ftp://`, and a URL with a password in it) |
| `http.status_code` (by `target`) | What it should be (200 from a health endpoint) | A change: 200 to 302 |  | 200, 301, 404, 500 |
| `http.targets_down` | 0 |  | Above 0: one alert for any of the above | 10 of 14 (11 on Windows, without the private CA) |
| `http.response_ms` (by `target`) | Its habit | Several times its habit |  | 1 ms for plain HTTP on Fedora, 12 ms for HTTPS; 41 to 316 ms on Windows, through two SSH tunnels |

## How it was tested

<!-- tested:start -->
**Tested** on 2026-11-28 by `tests/integration/backends/scripts/run-http.sh` (which tests the tcp pack too), against `compose.http.yaml`: **nginx 1.30.8** answering plain HTTP on one port (a 200, a health page, a 301, a 404, a 500, and a page that waits forever on an address that does not answer); HTTPS on another, with a certificate for `localhost` from a CA the run made; a port that answers, but not in HTTP (an SSH greeting); and a port that takes every connection and never answers. Besides: a port nothing listens on, a host that does not exist, an address that never answers, and an IPv6 address with no route to it. Fourteen URLs: the six plain pages; HTTPS by `localhost` (its name) and by `127.0.0.1` (not its name); the port that is not HTTP; the port that never answers; the port nothing listens on; the host that does not exist; an `ftp://` URL; a URL with a password in it; and one with a token in its query.

- **On Fedora** (Fedora 44, bash 5.3, curl 8.18): each URL's reading checked: up for the 200, the 301 (not followed) and HTTPS through the CA; `http_error` with 404 and 500; `timeout` for the page that waits and the port that never answers, each within `HTTP_TIMEOUT`; `tls_failed` for the wrong name; `bad_answer` for the SSH greeting; `refused`, `no_such_host`; `bad_target` for `ftp://` and the URL with a password, whose tag has no login; the token's URL tagged without its query. Neither the password nor the token in anything the job printed. Without the CA, HTTPS from it not trusted; a CA that cannot be read fails the run and says why; no URLs, none counted: **35 passed, 0 failed**, with the tcp pack's; then `service-packs.sh` through Vigil (enable, what it asks for, precheck, the job, every URL counted, those down counted, the metrics in the backend by URL, and neither secret anywhere Vigil wrote but the configuration it was given): **17 passed, 0 failed**, with the tcp pack's ([the console output](../../tests/integration/backends/reports/runs/2026-11-28/fedora/pack-http-tcp/console.txt)).
- **On Windows**, on the HP test machine (Windows 11) as an account that is not an administrator, against the same URLs through SSH tunnels: every reading under Windows PowerShell 5.1 and PowerShell 7, the same as on Fedora but HTTPS from the run's CA, which Windows does not trust (`tls_failed`, as designed: on Windows, a private CA is trusted in Windows); no secret printed: **58 passed, 0 failed**, with the tcp pack's; through Vigil, **15 passed, 0 failed** under each ([the console output](../../tests/integration/backends/reports/runs/2026-11-28/windows/pack-http-tcp-windows/console.txt)).
- **On macOS**, on the Intel Mac test machine (macOS 12.7.6, bash 3.2, its own curl 8.7.1 and awk), the same fourteen with the CA: each as on Fedora: **30 passed, 0 failed**, with the tcp pack's; through Vigil, **17 passed, 0 failed** ([the console output](../../tests/integration/backends/reports/runs/2026-11-28/macos/pack-http-tcp-macos/console.txt)).

**What the run taught the pack:**

- **curl 8 no longer says why it could not connect**: refused and unreachable are both "Could not connect to server". When curl says that, the job now makes a connection of its own to the URL's host and port, which does say.
- **A password in a URL would have been everywhere**: in the tags, in the backend, in every log line of the job. A URL with a login is not checked at all now (`bad_target`), and a URL's tag leaves out its query.
- **PowerShell 7 cannot check a certificate against a CA of its own choosing** in its HTTP client (the check runs on a thread PowerShell cannot run script on). So on Windows the trust is Windows' own, and a private CA is trusted in Windows, as any Windows client would need.
- **Windows PowerShell 5.1 offers old TLS versions alone** unless told; the job offers what Windows allows, as PowerShell 7 does.
<!-- tested:end -->

---

[All packs](../README.md) · [Writing a pack](../../CONTRIBUTING.md#your-first-pack) · [The packs releases](https://github.com/godspeedhq/vigil/releases)

## Disclaimer

These scripts are provided "AS IS", WITHOUT WARRANTIES OR CONDITIONS OF ANY KIND, express or implied, including any warranty of title, non-infringement, merchantability or fitness for a particular purpose.

**Run them at your own risk.** Review them and test them on a non-production machine before you rely on them. You are responsible for deciding whether they are right for your systems.

In no event shall the authors, contributors or copyright holders be liable for any claim, damages or other liability, whether direct, indirect, incidental or consequential, including loss of data, downtime or business interruption, arising from the use of these scripts or the inability to use them.

The [Apache License 2.0](../../LICENSE) gives the full terms, and it takes precedence over this summary.
