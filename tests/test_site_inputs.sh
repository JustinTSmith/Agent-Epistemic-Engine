#!/usr/bin/env bash
# Proves decision statuses control what a site build receives
# (CONTEXT_PROTOCOL.md section 9). Each case starts from one known-good store
# in a throwaway git repo, changes one thing, and runs scripts/site_inputs.py.
set -u
cd "$(dirname "$0")/.."
SCRIPTS="$PWD/scripts"

STORE=$(mktemp -d)
trap 'rm -rf "$STORE"' EXIT
fail=0

g() { git -C "$STORE" "$@"; }

doc() {
  # doc <path> <type> <status> <updated> [extra frontmatter]
  mkdir -p "$STORE/$(dirname "$1")"
  printf -- '---\nid: %s\ntype: %s\ntitle: %s\nstatus: %s\nupdated: %s\nconfidence: high\nsources:\n  - human:tester @ 2026-08-01\n%s\n---\nPRIVATE REASONING\n' \
    "$(basename "$1" .md)" "$2" "$(basename "$1" .md)" "$3" "$4" "${5:-}" >"$STORE/$1"
}

g init -q -b main
g config user.name test
g config user.email test@example.invalid
g config commit.gpgsign false
doc evidence/scan.md evidence active 2026-08-01
doc decisions/0001-price.md decision accepted 2026-08-02
doc decisions/0002-channel.md decision proposed 2026-08-02
doc decisions/0003-seats.md decision rejected 2026-08-02
doc derived/fresh.md derived active 2026-08-03 $'derived_from:\n  - evidence/scan.md'
g add -A && g commit -qm base

run() { # run <mutation> -> $out (stdout), $err, $code
  g checkout -q -b case main
  "$1"
  g add -A && g commit -qm case --allow-empty
  out=$(python3 "$SCRIPTS/site_inputs.py" --root "$STORE" 2>"$STORE/.git/err"); code=$?
  err=$(cat "$STORE/.git/err")
  g checkout -q main && g branch -qD case
}

report() { # report <ok?> <name>
  if [ "$1" -eq 0 ]; then echo "ok     $2"; else
    echo "FAIL   $2 (exit $code)"; printf '%s\n%s\n' "$out" "$err" | sed 's/^/         /'; fail=1
  fi
}

builds() { # builds <name> <mutation> <python expression over d>
  run "$2"
  [ "$code" -eq 0 ] && python3 -c 'import json,sys
d = json.loads(sys.argv[1])
ids = lambda k: [x["id"] for x in d[k]]
sys.exit(0 if eval(sys.argv[2]) else 1)' "$out" "$3"
  report $? "$1"
}

blocks() { # blocks <name> <mutation> <message>; must also emit no inputs
  run "$2"
  [ "$code" -ne 0 ] && [ -z "$out" ] && grep -qF "$3" <<<"$err"
  report $? "$1"
}

nothing()  { :; }
replace()  { doc decisions/0004-new-price.md decision accepted 2026-08-02 $'supersedes:\n  - decisions/0001-price.md'; }
propose()  { doc decisions/0004-new-price.md decision proposed 2026-08-02 $'supersedes:\n  - decisions/0001-price.md'; }
rejected_replacement() { doc decisions/0004-new-price.md decision rejected 2026-08-02 $'supersedes:\n  - decisions/0001-price.md'; }
chain()    { replace; doc decisions/0004-new-price.md decision superseded 2026-08-02 $'supersedes:\n  - decisions/0001-price.md'
             doc decisions/0005-newer.md decision accepted 2026-08-02 $'supersedes:\n  - decisions/0004-new-price.md'; }
chain_via_rejected() { rejected_replacement; doc decisions/0005-newer.md decision accepted 2026-08-02 $'supersedes:\n  - decisions/0004-new-price.md'; }
orphan()   { doc decisions/0004-lost.md decision superseded 2026-08-02; }
cycle()    { replace; doc decisions/0001-price.md decision accepted 2026-08-02 $'supersedes:\n  - decisions/0004-new-price.md'; }
conflict() { doc evidence/new.md evidence active 2026-08-04 $'contradicts:\n  - decisions/0001-price.md'; }
draft_conflict() { doc evidence/new.md evidence draft 2026-08-04 $'contradicts:\n  - decisions/0001-price.md'; }
conflict_resolved()  { conflict; replace; }
conflict_corrected() { conflict; doc evidence/newer.md evidence active 2026-08-05 $'supersedes:\n  - evidence/new.md'; }
conflict_proposed()  { doc evidence/new.md evidence active 2026-08-04 $'contradicts:\n  - decisions/0002-channel.md'; }
old_derived()  { doc derived/old.md derived active 2026-08-01 $'derived_from:\n  - evidence/scan.md'; }
dead_basis()   { doc derived/dead.md derived active 2026-08-03 $'derived_from:\n  - decisions/0003-seats.md'; }
replaced_basis() { replace; doc derived/dead.md derived active 2026-08-03 $'derived_from:\n  - decisions/0001-price.md'; }
draft_derived(){ doc derived/wip.md derived draft 2026-08-03 $'derived_from:\n  - evidence/scan.md'; }
bad_status()   { doc decisions/0004-odd.md decision active 2026-08-02; }
bad_supersedes()  { doc decisions/0004-odd.md decision accepted 2026-08-02 $'supersedes:\n  - decisions/nope.md'; }
escaping_ref() { doc decisions/0004-odd.md decision accepted 2026-08-02 $'supersedes:\n  - decisions/../evidence/scan.md'; }
bad_contradicts() { doc evidence/new.md evidence active 2026-08-04 $'contradicts:\n  - evidence/scan.md'; }
scalar_contradicts() { doc evidence/new.md evidence active 2026-08-04 'contradicts: decisions/0001-price.md'; }

echo "== each status has its effect =="
builds accepted-binds          nothing "ids('binding') == ['0001-price']"
builds proposed-is-open        nothing "ids('open_questions') == ['0002-channel']"
builds rejected-is-not-live    nothing "ids('not_live') == ['0003-seats']"
builds superseded-is-dropped   replace "ids('binding') == ['0004-new-price'] and '0001-price' not in json.dumps(d)"
builds superseded-chain        chain   "ids('binding') == ['0005-newer']"
builds proposal-displaces-nothing  propose "ids('binding') == ['0001-price']"
builds rejection-displaces-nothing rejected_replacement "ids('binding') == ['0001-price']"
builds rejected-link-breaks-chain chain_via_rejected "ids('binding') == ['0001-price', '0005-newer']"
blocks superseded-without-replacement orphan "no accepted decision replaces it"
blocks supersedes-cycle        cycle   "supersedes itself"

echo
echo "== conflicting evidence stops the build until a human decides =="
blocks conflict-blocks         conflict "contradicts accepted decision decisions/0001-price.md"
blocks draft-evidence-still-conflicts draft_conflict "contradicts accepted decision"
builds new-decision-resolves   conflict_resolved  "ids('binding') == ['0004-new-price']"
builds corrected-evidence-resolves conflict_corrected "ids('binding') == ['0001-price']"
builds conflict-with-proposal-is-fine conflict_proposed "ids('binding') == ['0001-price']"

echo
echo "== stale synthesis is labelled, unfinished synthesis is left out =="
builds fresh-derived           nothing      "d['derived'][0]['stale_because'] == []"
builds older-than-decision     old_derived  "[x['stale_because'] for x in d['derived'] if x['id'] == 'old'] == [['decisions/0001-price.md']]"
builds rests-on-rejected       dead_basis   "[x['stale_because'] for x in d['derived'] if x['id'] == 'dead'] == [['decisions/0003-seats.md']]"
builds rests-on-replaced       replaced_basis "[x['stale_because'] for x in d['derived'] if x['id'] == 'dead'] == [['decisions/0001-price.md']]"
builds draft-left-out          draft_derived "ids('derived') == ['fresh']"

echo
echo "== traceable and private =="
builds records-commit          nothing "len(d['commit']) == 40"
builds omits-reasoning         nothing "'PRIVATE REASONING' not in json.dumps(d)"
doc decisions/0009-uncommitted.md decision accepted 2026-08-02
out=$(python3 "$SCRIPTS/site_inputs.py" --root "$STORE" 2>"$STORE/.git/err"); code=$?; err=$(cat "$STORE/.git/err")
[ "$code" -ne 0 ] && [ -z "$out" ] && grep -qF "uncommitted" <<<"$err"
report $? uncommitted-store-blocks
rm "$STORE/decisions/0009-uncommitted.md"

echo
echo "== the validator rejects references the build could not trust =="
blocks decision-status-unknown bad_status      "decision status 'active'"
blocks supersedes-missing      bad_supersedes  "supersedes 'decisions/nope.md'"
blocks supersedes-other-zone   escaping_ref    "supersedes 'decisions/../evidence/scan.md'"
blocks contradicts-non-decision bad_contradicts "contradicts 'evidence/scan.md'"
blocks contradicts-scalar      scalar_contradicts "contradicts must be a list"

echo
[ $fail -eq 0 ] && echo "ALL SITE-INPUT TESTS PASSED" || echo "SITE-INPUT TESTS FAILED"
exit $fail
