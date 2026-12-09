#!/bin/bash
set -euo pipefail
export LC_ALL=C

script_dir="$(cd -- "$(dirname -- "$0")" && pwd)"
usage() {
  cat <<'HELP'
Occasional stall: diagnose-windowserver.sh --watch [--output DIR] [--seconds N]
                       [--interval N] [--threshold N] [--after N]
Sustained load:   diagnose-windowserver.sh [--pause-engine] [--occlusion-probe]
                       [--seconds N] [--output DIR]
Watch defaults: 900 seconds, 2-second samples, 80% of one core, 10 seconds after a trigger.
Comparison defaults: three 12-second phases; no pause or probe unless selected.
HELP
}
fail() { printf '%s\n' "$1" >&2; exit 2; }
seconds=12
pause_engine=false
probe=false
watch=false
watch_options=false
watch_args=(watch)
output="${HOME}/Desktop/EdgeStash-WindowServer-$(date +%Y%m%d-%H%M%S)"
while [ "$#" -gt 0 ]; do
  case "$1" in
    --help|-h) usage; exit 0 ;;
    --watch) watch=true; shift ;;
    --pause-engine) pause_engine=true; shift ;;
    --occlusion-probe) probe=true; shift ;;
    --seconds|--output|--threshold|--interval|--after)
      case "${2-}" in ''|--*) fail "$1 needs a value" ;; esac
      case "$1" in
        --output) output="$2" ;;
        --seconds) seconds="$2"; watch_args+=("$1" "$2") ;;
        *) watch_options=true; watch_args+=("$1" "$2") ;;
      esac
      shift 2 ;;
    *) fail "Unknown option: $1" ;;
  esac
done
if "$watch"; then
  if "$pause_engine" || "$probe"; then
    fail '--watch cannot pause EdgeStash or run an occlusion probe'
  fi
else
  if "$watch_options"; then fail '--threshold, --interval and --after require --watch'; fi
  if "$pause_engine" && { [ -e "$output/comparison.md" ] || [ -L "$output/comparison.md" ]; }; then
    fail 'This folder already has a comparison report. Choose a fresh --output directory.'
  fi
  case "$seconds" in *[!0-9]*|'') fail '--seconds must be between 2 and 60' ;; esac
  if [ "$seconds" -lt 2 ] || [ "$seconds" -gt 60 ]; then fail '--seconds must be between 2 and 60'; fi
fi

helper="$script_dir/WindowServerDiagnostic"
if [ -f "$script_dir/WindowServerDiagnostic.swift" ]; then
  helper="$script_dir/../.build/windowserver-diagnostic/WindowServerDiagnostic"
  mkdir -p "$(dirname "$helper")"
  sources=("$script_dir/WindowServerDiagnostic.swift" "$script_dir/WindowServerIncident.swift" "$script_dir/WindowServerComparison.swift")
  rebuild=false
  for source in "${sources[@]}"; do
    [ -f "$source" ] || fail "Missing $(basename "$source"); use a complete checkout or standalone kit"
    if [ ! -x "$helper" ] || [ "$source" -nt "$helper" ]; then rebuild=true; fi
  done
  if "$rebuild"; then
    xcrun swiftc -O -parse-as-library -module-cache-path "$(dirname "$helper")/module-cache" \
      "${sources[@]}" -o "$helper"
  fi
elif [ ! -x "$helper" ]; then
  fail 'The packaged diagnostic helper is missing. Extract the complete WindowServerDiagnostic.zip.'
fi

if "$watch"; then
  printf 'Incident watch. Keep using your Mac normally. Results stay here: %s\n' "$output"
  exec "$helper" "${watch_args[@]}" --output "$output"
fi
mkdir -p "$output"
ws_pid="$(pgrep -x WindowServer)"
app_pids=()
while IFS= read -r candidate; do
  if [ -n "$candidate" ]; then app_pids+=("$candidate"); fi
done < <(pgrep -x EdgeStash || true)
pids=("$ws_pid")
if [ "${#app_pids[@]}" -gt 0 ]; then pids+=("${app_pids[@]}"); fi
while IFS= read -r subject_pid; do
  if [ -n "$subject_pid" ]; then
    duplicate=false
    for candidate in "${pids[@]}"; do
      if [ "$subject_pid" = "$candidate" ]; then duplicate=true; fi
    done
    if ! "$duplicate"; then pids+=("$subject_pid"); fi
  fi
done < <("$helper" subject-pids)
app_pid=''
app_started=''
watchdog=''
paused=false
same_process() {
  [ -n "$app_pid" ] && [ "$(ps -p "$app_pid" -o lstart= 2>/dev/null)" = "$app_started" ]
}
resume() {
  if "$paused"; then
    if same_process; then kill -CONT "$app_pid" 2>/dev/null || true; fi
    paused=false
  fi
  if [ -n "$watchdog" ]; then
    kill "$watchdog" 2>/dev/null || true
    wait "$watchdog" 2>/dev/null || true
    watchdog=''
  fi
}
trap resume EXIT
trap 'exit 130' INT
trap 'exit 143' TERM
trap 'exit 129' HUP

printf 'Keep the current stash state. Do not use the mouse or keyboard during measurement.\nResults stay on this Mac: %s\n' "$output"
printf '%s\n' "${pids[@]}" > "$output/measured-pids.txt"
"$helper" snapshot > "$output/before.json"
if [ "${#app_pids[@]}" -eq 1 ]; then
  # A sample records the running image's version and whether it is asleep,
  # doing AX work, or running a display link. Keep sampling out of CPU phases.
  /usr/bin/sample "${app_pids[0]}" 3 10 -file "$output/EdgeStash.sample.txt" \
    > "$output/sample-status.txt" 2>&1 || true
fi
# A reused PID must not make unrelated runs look like a reversible change.
pair_lifetimes() {
  ps -p "$1,$2" -o pid=,lstart= 2>/dev/null | awk -v ws="$1" -v app="$2" '
    NF != 6 || ($1 != ws && $1 != app) || seen[$1]++ { bad=1; next }
    { stamp[$1]=$2 " " $3 " " $4 " " $5 " " $6 }
    END {
      if (bad || ws==app || !(ws in stamp) || !(app in stamp)) exit 1
      print stamp[ws]; print stamp[app]
    }'
}
pair_before=''
if "$pause_engine" && [ "${#app_pids[@]}" -eq 1 ]; then
  pair_before="$(pair_lifetimes "$ws_pid" "${app_pids[0]}")" || pair_before=''
fi
printf '%s\n' 'Measurement 1/3: normal operation.'
"$helper" measure "$seconds" "${pids[@]}" > "$output/baseline.json"
if "$pause_engine"; then
  if [ "${#app_pids[@]}" -ne 1 ]; then
    printf '%s\n' 'Exactly one EdgeStash process is required; no process was paused.' >&2
    exit 1
  fi
  app_pid="${app_pids[0]}"
  app_started="$(ps -p "$app_pid" -o lstart=)"
  if [ "$(ps -p "$app_pid" -o uid= | tr -d ' ')" != "$(id -u)" ] || \
      ps -p "$app_pid" -o stat= | /usr/bin/grep -q T; then
    printf '%s\n' 'The process belongs to another user or is already paused; its state was not changed.' >&2
    exit 1
  fi
  # The watchdog survives this shell being killed. Both it and the EXIT trap
  # bind resume to the original PID/start time, never a recycled PID.
  nohup /bin/sh -c '
    sleep "$3"
    if [ "$(ps -p "$1" -o lstart= 2>/dev/null)" = "$2" ]; then
      kill -CONT "$1" 2>/dev/null || true
    fi
  ' watchdog "$app_pid" "$app_started" "$((seconds + 15))" \
    > "$output/watchdog.txt" 2>&1 &
  watchdog=$!
  printf 'Measurement 2/3: pause EdgeStash for %s seconds; stash interaction is temporarily unavailable, then resumes automatically.\n' "$seconds"
  same_process
  paused=true
  kill -STOP "$app_pid"
  "$helper" measure "$seconds" "${pids[@]}" > "$output/engine-paused.json"
  resume
else
  printf '%s\n' 'Measurement 2/3: remain idle (--pause-engine was not selected).'
  "$helper" measure "$seconds" "${pids[@]}" > "$output/idle-repeat.json"
fi
printf '%s\n' 'Measurement 3/3: normal operation after resume.'
"$helper" measure "$seconds" "${pids[@]}" > "$output/resumed.json"
if "$pause_engine"; then
  pair_after="$(pair_lifetimes "$ws_pid" "$app_pid")" || pair_after=''
  comparison() {
    if [ -z "$pair_before" ] || [ "$pair_before" != "$pair_after" ]; then
      printf '%s\n' '# WindowServer comparison' '' 'Incomplete: the same WindowServer and EdgeStash process lifetimes could not be verified across all three phases. No CPU trend was interpreted.'
    else
      "$helper" comparison-summary "$output" "$ws_pid" "$app_pid"
    fi
  }
  if report="$(mktemp "$output/.comparison.XXXXXXXX")" &&
     comparison > "$report" &&
     [ -s "$report" ] && mv -f -- "$report" "$output/comparison.md"; then
    printf '%s\n' 'Comparison saved to comparison.md.'
  else
    if [ -n "$report" ]; then rm -f -- "$report"; fi
    printf '%s\n' 'No comparison report was written. The phase JSON files are still available.' >&2
  fi
fi
"$helper" snapshot > "$output/after.json"
if "$probe"; then
  printf '%s\n' 'Run the own-window occlusion probe (about 9 seconds); other apps are not controlled.'
  "$helper" occlusion-probe > "$output/occlusion-probe.json"
fi
printf '%s\n' 'Done. No data was uploaded.'
