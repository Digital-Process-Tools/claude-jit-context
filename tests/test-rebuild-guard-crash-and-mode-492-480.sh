#!/bin/bash
# Two rebuild-tsv.sh findings from the 0.17.0 release audit:
#   #492: jit_bad_match_why() ignored its awk's exit status, so a CRASHED guard printed nothing
#         and read as "pattern OK" -- a `~foo(?!bar)` row was indexed and rebuild exited 0.
#         A crashed guard is a helper crash like any other (#480): exit 2, row not indexed.
#   #480: truncate_index()/commit_index() mv'd a mktemp file (mode 0600) over the index, so a
#         0644 index became 0600 on every rebuild. The old mode is kept; with no old index the
#         umask default (0666 & ~umask) is used.
#
# Positive controls: the same fixture with no shim must refuse the row with exit 1 (so the
# guard really runs), and a pre-existing mode must be observably different from the 0600 a
# mktemp file would carry.
#
# Usage: bash tests/test-rebuild-guard-crash-and-mode-492-480.sh
#
# jit-drive: none -- every check runs the real rebuild-tsv.sh against a synthetic project

set -uo pipefail

REPO="$(cd "$(dirname "$0")/.." && pwd)"
REBUILD="$REPO/scripts/rebuild-tsv.sh"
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

WORK="$(mktemp -d "${TMPDIR:-/tmp}/jit-guardmode.XXXXXXXX" 2> /dev/null)" || {
  echo "  SKIPPED: could not create a work directory -- nothing was measured"
  exit 2
}
trap 'rm -rf "$WORK"' EXIT

REAL_AWK="$(command -v awk)"
if [ -z "$REAL_AWK" ] || ! command -v perl > /dev/null 2>&1; then
  echo "  SKIPPED: awk or perl missing -- nothing was measured"
  exit 2
fi
probe="$(
  sh -c 'kill -BUS $$' 2>&1
  echo "rc=$?"
)"
case "$probe" in
  *rc=138* | *rc=135*) ;;
  *)
    echo "  SKIPPED: this host cannot make a subprocess die by SIGBUS ($probe) -- the crash half is UNTESTED"
    exit 2
    ;;
esac

# Crashes only the guard's awk program (the one naming jit_bad_pattern); every other awk
# call in the rebuild passes straight through.
SHIM="$WORK/shim"
mkdir -p "$SHIM"
cat > "$SHIM/awk" << SHIMEOF
#!/bin/sh
for a in "\$@"; do
  case "\$a" in
    *print\ jit_bad_pattern*) kill -BUS \$\$ ;;
  esac
done
exec "$REAL_AWK" "\$@"
SHIMEOF
chmod +x "$SHIM/awk"

mode_of() { perl -e 'printf "%04o", (stat($ARGV[0]))[2] & 07777' "$1" 2> /dev/null; }

mkproj() {
  # $1 project dir
  local t="$1/.claude/jit-context/tools/00-manual" p="$1/.claude/jit-context/paths/00-manual"
  mkdir -p "$t" "$p"
  printf '%s\n' '---' 'title: lookahead' 'description: d' 'tool: Bash' 'match: ~foo(?!bar)' '---' 'body' > "$t/pcre.md"
  printf '%s\n' '---' 'title: good' 'description: d' 'tool: Bash' 'match: ~git push' '---' 'body' > "$t/good.md"
  printf '%s\n' '---' 'title: pathpcre' 'description: d' 'match: src/(?:a|b)' '---' 'body' > "$p/pathpcre.md"
  printf '%s\n' '---' 'title: pathgood' 'description: d' 'match: docs/' '---' 'body' > "$p/pathgood.md"
}

echo "== #492: a crashed guard is not 'pattern OK' =="
P1="$WORK/p1"
mkproj "$P1"
(cd "$P1" && CLAUDE_PROJECT_DIR="$P1" bash "$REBUILD" > "$WORK/ctl.out" 2>&1)
rc=$?
[ "$rc" -eq 1 ] && pass "control (no shim): exit 1, the PCRE rows are refused" || fail "control: expected exit 1, got $rc" "$(cut -c1-200 "$WORK/ctl.out")"

P2="$WORK/p2"
mkproj "$P2"
(cd "$P2" && PATH="$SHIM:$PATH" CLAUDE_PROJECT_DIR="$P2" bash "$REBUILD" > "$WORK/crash.out" 2>&1)
rc=$?
[ "$rc" -eq 2 ] && pass "crashed guard: exit 2" || fail "crashed guard: expected exit 2, got $rc" "$(cut -c1-300 "$WORK/crash.out")"
for idx in "$P2/.claude/jit-context/tools/00-manual/00-index.tsv" "$P2/.claude/jit-context/paths/00-manual/00-index.tsv"; do
  if [ -e "$idx" ] && grep -qE 'pcre\.md|pathpcre\.md' "$idx"; then
    fail "the PCRE row was indexed although its guard crashed: $idx"
  else
    pass "no PCRE row indexed under a crashed guard: ${idx##*/jit-context/}"
  fi
done
if grep -q 'FATAL' "$WORK/crash.out"; then pass "the crash is reported as FATAL"; else fail "the crash was not reported" "$(cut -c1-300 "$WORK/crash.out")"; fi

echo "== #480: the index keeps its mode =="
case "$(uname -s 2> /dev/null)" in
  MINGW* | MSYS* | CYGWIN*)
    echo "  SKIPPED: NTFS under Git Bash reports synthetic POSIX modes -- the #480 mode assertions are UNTESTED on this leg"
    echo ""
    echo "PASS=$PASS FAIL=$FAIL"
    [ "$FAIL" -eq 0 ]
    exit
    ;;
esac
for want in 0644 0664 0600; do
  P="$WORK/m$want"
  mkproj "$P"
  rm -f "$P/.claude/jit-context/tools/00-manual/pcre.md" "$P/.claude/jit-context/paths/00-manual/pathpcre.md"
  idx="$P/.claude/jit-context/tools/00-manual/00-index.tsv"
  : > "$idx"
  chmod "$want" "$idx"
  (umask 077 && cd "$P" && CLAUDE_PROJECT_DIR="$P" bash "$REBUILD" > "$WORK/m.out" 2>&1)
  got="$(mode_of "$idx")"
  [ "$got" = "$want" ] && pass "an existing $want index is still $want after a rebuild (umask 077)" || fail "an existing $want index became $got" "$(cut -c1-200 "$WORK/m.out")"
done
# no prior index: the umask default, not mktemp's 0600
P="$WORK/mnew"
mkproj "$P"
rm -f "$P/.claude/jit-context/tools/00-manual/pcre.md" "$P/.claude/jit-context/paths/00-manual/pathpcre.md"
(umask 027 && cd "$P" && CLAUDE_PROJECT_DIR="$P" bash "$REBUILD" > "$WORK/m.out" 2>&1)
got="$(mode_of "$P/.claude/jit-context/tools/00-manual/00-index.tsv")"
[ "$got" = "0640" ] && pass "a brand-new index gets the umask default (0640 under umask 027)" || fail "a brand-new index got $got, wanted 0640"

echo ""
echo "PASS=$PASS FAIL=$FAIL"
[ "$FAIL" -eq 0 ]
