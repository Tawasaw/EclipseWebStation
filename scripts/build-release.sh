#!/usr/bin/env bash
# Build release archives into dist/, plus SHA256SUMS.
#
#   scripts/build-release.sh                 # every platform
#   scripts/build-release.sh linux-arm64     # just the named platforms
#   VERSION=1.2.3 scripts/build-release.sh   # set the version the binary
#                                            # reports (a leading "v", as in
#                                            # a tag, is fine)
#
# Zig cross-compiles every platform from any host, with no extra toolchain:
#   linux-x86_64, linux-arm64, linux-armv7, linux-riscv64
#                              static musl binaries
#   windows-x86_64, windows-arm64
#                              MinGW-style .exe
#   macos-arm64, macos-x86_64  Apple silicon and Intel
set -euo pipefail
cd "$(dirname "$0")/.."
VERSION="${VERSION:-}"

platforms=("${@:-linux-x86_64 linux-arm64 linux-armv7 linux-riscv64 windows-x86_64 windows-arm64 macos-arm64 macos-x86_64}")
# Allow both `script a b` and the default list in one string.
read -r -a platforms <<<"${platforms[*]}"

VERSION="${VERSION#v}"  # accept a tag name such as v1.2.3
version_flag=()
if [[ -n "$VERSION" ]]; then
  if ! [[ "$VERSION" =~ ^[0-9]+\.[0-9]+\.[0-9]+([-+].+)?$ ]]; then
    echo "invalid VERSION '$VERSION'" >&2
    exit 1
  fi
  version_flag=("-Dversion=$VERSION")
fi

# Build one Zig target; prints the path of the binary.
build() {
  local prefix="zig-out/release/$1"
  zig build -Doptimize=safe -Dtarget="$1" "${version_flag[@]}" --prefix "$prefix" >&2
  echo "$prefix/bin/eclipse-web-station$2"
}

rm -rf dist zig-out/release
mkdir -p dist/stage
for platform in "${platforms[@]}"; do
  echo "==> $platform" >&2
  stage="dist/stage/$platform"
  mkdir -p "$stage"
  case "$platform" in
    linux-x86_64) cp "$(build x86_64-linux-musl "")" "$stage/" ;;
    linux-arm64) cp "$(build aarch64-linux-musl "")" "$stage/" ;;
    linux-armv7) cp "$(build arm-linux-musleabihf "")" "$stage/" ;;
    linux-riscv64) cp "$(build riscv64-linux-musl "")" "$stage/" ;;
    windows-x86_64) cp "$(build x86_64-windows-gnu .exe)" "$stage/" ;;
    windows-arm64) cp "$(build aarch64-windows-gnu .exe)" "$stage/" ;;
    macos-arm64) cp "$(build aarch64-macos "")" "$stage/" ;;
    macos-x86_64) cp "$(build x86_64-macos "")" "$stage/" ;;
    *) echo "unknown platform '$platform'" >&2; exit 1 ;;
  esac
  cp README.md LICENSE "$stage/"
  asset="eclipse-web-station-$platform"
  if [[ "$platform" == windows-* ]]; then
    (cd "$stage" && zip -q -r "../../$asset.zip" .)
  else
    tar -C "$stage" -czf "dist/$asset.tar.gz" .
  fi
done
rm -rf dist/stage
# sha256sum on Linux, shasum on macOS; both print the same format.
if command -v sha256sum >/dev/null; then sha256=(sha256sum); else sha256=(shasum -a 256); fi
(cd dist && "${sha256[@]}" eclipse-web-station-* | tee SHA256SUMS)
