#!/bin/bash
# Hardware-free regression tests for Quartet Buddy's pure protocol/state code.
set -euo pipefail
cd "$(dirname "$0")/.."

TMP=$(mktemp -d)
trap 'rm -rf "$TMP"' EXIT

python3 - "$TMP" <<'PY'
import gzip
import pathlib
import sys
import zlib

root = pathlib.Path(sys.argv[1])
payload = b"hello quartet buddy\x00" * 20
large = b"abcd\x00" * 300000  # 1,500,000 bytes; forces destination-buffer growth
(root / "payload.bin").write_bytes(payload)
(root / "large.bin").write_bytes(large)
(root / "data.gz").write_bytes(gzip.compress(payload))
(root / "data.zlib").write_bytes(zlib.compress(payload))
compressor = zlib.compressobj(wbits=-15)
(root / "data.raw").write_bytes(compressor.compress(payload) + compressor.flush())
compressor = zlib.compressobj(wbits=-15)
(root / "large.raw").write_bytes(compressor.compress(large) + compressor.flush())
PY

# Use the app's manifest (minus its top-level main.swift) so build and test
# source discovery cannot drift apart.
sources=$(sed 's|^|Sources/|' Sources/sources.txt | grep -v '^Sources/main.swift$')
# Compression is auto-linked by the Swift driver on the supported macOS SDK;
# do not pass -framework Compression (some SDKs do not ship that umbrella).
swiftc $sources Tests/main.swift \
    -framework AppKit -framework CoreAudio -framework CoreMIDI \
    -framework Carbon -framework Foundation -framework IOKit \
    -framework ServiceManagement -framework IOUSBHost \
    -o "$TMP/quartet-tests"
"$TMP/quartet-tests" "$TMP"
