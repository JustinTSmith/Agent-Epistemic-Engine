#!/usr/bin/env bash
# Proves the agent-mode write rules bite. test_validator.sh only covers the
# schema checks on a store at rest; this covers the rules on a proposed change:
# canon is human-only, evidence is append-only, accepted decisions are
# immutable, and the 20-file diff budget.
#
# Each case builds a branch off a known-good base in a throwaway git repo,
# makes one change, and runs `validate.py --agent-mode` against it.
#
#   must_reject  the change must fail with the given message
#   must_accept  the change must pass
#   known_gap    the change SHOULD fail but currently passes. Recorded as
#                XFAIL so CI stays green. When the validator is fixed the
#                case reports XPASS and fails the suite, so the entry gets
#                moved to must_reject instead of silently rotting.
set -u
cd "$(dirname "$0")/.."
VALIDATOR="$PWD/scripts/validate.py"

STORE=$(mktemp -d)
trap 'rm -rf "$STORE"' EXIT

fail=0
xfail=0

g() { git -C "$STORE" "$@"; }

# In-place regex edit. `sed -i` differs between GNU and BSD (macOS).
sub() {
  # sub <file> <regex> <replacement>
  python3 - "$@" <<'PY'
import pathlib, re, sys
p = pathlib.Path(sys.argv[1])
p.write_text(re.sub(sys.argv[2], sys.argv[3], p.read_text(), flags=re.M))
PY
}

doc() {
  # doc <path> <type> <status> [confidence]
  local path=$1 type=$2 status=$3 conf=${4:-high} claim=${5-fact}
  local id
  id=$(basename "$path" .md)
  mkdir -p "$STORE/$(dirname "$path")"
  {
    echo "---"
    echo "id: $id"
    echo "type: $type"
    echo "title: $id"
    echo "status: $status"
    echo "updated: 2026-08-01"
    echo "confidence: $conf"
    if [ -n "$claim" ]; then echo "claim: $claim"; fi
    echo "sources:"
    echo "  - human:tester @ 2026-08-01"
    echo "---"
    echo "# $id"
  } >"$STORE/$path"
}

# --- base store: valid, committed on main ----------------------------------
g init -q -b main
g config user.name test
g config user.email test@example.invalid
g config commit.gpgsign false
doc canon/vision.md canon active
doc evidence/market/scan-2026-03.md evidence active medium
doc evidence/market/interviews-2026-04.md evidence active high ""
doc decisions/0001-pricing.md decision accepted
doc decisions/0002-channel.md decision proposed
g add -A
g commit -qm base

if ! out=$(python3 "$VALIDATOR" --root "$STORE" 2>&1); then
  echo "SETUP FAILED: base store is not schema-clean"
  echo "$out"
  exit 1
fi

# run_case <name> <mutation-function> -> sets $out and $code
run_case() {
  local name=$1 mutate=$2
  g checkout -q -b "case-$name" main
  "$mutate"
  g add -A
  g commit -qm "$name" --allow-empty
  out=$(python3 "$VALIDATOR" --root "$STORE" --agent-mode --base main 2>&1)
  code=$?
  g checkout -q main
  g branch -qD "case-$name"
}

must_reject() {
  local name=$1 mutate=$2 expected=$3
  run_case "$name" "$mutate"
  if [ "$code" -ne 0 ] && grep -qF "$expected" <<<"$out"; then
    echo "ok     reject  $name"
  else
    echo "FAIL   reject  $name (exit $code, wanted: $expected)"
    sed 's/^/         /' <<<"$out"
    fail=1
  fi
}

must_accept() {
  local name=$1 mutate=$2
  run_case "$name" "$mutate"
  if [ "$code" -eq 0 ]; then
    echo "ok     accept  $name"
  else
    echo "FAIL   accept  $name (exit $code)"
    sed 's/^/         /' <<<"$out"
    fail=1
  fi
}

known_gap() {
  # Passes as XFAIL unless the agent-mode rule itself fires. A schema error
  # does not count: a careful agent fixes the frontmatter as it moves a file.
  local name=$1 mutate=$2 expected=$3 why=$4
  run_case "$name" "$mutate"
  if [ "$code" -ne 0 ] && ! grep -qF "$expected" <<<"$out"; then
    echo "FAIL   gap     $name rejected for an unrelated reason (exit $code) -- fix the fixture"
    sed 's/^/         /' <<<"$out"
    fail=1
  elif [ "$code" -eq 0 ]; then
    echo "XFAIL  gap     $name -- $why"
    xfail=$((xfail + 1))
  else
    echo "XPASS  gap     $name now rejected -- move it to must_reject"
    sed 's/^/         /' <<<"$out"
    fail=1
  fi
}

# --- mutations ---------------------------------------------------------------
edit_canon()        { echo "agent edit" >>"$STORE/canon/vision.md"; }
add_canon()         { doc canon/new-strategy.md canon active; }
delete_canon()      { g rm -q canon/vision.md; }
edit_evidence()     { echo "revised" >>"$STORE/evidence/market/scan-2026-03.md"; }
delete_evidence()   { g rm -q evidence/market/scan-2026-03.md; }
edit_accepted()     { echo "changed mind" >>"$STORE/decisions/0001-pricing.md"; }
delete_accepted()   { g rm -q decisions/0001-pricing.md; }
over_budget()       { for i in $(seq -w 1 21); do doc "evidence/bulk/item-$i.md" evidence active; done; }

unclaimed_evidence() { doc evidence/market/new.md evidence active high ""; }
unclaimed_derived()  { add_derived; sub "$STORE/derived/market-summary.md" '^claim: .*\n' ''; }
non_ascii_dir()     { doc evidence/café/new.md evidence active high ""; }
symlinked_evidence() { doc notes/new.md evidence active high ""; sub "$STORE/notes/new.md" '^id: .*' 'id: new'; mkdir -p "$STORE/evidence"; ln -s ../notes/new.md "$STORE/evidence/new.md"; }
strip_claim()       { add_derived; g add -A; g commit -qm seed; g branch -qf claimbase; sub "$STORE/derived/market-summary.md" '^claim: .*\n' ''; }
add_evidence()      { doc evidence/market/scan-2026-09.md evidence active; }
edit_proposed()     { echo "more detail" >>"$STORE/decisions/0002-channel.md"; }
add_derived() {
  doc derived/market-summary.md derived active low interpretation
  # derived needs derived_from; splice it in after sources
  sub "$STORE/derived/market-summary.md" '^(  - human:tester.*)$' '\1\nderived_from:\n  - evidence/market/scan-2026-03.md' 
}
at_budget()         { for i in $(seq -w 1 20); do doc "evidence/bulk/item-$i.md" evidence active; done; }

# Rewrite a moved file so it is schema-valid in derived/, as a careful agent would.
as_derived() {
  sub "$1" '^type: .*' 'type: derived'
  sub "$1" '^claim: .*' 'claim: interpretation'
  sub "$1" '^(  - human:tester.*)$' '\1\nderived_from:\n  - evidence/market/interviews-2026-04.md' 
}
move_evidence_out() { mkdir -p "$STORE/derived"; g mv evidence/market/scan-2026-03.md derived/scan-2026-03.md; as_derived "$STORE/derived/scan-2026-03.md"; }
move_canon_out()    { mkdir -p "$STORE/derived"; g mv canon/vision.md derived/vision.md; as_derived "$STORE/derived/vision.md"; }
rename_accepted()   { g mv decisions/0001-pricing.md decisions/0003-pricing.md; sub "$STORE/decisions/0003-pricing.md" '^id: .*' 'id: 0003-pricing'; }
rename_derived()    { add_derived; g add -A; g commit -qm seed-derived; g mv derived/market-summary.md derived/market-rollup.md; sub "$STORE/derived/market-rollup.md" '^id: .*' 'id: market-rollup'; }
accept_proposed()   { doc decisions/0002-channel.md decision accepted; }
quoted_accepted()   { doc decisions/0004-surprise.md decision '"accepted"'; }
new_accepted()      { doc decisions/0004-surprise.md decision accepted; }

# --- the cases ---------------------------------------------------------------
echo "== agent-mode rules must reject forbidden changes =="
must_reject canon-edit        edit_canon      "touches canon/"
must_reject canon-add         add_canon       "touches canon/"
must_reject canon-delete      delete_canon    "touches canon/"
must_reject evidence-edit     edit_evidence   "tries to modify existing evidence"
must_reject evidence-delete   delete_evidence "tries to delete existing evidence"
must_reject accepted-edit     edit_accepted   "accepted decision was modified"
must_reject accepted-delete   delete_accepted "accepted decision was modified"
must_reject diff-budget-21    over_budget     "budget 20"
must_reject new-evidence-no-claim unclaimed_evidence "added without 'claim'"
must_reject new-derived-no-claim  unclaimed_derived  "added without 'claim'"

must_reject non-ascii-no-claim    non_ascii_dir      "added without 'claim'"
must_reject symlinked-evidence    symlinked_evidence "symlink"
# the claim already exists on the base here, so diff against that commit
g checkout -q -b case-strip main; strip_claim; g commit -qam strip
if out=$(python3 "$VALIDATOR" --root "$STORE" --agent-mode --base claimbase 2>&1) || ! grep -qF "'claim' was removed" <<<"$out"; then
  echo "FAIL   reject  claim-removed"; echo "$out"; fail=1
else
  echo "ok     reject  claim-removed"
fi
g checkout -q main; g branch -qD case-strip claimbase

echo
echo "== agent-mode rules must allow legitimate changes =="
must_accept evidence-append   add_evidence
must_accept derived-add       add_derived
must_accept proposed-edit     edit_proposed
must_accept diff-budget-20    at_budget
must_accept derived-rename    rename_derived

echo
echo "== the validator must fail closed when it cannot diff =="
out=$(python3 "$VALIDATOR" --root "$STORE" --agent-mode --base no-such-branch 2>&1)
code=$?
if [ "$code" -ne 0 ] && grep -qF "agent-mode checks did not run" <<<"$out"; then
  echo "ok     reject  unknown-base"
else
  echo "FAIL   reject  unknown-base (exit $code) -- agent mode must fail closed"
  sed 's/^/         /' <<<"$out"
  fail=1
fi

echo
echo "== renames and new ADRs must not slip past the rules =="
must_reject rename-evidence-out move_evidence_out "tries to delete existing evidence"
must_reject rename-canon-out    move_canon_out    "touches canon/"
must_reject rename-accepted     rename_accepted   "accepted decision was modified"
must_reject agent-accepts-adr   new_accepted      "new decision added as accepted"
must_reject agent-accepts-quoted   quoted_accepted "new decision added as accepted"
must_reject agent-accepts-proposed accept_proposed "proposed decision changed to accepted"

echo "== known gaps (should be rejected, currently are not) =="
echo "(none)"

echo
if [ $fail -eq 0 ]; then
  echo "ALL AGENT-MODE TESTS PASSED ($xfail known gap(s) recorded as XFAIL)"
else
  echo "AGENT-MODE TESTS FAILED"
fi
exit $fail
