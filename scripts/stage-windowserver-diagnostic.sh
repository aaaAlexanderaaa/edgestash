#!/bin/bash
set -euo pipefail
root="$(cd -- "$(dirname -- "$0")/.." && pwd)"
cache="$root/.build/windowserver-diagnostic"
dist="$root/dist"
package="$dist/WindowServerDiagnostic"
helper="$cache/WindowServerDiagnostic-arm64"
mkdir -p "$cache" "$package"
sources=("$root/scripts/WindowServerDiagnostic.swift" "$root/scripts/WindowServerIncident.swift" "$root/scripts/WindowServerComparison.swift")
rebuild=false
for source in "${sources[@]}" "$0"; do
  [ -f "$source" ] || { printf 'Missing %s\n' "$source" >&2; exit 1; }
  if [ ! -x "$helper" ] || [ "$source" -nt "$helper" ]; then rebuild=true; fi
done
if "$rebuild"; then
  xcrun swiftc -O -parse-as-library -target arm64-apple-macosx12.0 \
    -module-cache-path "$cache/module-cache" "${sources[@]}" -o "$helper"
fi
# Assemble from a fixed file list; local captures in a previous dist folder never enter the ZIP.
work="$(mktemp -d "$cache/kit.XXXXXXXX")"
trap 'rm -rf -- "$work"' EXIT
kit="$work/WindowServerDiagnostic"
mkdir "$kit"
cp "$helper" "$kit/WindowServerDiagnostic"
codesign --force --sign - "$kit/WindowServerDiagnostic"
cp "$root/scripts/diagnose-windowserver.sh" "$kit/"
cp "$root/docs/windowserver-diagnostic.md" "$kit/README.md"
for launcher in 'Watch for Incident' 'Run Diagnostic'; do
  file="$kit/$launcher.command"
  cat > "$file" <<'START'
#!/bin/bash
cd -- "$(dirname -- "$0")" || exit 1
START
  if [ "$launcher" = 'Watch for Incident' ]; then
    printf '%s\n' '/bin/bash ./diagnose-windowserver.sh --watch' >> "$file"
  else
    printf '%s\n' '/bin/bash ./diagnose-windowserver.sh --pause-engine --occlusion-probe' >> "$file"
  fi
  cat >> "$file" <<'END'
result=$?
printf '\nPress Return to close.\n'
read -r _
exit "$result"
END
  chmod +x "$file"
done
chmod +x "$kit/diagnose-windowserver.sh"
ditto -c -k --keepParent "$kit" "$work/WindowServerDiagnostic.zip"
cp -p "$kit"/* "$package/"
mv -f "$work/WindowServerDiagnostic.zip" "$dist/WindowServerDiagnostic.zip"
printf 'Kit: %s\nZip: %s\n' "$package" "$dist/WindowServerDiagnostic.zip"
