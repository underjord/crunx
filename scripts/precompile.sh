#!/bin/sh
# Build the precompiled crun archives for a release.
#
#   scripts/precompile.sh
#
# Meant for CI on x86_64 Debian/Ubuntu. It needs:
#
#   apt-get install build-essential cmake gperf pkg-config python3 curl xz-utils \
#     gcc-aarch64-linux-gnu g++-aarch64-linux-gnu \
#     gcc-riscv64-linux-gnu g++-riscv64-linux-gnu
#
# 32-bit ARM is built with the Nerves ARMv6 toolchain, because one executable
# has to serve ARMv6 (rpi, rpi0) and ARMv7 (rpi2, rpi3, bbb) alike and the
# Debian cross compiler only targets ARMv7. It is downloaded here.
#
# The archives end up in the elixir_make cache (~/.cache/elixir_make, or
# $ELIXIR_MAKE_CACHE_DIR). Upload them to the GitHub release for the version,
# then run `mix elixir_make.checksum --all` and publish to Hex with the
# generated checksum.exs.
set -eu

TOOLCHAIN_VERSION=15.3.1
TOOLCHAIN_FILE=nerves_toolchain_armv6_nerves_linux_gnueabihf-linux_x86_64-$TOOLCHAIN_VERSION-6CE85AD.tar.xz
TOOLCHAIN_URL=https://github.com/nerves-project/toolchains/releases/download/v$TOOLCHAIN_VERSION/$TOOLCHAIN_FILE
# The archive unpacks to nerves_toolchain_armv6_nerves_linux_gnueabihf/
# whatever its version, so each version gets its own directory.
TOOLCHAIN_DIR=${CRUNX_TOOLCHAIN_DIR:-$HOME/.cache/crunx-toolchains}/$TOOLCHAIN_VERSION
TOOLCHAIN_BIN=$TOOLCHAIN_DIR/nerves_toolchain_armv6_nerves_linux_gnueabihf/bin

cd "$(dirname "$0")/.."

if ! command -v armv6-nerves-linux-gnueabihf-gcc >/dev/null 2>&1; then
  if [ ! -x "$TOOLCHAIN_BIN/armv6-nerves-linux-gnueabihf-gcc" ]; then
    echo "Downloading $TOOLCHAIN_FILE"
    mkdir -p "$TOOLCHAIN_DIR"
    curl -fsSL --retry 3 -o "$TOOLCHAIN_DIR/$TOOLCHAIN_FILE" "$TOOLCHAIN_URL"
    tar -xf "$TOOLCHAIN_DIR/$TOOLCHAIN_FILE" -C "$TOOLCHAIN_DIR"
    rm "$TOOLCHAIN_DIR/$TOOLCHAIN_FILE"
  fi
  PATH="$TOOLCHAIN_BIN:$PATH"
  export PATH
fi

for cc in x86_64-linux-gnu-gcc aarch64-linux-gnu-gcc riscv64-linux-gnu-gcc armv6-nerves-linux-gnueabihf-gcc; do
  command -v "$cc" >/dev/null 2>&1 || { echo "missing compiler: $cc" >&2; exit 1; }
done

export MIX_ENV=prod
mix deps.get
mix elixir_make.precompile

echo
echo "Archives:"
ls -l "${ELIXIR_MAKE_CACHE_DIR:-$HOME/.cache/elixir_make}"/crunx-port-*
