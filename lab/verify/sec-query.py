#!/usr/bin/env python3
# sec-query.py: runs on obs-core-b for lab/verify/sec-receivers-check.sh (copied there, removed
# afterwards). Queries Loki on loopback per OrgID for the drill's markers and prints key=value
# lines. Stdlib only.
#   python3 sec-query.py <run-id> <since-epoch>
import json
import sys
import urllib.parse
import urllib.request

R, since = sys.argv[1], int(sys.argv[2])
TENANTS = {"a": "c3", "b": "c2"}
RAW = {"iban": "CH9300762011623852957", "pan": "4111111111111111", "ahv": "7569217076985",
       "hex": "444538392033373034"}  # hex of "DE89 3704": inside a hex-encoded argument


def query(org, q):
    p = urllib.parse.urlencode({"query": q, "start": str(since * 10**9), "limit": "5000", "direction": "forward"})
    req = urllib.request.Request("http://127.0.0.1:3100/loki/api/v1/query_range?" + p,
                                 headers={"X-Scope-OrgID": "security-tenant-" + org})
    with urllib.request.urlopen(req, timeout=30) as r:
        res = json.load(r)["data"]["result"]
    return [(s["stream"], v[1]) for s in res for v in s["values"]]


out = {}
allines = {}
for org in TENANTS:
    rows = query(org, '{stream="security"}')
    allines[org] = rows
    lines = [l for _, l in rows]
    for t in TENANTS:
        out["%s_has_%s" % (org, t)] = sum(1 for l in lines if ("cr-%s-%s-" % (R, t)) in l)
        out["%s_yara_%s" % (org, t)] = sum(1 for l in lines if "cloud_ref_canary" in l and ("/tmp/cr-%s-%s" % (R, t)) in l)
    out["%s_forged" % org] = sum(1 for l in lines if ("cr-%s-forged" % R) in l)
    out["%s_audit_canary" % org] = sum(1 for l in lines if 'key="cloud-ref-canary"' in l)
    # Labels of what came through the gateway; the drill's forged push goes to obs-core-b
    # directly with a pipeline certificate and carries its own (R-04 residual: root on
    # alloy-gw-a can write anything under that tenant's OrgID, never under another's).
    labels = sorted({json.dumps(s, sort_keys=True) for s, l in rows if ("cr-%s-forged" % R) not in l})
    out["%s_labels" % org] = ";".join(labels) if labels else "none"
    t = org
    for k in ("iban", "pan", "ahv"):
        mine = [l for l in lines if ("cr-%s-%s-%s" % (R, t, k)) in l]
        out["%s_%s_redacted" % (org, k)] = "yes" if mine and all(("[REDACTED:%s]" % k) in l and RAW[k] not in l for l in mine) else "no (%d lines)" % len(mine)
    hexl = [l for l in lines if ("cr-%s-%s-hex" % (R, t)) in l]
    out["%s_hex_redacted" % org] = "yes" if hexl and all("[REDACTED:hex]" in l for l in hexl) else "no (%d lines)" % len(hexl)
    for k, v in RAW.items():
        out["%s_raw_%s" % (org, k)] = sum(1 for l in lines if v in l)

for k in sorted(out):
    print("%s=%s" % (k, out[k]))
