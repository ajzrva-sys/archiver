#!/bin/bash
set -euo pipefail
# Build-time downloads only. Installed Archiver uses Apple system libraries.
ROOT="$(cd "$(dirname "$0")/.." && pwd)"
BUILD="$ROOT/.build/archive-tools"
mkdir -p "$BUILD" "$ROOT/Resources/Tools" "$ROOT/Resources/Licenses"
cd "$BUILD"
curl -fL --retry 2 https://zlib.net/pigz/pigz-2.8.tar.gz -o pigz-2.8.tar.gz
curl -fL --retry 2 https://launchpad.net/pbzip2/1.1/1.1.13/+download/pbzip2-1.1.13.tar.gz -o pbzip2-1.1.13.tar.gz
printf '%s\n' 'eb872b4f0e1f0ebe59c9f7bd8c506c4204893ba6a8492de31df416f0d5170fd0  pigz-2.8.tar.gz' '8fd13eaaa266f7ee91f85c1ea97c86d9c9cc985969db9059cdebcb1e1b7bdbe6  pbzip2-1.1.13.tar.gz' | shasum -a256 -c -
tar -xzf pigz-2.8.tar.gz
tar -xzf pbzip2-1.1.13.tar.gz
make -C pigz-2.8 clean
make -C pigz-2.8 -j4 CC=clang CFLAGS='-O3 -arch arm64 -mmacosx-version-min=26.0 -Wall -Wextra -Wno-unknown-pragmas -Wcast-qual' LDFLAGS='-arch arm64 -mmacosx-version-min=26.0'
make -C pigz-2.8 test
make -C pbzip2-1.1.13 clean
make -C pbzip2-1.1.13 CXX=clang++ CXXFLAGS='-O2 -std=c++98 -arch arm64 -mmacosx-version-min=26.0 -D_LARGEFILE64_SOURCE -D_FILE_OFFSET_BITS=64 -DUSE_STACKSIZE_CUSTOMIZATION -pthread -D_POSIX_PTHREAD_SEMANTICS' LDFLAGS='-arch arm64 -mmacosx-version-min=26.0'
curl -fL --retry 2 https://github.com/iczelia/bzip3/releases/download/1.5.5/bzip3-1.5.5.tar.gz -o bzip3-1.5.5.tar.gz
printf '%s\n' 'dc3bd8237178e1a2b99d8dcf1f4aeb3593c723788a9863606e121b40784e596d  bzip3-1.5.5.tar.gz' | shasum -a256 -c -
rm -rf bzip3-1.5.5
tar -xzf bzip3-1.5.5.tar.gz
(
  cd bzip3-1.5.5
  ./configure --disable-shared --enable-static CC=clang CFLAGS='-O3 -arch arm64 -mmacosx-version-min=26.0' LDFLAGS='-arch arm64 -mmacosx-version-min=26.0'
  make -j4
)
cp pigz-2.8/pigz pbzip2-1.1.13/pbzip2 bzip3-1.5.5/bzip3 "$ROOT/Resources/Tools/"
cp pigz-2.8/README "$ROOT/Resources/Licenses/Pigz-License.txt"
cp pigz-2.8/zopfli/COPYING "$ROOT/Resources/Licenses/Pigz-Zopfli-Apache-2.0.txt"
cp pbzip2-1.1.13/COPYING "$ROOT/Resources/Licenses/Pbzip2-License.txt"
cp bzip3-1.5.5/LICENSE "$ROOT/Resources/Licenses/Bzip3-LGPL-3.0.txt"
cp bzip3-1.5.5/3rdparty/libsais-LICENSE "$ROOT/Resources/Licenses/Bzip3-libsais-Apache-2.0.txt"
for binary in "$ROOT/Resources/Tools/pigz" "$ROOT/Resources/Tools/pbzip2" "$ROOT/Resources/Tools/bzip3"; do
  otool -L "$binary" | tail -n +2 | awk '{print $1}' | while read -r dependency; do
    case "$dependency" in /usr/lib/*|/System/Library/*) ;; *) echo "Unexpected runtime dependency: $dependency" >&2; exit 1;; esac
  done
  codesign --force --sign - --timestamp=none "$binary"
done
"$ROOT/Resources/Tools/pigz" --version
"$ROOT/Resources/Tools/pbzip2" -V
"$ROOT/Resources/Tools/bzip3" -V
printf 'Archiver bundled compressor smoke test\n' | "$ROOT/Resources/Tools/bzip3" -e -c -b 1 -j 2 | "$ROOT/Resources/Tools/bzip3" -d -c | cmp - <(printf 'Archiver bundled compressor smoke test\n')
