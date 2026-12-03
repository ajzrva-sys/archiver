#!/bin/bash
set -euo pipefail

PROJECT_ROOT="$(cd "$(dirname "$0")/.." && pwd)"
APP="$PROJECT_ROOT/dist/Archiver.app"
cd "$PROJECT_ROOT"

swift build -c release
test -f Resources/Tools/7zz
test -f Resources/Tools/zstd
test -f Resources/Tools/pigz
test -f Resources/Tools/pbzip2
test -f Resources/Tools/bzip3
test -f Resources/Archiver.icns

# Only replace this project's generated app bundle.
rm -rf "$APP"
mkdir -p "$APP/Contents/MacOS" "$APP/Contents/Helpers" "$APP/Contents/Resources"
cp .build/release/Archiver "$APP/Contents/MacOS/Archiver"
cp .build/release/ArchiverLauncher "$APP/Contents/Helpers/archiver"
cp Resources/Info.plist "$APP/Contents/Info.plist"
cp Resources/Archiver.icns Resources/dependencies.json "$APP/Contents/Resources/"
cp -R Resources/Tools Resources/Licenses "$APP/Contents/Resources/"
chmod 755 "$APP/Contents/MacOS/Archiver" "$APP/Contents/Helpers/archiver" "$APP/Contents/Resources/Tools/7zz" "$APP/Contents/Resources/Tools/zstd" "$APP/Contents/Resources/Tools/pigz" "$APP/Contents/Resources/Tools/pbzip2" "$APP/Contents/Resources/Tools/bzip3"

for binary in "$APP"/Contents/Resources/Tools/*; do
  if file "$binary" | grep -q 'Mach-O'; then
    if otool -L "$binary" | grep -q '/opt/homebrew\|/usr/local/'; then
      echo "Unbundled runtime dependency in $binary" >&2
      exit 1
    fi
    codesign --force --sign - --timestamp=none "$binary"
  fi
done
codesign --force --sign - --timestamp=none "$APP/Contents/Helpers/archiver"
codesign --force --sign - --timestamp=none "$APP/Contents/MacOS/Archiver"
codesign --force --sign - --timestamp=none "$APP"
codesign --verify --deep --strict "$APP"
plutil -lint "$APP/Contents/Info.plist"
"$APP/Contents/Resources/Tools/7zz" i >/dev/null
"$APP/Contents/Resources/Tools/zstd" --version
"$APP/Contents/Resources/Tools/pigz" --version
"$APP/Contents/Resources/Tools/pbzip2" -V
"$APP/Contents/Resources/Tools/bzip3" -V
# Read stdin and validate streamed output with the same bundled tools.
printf 'Archiver bundled compressor smoke test\n' | "$APP/Contents/Resources/Tools/pigz" -c -n -p 2 -5 | "$APP/Contents/Resources/Tools/pigz" -t
printf 'Archiver bundled compressor smoke test\n' | "$APP/Contents/Resources/Tools/pbzip2" -c -p2 -5 | "$APP/Contents/Resources/Tools/pbzip2" -t
printf 'Archiver bundled compressor smoke test\n' | "$APP/Contents/Resources/Tools/bzip3" -e -c -b 1 -j 2 | "$APP/Contents/Resources/Tools/bzip3" -d -c | cmp - <(printf 'Archiver bundled compressor smoke test\n')
echo "Built $APP"
