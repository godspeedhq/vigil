# Copyright (c) Bankole Ogundero and the Vigil contributors
# SPDX-License-Identifier: Apache-2.0
#
# Provided "AS IS", WITHOUT WARRANTIES OR CONDITIONS OF ANY KIND, express or
# implied. Run it at your own risk: review it first, and test it before you
# rely on it. In no event shall the authors or copyright holders be liable
# for any claim, damages or other liability arising from its use. See the
# LICENSE file for the full terms.
#
#
# What each stand-in received since the last report, for webhooks-and-datadog.sh.
import json, os, sys
root, since = sys.argv[1], dict(zip(("dd", "chat", "oncall"), map(int, sys.argv[2:5])))
JOBS = ("backup_check", "disk_report", "cpu")
ENDS = ("succeeded", "failures", "warnings", "timeouts", "crashes")
for name, label in (("dd", "datadog  "), ("chat", "alerts   "), ("oncall", "oncall   ")):
    lines = open(f"{root}/{name}/requests.log").read().splitlines()
    st = f"{root}/{name}/status"
    down = open(st).read().strip() if os.path.exists(st) else ""
    note = f"   <- answered {down}, not delivered" if down else ""
    new = lines[since[name]:]
    if not new:
        print(f"  {label}  (nothing)")
    for l in new:
        rq = json.loads(l)
        b = json.loads(rq["body"])
        if name == "dd":
            outs = []
            for s in b.get("series", []):
                m = s["metric"]
                job, _, end = m.rpartition(".")
                if job in JOBS and end in ENDS:
                    ec = [t for t in s.get("tags", []) if t.startswith("exit_code:")]
                    outs.append(m + (" " + ec[0] if ec else ""))
            print(f"  {label}  {len(b.get('series', []))} series" + (": " + ", ".join(sorted(outs)) if outs else ", Vigil's own") + note)
        else:
            print(f"  {label}  {b['text']}{note}")
    print(f"#{name}={len(lines)}")
