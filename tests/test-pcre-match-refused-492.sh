#!/bin/bash
# #492: a `match:` using PCRE syntax awk cannot compile reached the pre-tool hook and made
# it refuse EVERY tool call, because jit_bad_pattern() (common-awk.sh) did not know `(?` and
# rebuild-tsv.sh never ran the guard at all. Pins three things:
#   1. the guard refuses `(?` groups and lazy quantifiers, and keeps accepting the ordinary
#      `?` uses (positive controls, same fixture);
#   2. rebuild-tsv.sh refuses such a row at index time, names it, exits 1, and does not
#      write it, while a good rule beside it is still indexed;
#   3. a hook handed such a row anyway (an index built by an older rebuild) still fires the
#      good rule next to it instead of locking every call.
#
# Usage: bash tests/test-pcre-match-refused-492.sh
#
# jit-drive: none -- every check here runs the real guard / rebuild / hook against a
# synthetic project and greps their own output directly

set -uo pipefail

REPO="$(cd "$(dirname "$0")/.." && pwd)"
PASS=0
FAIL=0

pass() {
  PASS=$((PASS + 1))
  echo "  PASS: $1"
}
fail() {
  FAIL=$((FAIL + 1))
  echo "  FAIL: $1"
  shift
  local l
  for l in "$@"; do echo "    $l"; done
}

WORK="$(mktemp -d "${TMPDIR:-/tmp}/jit-pcre-492.XXXXXXXX" 2> /dev/null)" || {
  echo "  SKIPPED: could not create a work directory -- nothing was measured"
  exit 2
}
trap 'rm -rf "$WORK"' EXIT

# shellcheck disable=SC1091
. "$REPO/scripts/common.sh" > /dev/null 2>&1
if [ -z "${JIT_AWK_GUARD:-}" ]; then
  echo "  SKIPPED: JIT_AWK_GUARD is not defined after sourcing common.sh -- nothing was measured"
  exit 2
fi

verdict() {
  LC_ALL=C JIT_RX="$1" awk "$JIT_AWK_GUARD"'BEGIN { print jit_bad_pattern(ENVIRON["JIT_RX"]) }'
}

echo "== guard =="
for p in '\.foo(?!/bar)' '(?:x)' 'a.*?b' 'a+?b' 'ab??'; do
  v="$(verdict "$p")"
  if [ -n "$v" ]; then pass "refused: $p ($v)"; else fail "accepted a pattern awk cannot honour: $p"; fi
done
# Positive controls: every ordinary use of ? the guard must keep accepting. Without these a
# guard that refused every pattern containing a ? would satisfy the loop above.
for p in 'colou?r' '(ab)?c' 'a*b?' '\.foo\?' '[?]x' 'x[?+*]y' '(a|b)+c' 'a\?\?'; do
  v="$(verdict "$p")"
  if [ -z "$v" ]; then pass "accepted: $p"; else fail "refused an ordinary pattern: $p" "reason: $v"; fi
done

echo "== rebuild-tsv.sh =="
PROJ="$WORK/proj"
TOOLS="$PROJ/.claude/jit-context/tools/00-manual"
PATHS="$PROJ/.claude/jit-context/paths/00-manual"
mkdir -p "$TOOLS" "$PATHS"
printf '%s\n' '---' 'title: lookahead' 'description: d' 'tool: Bash' 'match: ~\.foo(?!/bar)' '---' 'body' > "$TOOLS/pcre.md"
printf '%s\n' '---' 'title: good' 'description: d' 'tool: Bash' 'match: ~git push' '---' 'body' > "$TOOLS/good.md"
printf '%s\n' '---' 'title: pathpcre' 'description: d' 'match: src/(?:a|b)' '---' 'body' > "$PATHS/pathpcre.md"
printf '%s\n' '---' 'title: pathgood' 'description: d' 'match: docs/' '---' 'body' > "$PATHS/pathgood.md"

OUT="$WORK/out.log"
(cd "$PROJ" && CLAUDE_PROJECT_DIR="$PROJ" bash "$REPO/scripts/rebuild-tsv.sh" > "$OUT" 2>&1)
rc=$?
TIDX="$TOOLS/00-index.tsv"
PIDX="$PATHS/00-index.tsv"
[ "$rc" -eq 1 ] && pass "exit 1 (a row was refused, the rest written)" || fail "expected exit 1, got $rc" "$(cut -c1-200 "$OUT")"
if grep -qF 'good.md' "$TIDX" 2> /dev/null && grep -qF 'pathgood.md' "$PIDX" 2> /dev/null; then
  pass "the good tool rule and the good path rule are indexed (control)"
else
  fail "good rules missing from the indexes -- the refusal checks below would be about nothing"
fi
if grep -qF 'pcre.md' "$TIDX" 2> /dev/null; then fail "the (? tool row was written to the index"; else pass "the (? tool row is not in the index"; fi
if grep -qF 'pathpcre.md' "$PIDX" 2> /dev/null; then fail "the (? path row was written to the index"; else pass "the (? path row is not in the index"; fi
if grep -qF 'pcre.md' "$OUT" && grep -qF 'pathpcre.md' "$OUT"; then
  pass "both refused entries are named in the report"
else
  fail "a refused entry is not named in the report" "$(cut -c1-300 "$OUT")"
fi

echo "== hook, handed a (? row by an older index =="
IDXDIR="$WORK/hookproj/.claude/jit-context"
mkdir -p "$IDXDIR/tools/00-manual"
for l in 00-manual 10-auto 20-grouped 30-crosscutting; do
  mkdir -p "$IDXDIR/paths/$l" "$IDXDIR/vocabulary/$l"
  : > "$IDXDIR/paths/$l/00-index.tsv"
  : > "$IDXDIR/vocabulary/$l/00-index.tsv"
done
{
  printf 'Bash\t%s\tpcre.md\tremind\t\t\n' '~\.foo(?!/bar)'
  printf 'Bash\tgit push\tgood.md\tremind\t\t\n'
} > "$IDXDIR/tools/00-manual/00-index.tsv"
echo "pcre body" > "$IDXDIR/tools/00-manual/pcre.md"
echo "good rule body" > "$IDXDIR/tools/00-manual/good.md"
HOUT="$(echo '{"tool_name":"Bash","tool_input":{"command":"git push origin main"}}' | CLAUDE_PROJECT_DIR="$WORK/hookproj" bash "$REPO/scripts/pre-tool-hook.sh" 2> /dev/null)"
if printf '%s' "$HOUT" | grep -qF 'good rule body'; then
  pass "the good rule still fires beside a (? row"
else
  fail "the hook did not fire the good rule" "$(printf '%s' "$HOUT" | cut -c1-300)"
fi
if printf '%s' "$HOUT" | grep -qF 'could not evaluate this call'; then
  fail "the hook fail-closed on a (? row (#397 lockout)"
else
  pass "no fail-closed lockout"
fi

echo
echo "Results: $PASS passed, $FAIL failed"
[ "$FAIL" -eq 0 ]
