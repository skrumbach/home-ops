#!/bin/bash
# Builds Strata's picture reader, `strata-vision` (CPU), from source at a pinned commit into /models/strata/vision.
# Runs as the `vision` init container (ubuntu, not the Strata image: that image has no compiler, git or curl).
# Stamp-guarded: a restart only checks the stamp. Bump BUILD_ID to rebuild.
#
# Why this exists: the Intel engine package (strata-q4-lite-*-sycl) ships no picture reader, and Strata's own setup
# refuses Qwen4 on Intel Arc, so nothing builds it for us. The reader is plain C++ (Strata's own Qwen vision tower,
# no llama.cpp inside) and needs no oneAPI. It runs on the CPU, uses no VRAM, and encodes a picture in about 2 s on
# talos-3. Measured 2026-12-10, see strata.md.
#
# The source is fetched by commit, not by tag, so a moved tag cannot change what we build. The reader and the
# server in the Strata image (0.2.29) must agree on the picture protocol, so keep this commit on the same release
# as the image tag in helmrelease.yaml.
set -euo pipefail

R=${STRATA_ROOT:-/models/strata}
OUT=$R/vision
STRATA_COMMIT=3f72fa282604d2405e00a73c928c5076bc0c0df0   # tag v0.2.29
BUILD_ID=v1-$STRATA_COMMIT

if [ "$(cat "$OUT/.built" 2>/dev/null || true)" = "$BUILD_ID" ] && [ -x "$OUT/strata-vision" ]; then
  echo "picture reader already built ($BUILD_ID)"
  exit 0
fi

export DEBIAN_FRONTEND=noninteractive
apt-get update -qq
apt-get install -y -qq --no-install-recommends build-essential cmake ninja-build git ca-certificates

SRC=$(mktemp -d)
cd "$SRC"
git init -q
git remote add origin https://github.com/Niko1221/Strata.git
git fetch -q --depth 1 origin "$STRATA_COMMIT"
git checkout -q FETCH_HEAD
[ "$(git rev-parse HEAD)" = "$STRATA_COMMIT" ] || { echo "fetched the wrong commit" >&2; exit 1; }

# STRATA_PORTABLE=ON: AVX2 baseline; the CPU kernels pick their tier at run time (tools/vision/own/cpu_caps.h).
cmake -S terminal/tools/vision -B build -G Ninja -DCMAKE_BUILD_TYPE=Release -DSTRATA_PORTABLE=ON
cmake --build build --target strata-vision -j8

mkdir -p "$OUT"
cp build/bin/strata-vision "$OUT/strata-vision.new"
chmod 0755 "$OUT/strata-vision.new"
"$OUT/strata-vision.new" --version
mv "$OUT/strata-vision.new" "$OUT/strata-vision"
echo "$BUILD_ID" > "$OUT/.built"
echo "picture reader built: $OUT/strata-vision ($BUILD_ID)"
