#!/usr/bin/env python3
# v03-query.py: runs on obs-core-b for lab/verify/v03-check.sh (copied there, removed afterwards).
# Reads the drill's app-log lines per OrgID from Loki on loopback and prints key=value lines.
#   python3 v03-query.py <run-id> <since-epoch> <negatives.json>
import json
import sys
import urllib.parse
import urllib.request

R, since, negfile = sys.argv[1], int(sys.argv[2]), sys.argv[3]
NEG = json.load(open(negfile))
RAW = ["CH9300762011623852957", "4111111111111111", "7569217076985", "jane@example.ch"]


def lines(org):
    p = urllib.parse.urlencode({"query": '{stream="app"} |= "cr-%s-"' % R, "start": str(since * 10**9),
                                "limit": "5000", "direction": "forward"})
    req = urllib.request.Request("http://127.0.0.1:3100/loki/api/v1/query_range?" + p,
                                 headers={"X-Scope-OrgID": org})
    with urllib.request.urlopen(req, timeout=30) as r:
        return [v[1] for s in json.load(r)["data"]["result"] for v in s["values"]]


def parsed(ls):
    out = []
    for l in ls:
        try:
            out.append(json.loads(l))
        except ValueError:
            out.append({"_raw": l})
    return out


o = {}
a = parsed(lines("app-tenant-a"))
b = parsed(lines("app-tenant-b"))
o["a_count"] = len(a)
o["b_count"] = len(b)
o["a_has_b_marker"] = sum(1 for x in a if ("cr-%s-b" % R) in json.dumps(x))
o["b_has_a_marker"] = sum(1 for x in b if ("cr-%s-a" % R) in json.dumps(x))

# Tenant A (C3): allowlist.
allow = [x for x in a if x.get("request_id") == "cr-%s-a-allow" % R]
o["a_allow_present"] = len(allow)
o["a_allow_keys"] = ",".join(sorted(allow[0].keys())) if allow else "none"
o["a_plain_line_dropped"] = "yes" if not any(("cr-%s-a-plain" % R) in json.dumps(x) for x in a) else "no"
field = [x for x in a if x.get("service") == "cr-%s-a-field" % R]
o["a_field_pii_redacted"] = field[0].get("request_id") if field else "missing"
neg = [x for x in a if x.get("service") == "cr-%s-a-neg" % R]
o["a_negative_fields"] = "%s|%s" % (neg[0].get("event_code"), neg[0].get("request_id")) if neg else "missing"

# Tenant B (C2): free text kept, regex redacts.
pii = [x for x in b if x.get("request_id") == "cr-%s-b-pii" % R]
o["b_pii_message"] = pii[0].get("message") if pii else "missing"
negb = {x.get("request_id"): x.get("message") for x in b if str(x.get("request_id", "")).startswith("cr-%s-b-neg-" % R)}
o["b_negatives_received"] = len(negb)
o["b_negatives_changed"] = sum(1 for i, n in enumerate(NEG) if negb.get("cr-%s-b-neg-%02d" % (R, i)) != n)

# Raw values anywhere, except in the corpus negatives: two of them embed a test value inside a
# longer hex ID on purpose (no word boundary) and must pass untouched.
o["raw_values_anywhere"] = sum(1 for x in a + b if not str(x.get("request_id", "")).startswith("cr-%s-b-neg-" % R)
                               for v in RAW if v in json.dumps(x))
for k in sorted(o):
    print("%s=%s" % (k, o[k]))
