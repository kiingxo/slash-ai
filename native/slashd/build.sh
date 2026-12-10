#!/usr/bin/env bash
# Build slashd for Linux (x86_64 + aarch64, static musl) and write gzipped
# binaries + VERSION into <repo>/assets/slashd/ for the Flutter app to bundle.
set -euo pipefail

HERE="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
REPO="$(cd "$HERE/../.." && pwd)"
OUT="$REPO/assets/slashd"
cd "$HERE"

# rust-lld links static musl binaries without a cross toolchain.
export CARGO_TARGET_X86_64_UNKNOWN_LINUX_MUSL_LINKER="${CARGO_TARGET_X86_64_UNKNOWN_LINUX_MUSL_LINKER:-rust-lld}"
export CARGO_TARGET_AARCH64_UNKNOWN_LINUX_MUSL_LINKER="${CARGO_TARGET_AARCH64_UNKNOWN_LINUX_MUSL_LINKER:-rust-lld}"

VERSION="$(sed -n 's/^version *= *"\(.*\)"/\1/p' Cargo.toml | head -1)"
mkdir -p "$OUT"

for pair in "x86_64:x86_64-unknown-linux-musl" "aarch64:aarch64-unknown-linux-musl"; do
  arch="${pair%%:*}"
  target="${pair#*:}"
  echo "==> building $target"
  cargo build --release --locked --target "$target"
  bin="target/$target/release/slashd"
  gzip -9 -n -c "$bin" > "$OUT/slashd-$arch.gz.tmp"
  mv "$OUT/slashd-$arch.gz.tmp" "$OUT/slashd-$arch.gz"
  printf '    %s: %s bytes (gz %s bytes)\n' "$arch" "$(wc -c < "$bin" | tr -d ' ')" "$(wc -c < "$OUT/slashd-$arch.gz" | tr -d ' ')"
done

printf '%s\n' "$VERSION" > "$OUT/VERSION"
echo "==> wrote $OUT (version $VERSION)"
