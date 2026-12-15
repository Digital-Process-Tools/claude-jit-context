#!/usr/bin/env bash
# #493: an entry reached only through GENERIC keywords is delivered as a summary
# (#232) and, before this, came back on every prompt and tool call repeating the word,
# with no byte record. Now the summary is remembered under its OWN mark
# (summary-loc:...) in the same vocab-shown file -- so it ages and clears with the
# other marker kinds -- and its bytes are recorded. The mark is not the full entry's
# mark, so a later specific match still delivers the full body (#232).
#
# jit-drive: assert_contains contains capture
# jit-drive: assert_not_contains not_contains capture
#
# Usage: bash tests/test-generic-summary-once-493.sh

set -uo pipefail

REPO="$(cd "$(dirname "$0")/.." && pwd)"
SCRIPTS="$REPO/scripts"
PASS=0
FAIL=0

ok() {
  PASS=$((PASS + 1))
  echo "  PASS: $1"
}
bad() {
  FAIL=$((FAIL + 1))
  echo "  FAIL: $1"
  shift
  [ $# -eq 0 ] || echo "    $*"
}
assert_contains() {
  local desc="$1" out="$2" want="$3"
  if grep -qF -- "$want" <<< "$out"; then
    ok "$desc"
  else
    bad "$desc" "expected to contain: $want"
    echo "    got: $(printf '%s' "$out" | tr '\n' ' ' | cut -c1-300)"
  fi
}
assert_not_contains() {
  local desc="$1" out="$2" unwanted="$3"
  if grep -qF -- "$unwanted" <<< "$out"; then
    bad "$desc" "must NOT contain: $unwanted"
    echo "    got: $(printf '%s' "$out" | tr '\n' ' ' | cut -c1-300)"
  else
    ok "$desc"
  fi
}

ROOT="$(mktemp -d 2> /dev/null || mktemp -d -t jit493)"
trap 'chmod -R u+rwX "$ROOT" 2>/dev/null; rm -rf "$ROOT"' EXIT

# One project per section so a mark from one never reaches the next.
new_project() {
  local p="$ROOT/proj-$1" d
  d="$p/.claude/jit-context/vocabulary/00-manual"
  mkdir -p "$d"
  {
    printf -- '---\ntitle: Generic entry title\n'
    printf 'description: Generic entry description line.\n'
    printf 'keywords: context, uniquespecifictoken493\n---\n\n'
    printf 'BODY-MARKER-FOR-generic-entry\nA gotcha only the full body carries.\n'
  } > "$d/generic-entry.md"
  CLAUDE_PROJECT_DIR="$p" bash "$SCRIPTS/rebuild-tsv.sh" > /dev/null 2>&1
  printf '%s' "$p"
}
state_of() { printf '%s' "$1/.claude/jit-context/.discovery/state"; }

run_prompt() {
  local p="$1" sid="$2" text="$3"
  printf '{"session_id":"%s","prompt":"%s"}' "$sid" "$text" \
    | CLAUDE_PROJECT_DIR="$p" bash "$SCRIPTS/pre-prompt-hook.sh" 2> /dev/null
}
run_tool() {
  local p="$1" sid="$2" path="$3"
  printf '{"session_id":"%s","tool_name":"Read","tool_input":{"file_path":"%s"}}' "$sid" "$path" \
    | CLAUDE_PROJECT_DIR="$p" bash "$SCRIPTS/pre-tool-hook.sh" 2> /dev/null
}
has_line() { grep -qxF -- "$2" <<< "$(slurp "$1")"; }
slurp() { if [ -f "$1" ]; then cat "$1"; else printf '(absent)'; fi; }

SUMKEY="summary-loc:vocabulary:00-manual:generic-entry.md"
FULLKEY="loc:vocabulary:00-manual:generic-entry.md"
TAB="$(printf '\t')"

echo "=== A. prompt hook: summary once, bytes recorded, full body still arrives later ==="
P="$(new_project a)"
O1="$(run_prompt "$P" sess-a "what is the context here")"
assert_contains "first generic-only match delivers the summary" "$O1" "Generic entry description line."
assert_not_contains "and not the full body" "$O1" "BODY-MARKER-FOR-generic-entry"
VF="$(state_of "$P")/vocab-shown-sess-a.txt"
BF="$(state_of "$P")/bytes-shown-sess-a.txt"
assert_contains "the summary is remembered under its own mark" "$(slurp "$VF")" "$SUMKEY"
if has_line "$VF" "$FULLKEY"; then bad "the full entry mark is NOT written (its shot is unspent)"; else ok "the full entry mark is NOT written (its shot is unspent)"; fi
if has_line "$VF" "$SUMKEY"; then ok "positive control: has_line sees the summary mark"; else bad "positive control: has_line sees the summary mark"; fi
assert_contains "the summary delivery has a byte record" "$(slurp "$BF")" "$SUMKEY$TAB"
O2="$(run_prompt "$P" sess-a "the context again")"
assert_not_contains "a repeat of the generic word does not repeat the summary" "$O2" "Generic entry description line."
O3="$(run_prompt "$P" sess-a "now uniquespecifictoken493")"
assert_contains "a later specific match still delivers the full body (#232)" "$O3" "BODY-MARKER-FOR-generic-entry"
if has_line "$VF" "$FULLKEY"; then ok "and marks the full entry"; else bad "and marks the full entry"; fi

echo ""
echo "=== B. control: a different session still gets its own first summary ==="
O4="$(run_prompt "$P" sess-b "what is the context here")"
assert_contains "the mark is per session, not global" "$O4" "Generic entry description line."

echo ""
echo "=== C. tool hook: same behaviour on a path token ==="
P="$(new_project c)"
T1="$(run_tool "$P" sess-c "src/context/x.php")"
assert_contains "first generic-only path match delivers the summary" "$T1" "Generic entry description line."
assert_not_contains "and not the full body" "$T1" "BODY-MARKER-FOR-generic-entry"
VF="$(state_of "$P")/vocab-shown-sess-c.txt"
BF="$(state_of "$P")/bytes-shown-sess-c.txt"
assert_contains "summary mark written" "$(slurp "$VF")" "$SUMKEY"
if has_line "$VF" "$FULLKEY"; then bad "full mark not written"; else ok "full mark not written"; fi
assert_contains "byte record written" "$(slurp "$BF")" "$SUMKEY$TAB"
T2="$(run_tool "$P" sess-c "src/context/y.php")"
assert_not_contains "repeat does not repeat the summary" "$T2" "Generic entry description line."
T3="$(run_tool "$P" sess-c "src/uniquespecifictoken493/z.php")"
assert_contains "specific path match still delivers the full body (#232)" "$T3" "BODY-MARKER-FOR-generic-entry"

echo ""
echo "=== D. stop hook counts the summary delivery and its bytes ==="
P="$(new_project d)"
run_prompt "$P" sess-d "what is the context here" > /dev/null
SO="$(printf '{"session_id":"sess-d","stop_hook_active":false}' | CLAUDE_PROJECT_DIR="$P" bash "$SCRIPTS/stop-hook.sh" 2> /dev/null)"
assert_contains "the summary-delivered entry is counted, with its bytes" "$SO" "JIT : 1 entry, "
assert_contains "a byte size is reported rather than withheld" "$SO" "b this session"

echo ""
echo "=== E. summary then full body: one entry on the Stop line, both deliveries' bytes summed ==="
P="$(new_project e)"
run_prompt "$P" sess-e "what is the context here" > /dev/null
run_prompt "$P" sess-e "now uniquespecifictoken493" > /dev/null
BE="$(state_of "$P")/bytes-shown-sess-e.txt"
SB="$(awk -F'\t' -v k="$SUMKEY" '$1==k{print $2}' "$BE")"
FB="$(awk -F'\t' -v k="$FULLKEY" '$1==k{print $2}' "$BE")"
SO="$(printf '{"session_id":"sess-e","stop_hook_active":false}' | CLAUDE_PROJECT_DIR="$P" bash "$SCRIPTS/stop-hook.sh" 2> /dev/null)"
assert_contains "counted once, not once per delivery" "$SO" "JIT : 1 entry, "
assert_contains "bytes are the sum of the summary and the full delivery" "$SO" "$((SB + FB))b this session"
assert_contains "positive control: both byte records exist" "$SB/$FB" "/"

echo ""
echo "=== F. jit-stats reads a summary-loc: mark as the vocabulary entry it wraps ==="
P="$(new_project f)"
run_prompt "$P" sess-f "what is the context here" > /dev/null
JS="$(CLAUDE_PROJECT_DIR="$P" bash "$SCRIPTS/jit-stats.sh" 2>&1)"
assert_contains "the row names the entry, dim vocabulary, with a byte count" "$JS" "generic-entry.md  dim=vocabulary layer=00-manual bytes=3"

echo ""
echo "== Results: $PASS passed, $FAIL failed =="
[ "$FAIL" -eq 0 ]
