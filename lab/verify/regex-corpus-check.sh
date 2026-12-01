#!/usr/bin/env bash
# regex-corpus-check.sh: redaction patterns against the positive and negative corpus (card
# regex-corpus, T6).
#
#   lab/verify/regex-corpus-check.sh
#
# Runs config/scrub/patterns.json over config/scrub/corpus.json with lab/verify/scrub (Go regexp:
# the RE2 engine Alloy's stage.replace uses, with its replace-the-capture-group semantics):
#   patterns   each compiles as RE2, has exactly one capture group, is used by the positive corpus
#   positive   every case comes out exactly as expected, and stays the same when scrubbed again
#   negative   every line comes out unchanged (UUIDs, hex IDs, timestamps, TLS13 HANDSHAKE COMPLETE)
#   mutants    known-bad variants must fail the corpus, so the corpus really guards against them:
#              generic IBAN (the Rev 1.1 over-redaction), PAN with optional separators (eats
#              UUIDs), undotted AHV without a keyword (eats order numbers)
# Writes evidence/regex-corpus-<timestamp>.json (local, gitignored). Bash 3.2. Needs go.
set -u

here=$(cd "$(dirname "$0")" && pwd)
repo=$(cd "$here/../.." && pwd)
cd "$repo" || exit 1
command -v go >/dev/null 2>&1 || { echo "go not found (brew install go)" >&2; exit 1; }
P=config/scrub/patterns.json
C=config/scrub/corpus.json
ts=$(date -u +%Y-%m-%dT%H:%M:%SZ)
stamp=$(date -u +%Y%m%dT%H%M%SZ)
mkdir -p evidence
out="evidence/regex-corpus-$stamp.json"
json_escape() { printf '%s' "$1" | tr -d '\r' | tr '\n' ' ' | sed 's/\\/\\\\/g; s/"/\\"/g'; }
checks=""
all_pass=true
n_pass=0; n_fail=0
record() { # name expected actual [quiet]
  pass=false
  [ "$2" = "$3" ] && pass=true
  [ -n "$checks" ] && checks="$checks,"
  checks="$checks{\"name\":\"$1\",\"expected\":\"$(json_escape "$2")\",\"actual\":\"$(json_escape "$3")\",\"pass\":$pass}"
  if [ "$pass" = true ]; then
    n_pass=$((n_pass + 1)); [ -z "${4:-}" ] && printf '  PASS  %s\n' "$1"
  else
    n_fail=$((n_fail + 1)); printf '  FAIL  %s\n        expected: %s\n        actual:   %s\n' "$1" "$2" "$3"; all_pass=false
  fi
}
tmp=$(mktemp -d); trap 'rm -rf "$tmp"' EXIT
bin="$tmp/scrub"
(cd lab/verify/scrub && go build -o "$bin" .) || { echo "build failed" >&2; exit 1; }

echo "==> regex corpus: $(python3 -I -c 'import json,sys; print(len(json.load(open(sys.argv[1]))["patterns"]))' "$P") patterns, $(python3 -I -c 'import json,sys; c=json.load(open(sys.argv[1])); print(len(c["positive"]), "positive,", len(c["negative"]), "negative")' "$C")"
"$bin" "$P" "$C" > "$tmp/results.tsv" || { echo "runner failed" >&2; exit 1; }
while IFS="$(printf '\t')" read -r name want got; do
  record "$name" "$want" "$got" quiet
done < "$tmp/results.tsv"
printf '  %s of %s corpus checks pass\n' "$n_pass" "$((n_pass + n_fail))"

# Mutants: replace one pattern's expression; the corpus must then fail somewhere.
mutant() { # label, pattern name, expression
  python3 -I - "$P" "$2" "$3" "$tmp/m.json" <<'PY'
import json, sys
p = json.load(open(sys.argv[1]))
hit = [x for x in p["patterns"] if x["name"] == sys.argv[2]]
assert hit, sys.argv[2]
hit[0]["expression"] = sys.argv[3]
json.dump(p, open(sys.argv[4], "w"))
PY
  f=$("$bin" "$tmp/m.json" "$C" | awk -F'\t' '$2!=$3' | wc -l | tr -d ' ')
  record "mutant.$1_caught" yes "$([ "$f" -gt 0 ] && echo yes || echo no)"
}
mutant generic_iban iban_de '([A-Z]{2}\d{2}[A-Z0-9 ]{11,30})'
mutant pan_optional_separators pan_visa_mc_16 '\b((?:4\d{3}|5[1-5]\d{2})(?:[ -]?\d{4}){3})\b'
mutant ahv_without_keyword ahv_keyword '\b(756\d{10})\b'

printf '{"test":"regex-corpus","timestamp":"%s","checks":[%s],"pass":%s}\n' "$ts" "$checks" "$all_pass" > "$out"
echo "    evidence: $repo/$out"
if [ "$all_pass" = true ]; then echo "==> PASS"; exit 0; fi
echo "==> FAIL"
exit 1
