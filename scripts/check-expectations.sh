#!/usr/bin/env bash
# EdgeStash expectation check — the standing conformance gate.
#
# Runs when code is considered ready to commit. It verifies the live app against
# the declared behavior grammar (docs/contracts/behavior-grammar.md) instead of
# only running unit tests:
#
#   1. Structural conformance (deviation classes 1 & 2): every user-facing
#      presentation primitive in Sources/EdgeStash must map to a declared effect
#      anchor, and every declared anchor must exist in the code.
#   2. Behavioral conformance (deviation classes 3 & 4): validates executable
#      test anchors, then runs the AppKit-free timeline tests.
#
# Runs on Linux; no macOS dependency. Perceptual review stays an owner step.

set -euo pipefail

root=$(CDPATH= cd -- "$(dirname "$0")/.." && pwd)
cd "$root"

grammar="docs/contracts/behavior-grammar.md"
src="Sources/EdgeStash"
# The user-facing presentation primitives that make something appear on screen.
primitives='orderFront\(|orderFrontRegardless\(|makeKeyAndOrderFront\(|EdgeAlert\.run\(|\.runModal\('
popover_show='\.show[[:blank:]]*\('
save_panel_init='NSSavePanel[[:blank:]]*\('

fail=0
note() { printf '%s\n' "$*"; }
problem() { printf 'DEVIATION: %s\n' "$*" >&2; fail=1; }

[ -f "$grammar" ] || { echo "missing grammar: $grammar" >&2; exit 2; }
[ -d "$src" ] || { echo "missing source tree: $src" >&2; exit 2; }

python3 scripts/check-project-language.py
python3 scripts/check-pbxproj-sync.py

# Reject banned network, capture, and distributed-notification APIs.
forbidden='URLSession|SCStream|CGWindowListCreateImage|CGDisplayCreateImage|DistributedNotificationCenter|import (Network|ScreenCaptureKit)'
if grep -rnE --include='*.swift' --include='*.m' "$forbidden" Sources/EdgeStash; then
  problem "forbidden network, capture, or distributed-notification capability"
fi
if grep -rnE '^import (AppKit|SwiftUI|ApplicationServices)' Sources/EdgeStashLogic; then
  problem "native framework imported into the AppKit-free policy layer"
fi

# --- Parse and validate the machine-readable manifest -----------------------
manifest=$(awk '
  function trim(v) { gsub(/^[ \t]+|[ \t]+$/, "", v); return v }
  /<!-- BEGIN grammar-manifest -->/ { on=1; next }
  /<!-- END grammar-manifest -->/   { on=0 }
  on && index($0, "|") {
    n=split($0, c, "|")
    if (n != 8) {
      print "__INVALID__\t" NR "\texpected 8 columns, found " n
      next
    }
    for (i=1; i<=8; i++) c[i]=trim(c[i])
    for (i=1; i<=8; i++) {
      if (c[i] == "") {
        print "__INVALID__\t" NR "\tcolumn " i " is empty"
        next
      }
    }
    print c[1] "\t" c[2] "\t" c[3] "\t" c[4] "\t" c[5] "\t" c[6] "\t" c[7] "\t" c[8]
  }
' "$grammar")

invalid_rows=$(printf '%s\n' "$manifest" | awk -F '\t' '$1 == "__INVALID__" { print "line " $2 ": " $3 }')
[ -z "$invalid_rows" ] || { printf 'invalid grammar manifest: %s\n' "$invalid_rows" >&2; exit 2; }

effects=$(printf '%s\n' "$manifest" | awk -F '\t' 'NF == 8 { print $1 }')
duplicate_effects=$(printf '%s\n' "$effects" | sort | uniq -d)
[ -z "$duplicate_effects" ] || { printf 'duplicate effect id(s):\n%s\n' "$duplicate_effects" >&2; exit 2; }

declared=$(printf '%s\n' "$manifest" | awk -F '\t' 'NF == 8 { print $3 "\t" $4 }' | sort -u)
# Managed surfaces share a single primitive anchor; every other anchor is unique.
host="$src/Features/PresentationHost.swift"
duplicate_anchors=$(printf '%s\n' "$manifest" | awk -F '\t' -v host="$host" '
  NF == 8 && !($3 == host && $4 == "present" && $1 ~ /^lab_/) { print $3 "\t" $4 }
' | sort | uniq -d)
[ -z "$duplicate_anchors" ] || { printf 'duplicate implementation anchor(s):\n%s\n' "$duplicate_anchors" >&2; exit 2; }

[ -n "$declared" ] || { echo "no declared anchors parsed from $grammar" >&2; exit 2; }

# Every typed intent is backed by a declared effect, including reserved Lab IDs.
# Raw primitive scanning below is independent: a Lab cannot order a panel itself.
python3 - "$host" "$manifest" <<'PYTHON'
import re
import sys
from pathlib import Path

host, manifest = sys.argv[1:]
source = Path(host).read_text()
enum = re.search(r"(?m)^enum PresentationSurfaceID\s*:[^{]+\{([^}]+)\}", source)
if not enum:
    sys.exit("DEVIATION: PresentationSurfaceID declaration is missing")
effects = set()
for line in enum[1].splitlines():
    line = line.partition("//")[0].strip()
    if not line:
        continue
    case = re.fullmatch(r'case\s+\w+\s*=\s*"([a-z0-9_]+)"', line)
    if not case or case[1] in effects:
        sys.exit(f"DEVIATION: invalid or duplicate PresentationSurfaceID: {line}")
    effects.add(case[1])
rows = [line.split("\t") for line in manifest.splitlines()]
declared = {row[0] for row in rows}
if declared != effects:
    sys.exit(f"DEVIATION: presentation surface IDs differ: missing grammar rows {sorted(effects - declared)}; missing enum cases {sorted(declared - effects)}")
for effect, _, path, symbol, *_ in rows:
    if (path == host and symbol == "present") != effect.startswith("lab_") or path.startswith("Sources/EdgeStash/Labs/"):
        sys.exit(f"DEVIATION: Lab presentation must use the shared PresentationHost.present anchor: {effect}")
print(f"Presentation surface parity OK: {len(effects)} typed IDs.")
PYTHON

# --- Observed anchors: enclosing file:symbol of each primitive call site -----
matching_files=$(grep -rlE "$primitives|$save_panel_init|$popover_show" "$src" 2>/dev/null || true)
observed=$(
  # shellcheck disable=SC2016
  while IFS= read -r f; do
    [ -z "$f" ] && continue
    # Passing a backslash-bearing ERE through awk -v is not portable: BSD awk
    # consumes the escapes before the dynamic match. ENVIRON preserves the ERE
    # on both BSD awk (macOS) and GNU awk (Linux).
    PRIM="$primitives" awk -v FILE="$f" '
      BEGIN { primitive=ENVIRON["PRIM"] }
      {
        line=$0
        sub(/\/\/.*$/, "", line)                     # drop trailing comments
        if (match(line, /func +[A-Za-z_][A-Za-z0-9_]*/)) {
          fn=substr(line, RSTART+5, RLENGTH-5)
          for (panel in save_panels) delete save_panels[panel]
          pending_show=0
        }
        if (match(line, /(let|var)[[:blank:]]+[A-Za-z_][A-Za-z0-9_]*[[:blank:]]*=[[:blank:]]*NSSavePanel[[:blank:]]*\(/)) {
          panel=substr(line, RSTART, RLENGTH)
          sub(/^(let|var)[[:blank:]]+/, "", panel)
          sub(/[[:blank:]]*=.*/, "", panel)
          save_panels[panel]=1
        }
        presentation=(line ~ primitive || line ~ /\.show[[:blank:]]*\([[:blank:]]*relativeTo[[:blank:]]*:/)
        if (line !~ /^[[:space:]]*$/) {
          if (pending_show && line ~ /^[[:blank:]]*relativeTo[[:blank:]]*:/) presentation=1
          pending_show=(line ~ /\.show[[:blank:]]*\([[:blank:]]*$/)
        }
        # The generic begin methods also belong to unrelated types such as animators.
        for (panel in save_panels) {
          if (line ~ ("(^|[^[:alnum:]_])" panel "\\.(begin|beginSheetModal)[[:blank:]]*[({]")) presentation=1
        }
        if (presentation) print FILE "\t" (fn=="" ? "<file-scope>" : fn)
      }
    ' "$f"
  done <<< "$matching_files" | sort -u
)

# --- Class 2: observed effect with no declared production -------------------
while IFS= read -r pair; do
  [ -z "$pair" ] && continue
  if ! printf '%s\n' "$declared" | grep -qxF "$pair"; then
    problem "undeclared user-facing effect (class 2 — 'should not do, does'): $(printf '%s' "$pair" | tr '\t' ':') — add a production to $grammar"
  fi
done <<< "$observed"

# --- Class 1: declared production with no implementation anchor --------------
while IFS= read -r pair; do
  [ -z "$pair" ] && continue
  if ! printf '%s\n' "$observed" | grep -qxF "$pair"; then
    problem "declared effect has no implementation (class 1 — 'should do, does not'): $(printf '%s' "$pair" | tr '\t' ':') — implement it or remove the production from $grammar"
  fi
done <<< "$declared"

if [ "$fail" -eq 0 ]; then
  note "Structural conformance OK: $(printf '%s\n' "$observed" | grep -c . ) presentation anchors, all declared."
fi

# --- Cardinality coverage is explicit for every row -------------------------
executable_count=0
structural_only_count=0
coverage=$(printf '%s\n' "$manifest" | awk -F '\t' 'NF == 8 { print $1 "\t" $8 }')
while IFS=$'\t' read -r effect verification; do
  [ -z "$effect" ] && continue
  case "$verification" in
    executable=*)
      reference=${verification#executable=}
      test_file=${reference%%#*}
      test_marker=${reference#*#}
      if [ "$test_file" = "$reference" ] || [ -z "$test_file" ] || [ -z "$test_marker" ]; then
        problem "$effect has malformed executable test anchor '$verification'"
      elif [ ! -f "$test_file" ]; then
        problem "$effect test file is missing: $test_file"
      elif ! grep -qF "$test_marker" "$test_file"; then
        problem "$effect test marker is missing from $test_file: $test_marker"
      fi
      executable_count=$((executable_count + 1))
      ;;
    structural-only)
      structural_only_count=$((structural_only_count + 1))
      ;;
    *)
      problem "$effect has unknown verification status '$verification'"
      ;;
  esac
done <<< "$coverage"
note "Cardinality coverage: $executable_count executable, $structural_only_count structural-only."

# --- Classes 3 & 4: run the declared executable timeline tests --------------
note "Running behavioral property tests (swift run EdgeStashLogicTests)…"
run_logic_tests() {
  if [ "$(uname -s)" = "Darwin" ] && [ -z "${DEVELOPER_DIR:-}" ] \
      && [ -d /Applications/Xcode.app/Contents/Developer ]; then
    DEVELOPER_DIR=/Applications/Xcode.app/Contents/Developer swift run EdgeStashLogicTests
  else
    swift run EdgeStashLogicTests
  fi
}
if run_logic_tests; then
  note "Behavioral conformance OK."
else
  problem "behavioral property tests failed (class 3/4 — cardinality violation)."
fi

if [ "$fail" -ne 0 ]; then
  echo "" >&2
  echo "Expectation check FAILED. Each deviation is a code fix or a grammar change." >&2
  exit 1
fi
note "Expectation check PASSED."
