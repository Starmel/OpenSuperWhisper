#!/bin/bash
set -euo pipefail
cd "$(dirname "$0")/.."
revision=39021c5372df3d311c9968583c60331e03ab097b
src=build/tinyasr-src
if [[ "$(cat "$src/.revision" 2>/dev/null || true)" != "$revision" ]]; then
    # Fetch only Rust sources. Upstream also stores over a gigabyte of weights.
    git init -q "$src"
    git -C "$src" config remote.origin.url https://github.com/dkaraush/tinyasr.git
    git -C "$src" config remote.origin.promisor true
    git -C "$src" config remote.origin.partialclonefilter blob:none
    git -C "$src" fetch --quiet --depth=1 --filter=blob:none origin "$revision"
    git -C "$src" checkout -q FETCH_HEAD -- src Cargo.toml LICENSE
    echo "$revision" > "$src/.revision"
fi
cargo build --locked --release --manifest-path TinyASR/Cargo.toml --target-dir build/tinyasr-target
cp build/tinyasr-target/release/osw-tinyasr build/osw-tinyasr
# Ship the complete buildable helper source, including its dependency and GPL.
tar -czf build/tinyasr-source.tar.gz TinyASR/{Cargo.toml,Cargo.lock,src} "$src"/{src,Cargo.toml,LICENSE,.revision} Scripts/build-tinyasr.sh
