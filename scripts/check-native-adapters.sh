#!/bin/bash
# Native macOS checks: isolated persistence & AppKit controls, screen-set
# coordinator replay, session recovery replay, and performance recorder host attribution.
set -euo pipefail
root=$(CDPATH= cd -- "$(dirname "$0")/.." && pwd)
if [ "$(uname -s)" != Darwin ]; then echo "native adapter checks require macOS" >&2; exit 2; fi
if [ -z "${DEVELOPER_DIR:-}" ] && [ -d /Applications/Xcode.app/Contents/Developer ]; then
  export DEVELOPER_DIR=/Applications/Xcode.app/Contents/Developer
elif [ -z "${SDKROOT:-}" ] && [ ! -e /Library/Developer/CommandLineTools/usr/lib/swift/host/plugins/libSwiftUIMacros.dylib ] \
    && [ -d /Library/Developer/CommandLineTools/SDKs/MacOSX26.5.sdk ]; then
  export SDKROOT=/Library/Developer/CommandLineTools/SDKs/MacOSX26.5.sdk
fi
work=$(mktemp -d "${TMPDIR:-/tmp}/edgestash-adapters.XXXXXX")
work=$(cd "$work" && pwd -P)
trap 'rm -rf "$work"' EXIT
mkdir -p "$work/home" "$work/module-cache"
flags=(-swift-version 5 -target "$(uname -m)-apple-macosx12.0" -module-cache-path "$work/module-cache")
logic_sources=()
app_sources=()
while IFS= read -r -d '' source; do logic_sources+=("$source"); done \
  < <(find "$root/Sources/EdgeStashLogic" -name '*.swift' -print0)
while IFS= read -r -d '' source; do app_sources+=("$source"); done \
  < <(find "$root/Sources/EdgeStash" -name '*.swift' ! -name main.swift -print0)

# Build EdgeStashLogic once and reuse it across all native test binaries.
xcrun swiftc "${flags[@]}" -parse-as-library -module-name EdgeStashLogic \
  -emit-module -emit-module-path "$work/EdgeStashLogic.swiftmodule" \
  -emit-library -static -o "$work/libEdgeStashLogic.a" "${logic_sources[@]}"

xcrun clang -target "$(uname -m)-apple-macosx12.0" -fobjc-arc -c \
  "$root/Sources/EdgeStash/Engine/DisplaySpaceBridge.m" -o "$work/bridge.o"
xcrun swiftc "${flags[@]}" -parse-as-library -module-name EdgeStashAdapterTests \
  -I "$work" -L "$work" -lEdgeStashLogic "${app_sources[@]}" "$work/bridge.o" \
  "$root/NativeTests/NativeAdapters.swift" "$root/NativeTests/LiveWindowServer.swift" \
  "$root/NativeTests/PocketGeometry.swift" -o "$work/native-adapters"
for lproj in "$root/Sources/EdgeStash/Resources"/*.lproj; do
  [ -d "$lproj" ] || continue
  cp -R "$lproj" "$work/$(basename "$lproj")"
done
HOME="$work/home" CFFIXED_USER_HOME="$work/home" TMPDIR="$work" "$work/native-adapters" "$work/fixtures"

xcrun swiftc "${flags[@]}" -parse-as-library -module-name ScreenSetCoordinatorReplay \
  -I "$work" -L "$work" -lEdgeStashLogic \
  "$root/Sources/EdgeStash/Engine/ScreenSetCoordinator.swift" \
  "$root/NativeTests/ScreenSetCoordinatorReplay.swift" -o "$work/screen-set-replay"
"$work/screen-set-replay"

xcrun swiftc "${flags[@]}" -parse-as-library -D AX_PROCESS_LANES_REPLAY \
  "$root/Sources/EdgeStash/Platform/AXProcessLanes.swift" \
  "$root/NativeTests/ScreenSetCoordinatorReplay.swift" -o "$work/ax-process-lanes-replay"
"$work/ax-process-lanes-replay"

python3 "$root/scripts/check-session-recovery.py" --logic-dir "$work"

xcrun swiftc "${flags[@]}" -parse-as-library \
  "$root/scripts/WindowServerIncident.swift" \
  "$root/NativeTests/CheckRecorderHost.swift" -o "$work/check-recorder-host"
"$work/check-recorder-host"
