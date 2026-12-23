#!/usr/bin/env bash
# Proves the guardrails actually bite. A validator that never fails is theatre.
set -u
cd "$(dirname "$0")/.."
fail=0

echo "== the real store must be clean =="
python3 scripts/validate.py || fail=1

echo
echo "== the invalid fixtures must be rejected =="
out=$(python3 scripts/validate.py --root tests/fixtures/invalid 2>&1)
code=$?
echo "$out"
if [ $code -eq 0 ]; then
  echo "FAIL: invalid fixtures passed validation"; fail=1
fi

for expected in \
  "sourced only from 'agent:'" \
  "nested mapping is not allowed" \
  "must match filename stem" \
  "is in the future" \
  "does not match required grammar" \
  "does not exist" \
  "broken relative link"
do
  if ! grep -qF "$expected" <<<"$out"; then
    echo "FAIL: expected violation not detected: $expected"; fail=1
  fi
done

echo
echo "== claim field =="
STORE=$(mktemp -d)
trap 'rm -rf "$STORE"' EXIT

# put <path> <source> [extra frontmatter lines...]
put() {
  local path=$1 source=$2; shift 2
  local zone=${path%%/*} id type
  id=$(basename "$path" .md)
  type=${zone%s}; [ "$zone" = evidence ] && type=evidence
  mkdir -p "$STORE/$(dirname "$path")"
  {
    printf -- '---\nid: %s\ntype: %s\ntitle: %s\n' "$id" "$type" "$id"
    [ "$zone" = decisions ] && echo "status: proposed" || echo "status: active"
    printf 'updated: 2026-08-01\nconfidence: low\nsources:\n  - %s @ 2026-08-01\n' "$source"
    [ $# -gt 0 ] && printf '%s\n' "$@"
    echo "---"
  } >"$STORE/$path"
}

# claim_case <name> <exit> <text that must appear, or "">  (builds from $STORE, then empties it)
claim_case() {
  local out code
  out=$(python3 scripts/validate.py --root "$STORE" 2>&1); code=$?
  if [ $code -eq "$2" ] && grep -qF "$3" <<<"$out"; then
    echo "ok     $1"
  else
    echo "FAIL   $1 (exit $code, wanted $2: $3)"; echo "$out"; fail=1
  fi
  rm -rf "${STORE:?}"/*
}

from=("derived_from:" "  - evidence/base.md")
base() { put evidence/base.md human:t "claim: fact"; }

put evidence/a.md human:t "claim: opinion";                 claim_case bad-value 1 "claim must be one of"
put evidence/a.md human:t "claim:" "  - fact";              claim_case list-value 1 "claim must be one of"
put evidence/a.md human:t "claim: assumption";              claim_case no-check 1 "needs a 'check:'"
base; put derived/d.md agent:m "claim: fact" "${from[@]}";  claim_case derived-fact 1 "may not be 'fact' in derived/"
put evidence/a.md agent:m "claim: fact";                    claim_case agent-fact 1 "only from 'agent:'"
put evidence/a.md doc:mail "claim: interpretation";         claim_case doc-interpretation 1 "needs a human: or interview: source"
put evidence/a.md agent:m "claim: assumption" "check: ask"; claim_case agent-assumption 1 "only from 'agent:'"

put evidence/a.md human:t "claim: interpretation";          claim_case human-interpretation 0 "0 error(s)"
put evidence/a.md human:t "claim: assumption" "check: ask"; claim_case human-assumption 0 "0 error(s)"
base; put derived/d.md agent:m "claim: assumption" "check: ask" "${from[@]}"; claim_case agent-derived-assumption 0 "0 error(s)"

put evidence/a.md human:t; put evidence/b.md human:t;       claim_case legacy-warns 0 "2 file(s) have no 'claim'"

guess() { put evidence/guess.md human:t "claim: assumption" "check: ask"; }
cite=doc:evidence/guess.md
guess; put decisions/0001-x.md $cite;                       claim_case decision-on-assumption 0 "rests on an unchecked assumption"
guess; put decisions/0001-x.md $cite
put evidence/checked.md human:t "claim: fact" "supersedes:" "  - evidence/guess.md"
claim_case assumption-resolved 0 "0 warning(s)"

base; mkdir -p "$STORE/evidence/notes.md"; ln -s /nonexistent "$STORE/evidence/gone.md"
claim_case odd-paths-do-not-crash 0 "0 error(s)"
put evidence/a.md human:t "claim: assumption" 'check: " "';    claim_case blank-check 1 "needs a 'check:'"
put evidence/a.md human:t "claim: assumption" "check: # TODO"; claim_case comment-check 1 "needs a 'check:'"
base; put derived/d.md agent:m "claim: interpretation" "${from[@]}"; put evidence/l.md doc:derived/d.md "claim: fact"
claim_case laundered-synthesis 1 "only from 'agent:'"
guess; put decisions/0001-x.md doc:./evidence/guess.md;     claim_case path-spelling 0 "rests on an unchecked assumption"
guess; put decisions/0001-x.md $cite
put evidence/checked.md human:t "supersedes:" "  - evidence/guess.md"
claim_case unclassified-does-not-resolve 0 "rests on an unchecked assumption"
guess; put decisions/0001-x.md $cite
put evidence/again.md human:t "claim: assumption" "check: ask" "supersedes:" "  - evidence/guess.md"
put evidence/checked.md human:t "claim: fact" "supersedes:" "  - evidence/again.md"
claim_case resolved-through-chain 0 "0 warning(s)"

echo
[ $fail -eq 0 ] && echo "ALL TESTS PASSED" || echo "TESTS FAILED"
exit $fail
