#!/usr/bin/env bash
# Install Eclipse WebStation from its GitHub releases (Linux, macOS, and
# Windows in Git Bash, MSYS2 or Cygwin).
#
#   curl -fsSL https://raw.githubusercontent.com/Tawasaw/EclipseWebStation/main/install.sh | bash
#
# Options (pass after `bash -s --` when piping, e.g. `| bash -s -- --version v0.4.0`):
#   --dir DIR        install into DIR (default: ~/.local/bin)
#   --version TAG    install release TAG (default: the latest release)
#   -h, --help       show this help
#
# The same settings can come from the environment: WEBSTATION_INSTALL_DIR, WEBSTATION_VERSION.
set -euo pipefail

REPO="Tawasaw/EclipseWebStation"
NAME="eclipse-web-station"

say() { printf '%s\n' "$*"; }
die() { printf 'error: %s\n' "$*" >&2; exit 1; }

usage() {
  cat <<'USAGE'
Install Eclipse WebStation from its GitHub releases (Linux, macOS, and
Windows in Git Bash, MSYS2 or Cygwin).

Usage: install.sh [--dir DIR] [--version TAG]
  --dir DIR        install into DIR (default: ~/.local/bin)
  --version TAG    install release TAG (default: the latest release)
  -h, --help       show this help

The same settings can come from the environment: WEBSTATION_INSTALL_DIR, WEBSTATION_VERSION.
USAGE
}

# Everything runs inside main, so a partially downloaded script does nothing.
main() {
  local install_dir="${WEBSTATION_INSTALL_DIR:-$HOME/.local/bin}"
  local version="${WEBSTATION_VERSION:-latest}"
  while [[ $# -gt 0 ]]; do
    case "$1" in
      --dir) [[ $# -ge 2 ]] || die "--dir needs a directory"; install_dir="$2"; shift 2 ;;
      --version) [[ $# -ge 2 ]] || die "--version needs a release tag"; version="$2"; shift 2 ;;
      -h | --help) usage; exit 0 ;;
      *) die "unknown option '$1' (see --help)" ;;
    esac
  done

  local platform
  platform="$(detect_platform)"
  local asset exe="$NAME"
  if [[ "$platform" == windows-* ]]; then
    asset="$NAME-$platform.zip"
    exe="$NAME.exe"
  else
    asset="$NAME-$platform.tar.gz"
  fi
  # WEBSTATION_BASE_URL points at another release location (mirrors, testing).
  local base
  if [[ -n "${WEBSTATION_BASE_URL:-}" ]]; then
    base="$WEBSTATION_BASE_URL"
  elif [[ "$version" == latest ]]; then
    base="https://github.com/$REPO/releases/latest/download"
  else
    [[ "$version" == v* ]] || version="v$version"
    base="https://github.com/$REPO/releases/download/$version"
  fi

  local tmp
  tmp="$(mktemp -d)"
  # shellcheck disable=SC2064  # expand $tmp now, while it is set
  trap "rm -rf '$tmp'" EXIT

  say "Downloading $asset ($version release)..."
  download "$base/$asset" "$tmp/$asset" ||
    die "could not download $base/$asset
  Check that release '$version' exists and includes $asset:
  https://github.com/$REPO/releases"
  if download "$base/SHA256SUMS" "$tmp/SHA256SUMS" 2>/dev/null; then
    verify_checksum "$tmp" "$asset"
  else
    say "warning: no SHA256SUMS in this release; skipping checksum verification"
  fi

  extract "$tmp/$asset" "$tmp" "$exe" || die "$asset does not contain $exe"
  mkdir -p "$install_dir"
  install -m 755 "$tmp/$exe" "$install_dir/$exe"
  if [[ "$platform" == macos-* ]]; then
    # Downloads made by curl aren't quarantined, but clear it in case.
    xattr -d com.apple.quarantine "$install_dir/$exe" 2>/dev/null || true
  fi

  local installed
  installed="$("$install_dir/$exe" --version 2>/dev/null || true)"
  say "Installed ${installed:-$NAME} to $install_dir/$exe"
  path_hint "$install_dir"
  say "Run '$NAME' to start it; the UI opens in your web browser."
}

detect_platform() {
  local os arch
  os="$(uname -s)"
  arch="$(uname -m)"
  case "$os" in
    Darwin)
      # A shell under Rosetta reports x86_64; prefer the native build.
      if [[ "$(sysctl -n sysctl.proc_translated 2>/dev/null)" == 1 ]]; then arch=arm64; fi
      case "$arch" in
        arm64) echo macos-arm64 ;;
        x86_64) echo macos-x86_64 ;;
        *) die "no prebuilt binary for macOS on $arch (supported: arm64, x86_64)" ;;
      esac
      ;;
    Linux)
      # A 32-bit OS on a 64-bit CPU (e.g. Raspberry Pi OS) can report aarch64.
      if [[ "$arch" == aarch64 || "$arch" == arm64 ]] && [[ "$(getconf LONG_BIT 2>/dev/null)" == 32 ]]; then
        arch=armv7l
      fi
      case "$arch" in
        x86_64 | amd64) echo linux-x86_64 ;;
        aarch64 | arm64) echo linux-arm64 ;;
        armv7* | armv8l) echo linux-armv7 ;;
        riscv64) echo linux-riscv64 ;;
        *) die "no prebuilt binary for Linux on $arch (supported: x86_64, aarch64, armv7, riscv64)" ;;
      esac
      ;;
    MINGW* | MSYS* | CYGWIN*)
      # x64 emulation on Windows ARM hides the real CPU from uname.
      case "${PROCESSOR_ARCHITEW6432:-${PROCESSOR_ARCHITECTURE:-$arch}}" in
        ARM64 | arm64 | aarch64) echo windows-arm64 ;;
        AMD64 | x86_64) echo windows-x86_64 ;;
        *) die "no prebuilt binary for Windows on $arch (supported: x86_64, ARM64)" ;;
      esac
      ;;
    *) die "no prebuilt binary for $os; see https://github.com/$REPO/releases" ;;
  esac
}

# Extract only the program from a release archive.
extract() {
  local archive="$1" dir="$2" file="$3"
  case "$archive" in
    *.zip)
      if command -v unzip >/dev/null; then
        unzip -q -o "$archive" "$file" -d "$dir"
      else
        # bsdtar (Windows 10+ tar.exe, MSYS2) also reads zip files.
        tar -xf "$archive" -C "$dir" "$file"
      fi
      ;;
    *) tar -xzf "$archive" -C "$dir" "./$file" 2>/dev/null || tar -xzf "$archive" -C "$dir" "$file" ;;
  esac
}

download() {
  if command -v curl >/dev/null; then
    curl -fsSL --retry 2 -o "$2" "$1"
  elif command -v wget >/dev/null; then
    wget -q -O "$2" "$1"
  else
    die "curl or wget is required"
  fi
}

verify_checksum() {
  local dir="$1" asset="$2" expected actual
  expected="$(awk -v f="$asset" '$2 == f || $2 == "*" f { print $1 }' "$dir/SHA256SUMS")"
  [[ -n "$expected" ]] || die "SHA256SUMS has no entry for $asset"
  if command -v sha256sum >/dev/null; then
    actual="$(sha256sum "$dir/$asset" | awk '{ print $1 }')"
  elif command -v shasum >/dev/null; then
    actual="$(shasum -a 256 "$dir/$asset" | awk '{ print $1 }')"
  else
    say "warning: no sha256sum or shasum found; skipping checksum verification"
    return
  fi
  [[ "$expected" == "$actual" ]] || die "checksum mismatch for $asset (expected $expected, got $actual)"
  say "Checksum verified."
}

path_hint() {
  local dir="$1"
  case ":$PATH:" in
    *":$dir:"*) return ;;
  esac
  say ""
  say "$dir is not on your PATH. Add it with:"
  case "$(basename "${SHELL:-}")" in
    fish) say "  fish_add_path $dir" ;;
    zsh) say "  echo 'export PATH=\"$dir:\$PATH\"' >> ~/.zshrc && exec zsh" ;;
    *) say "  echo 'export PATH=\"$dir:\$PATH\"' >> ~/.bashrc && exec bash" ;;
  esac
  say ""
}

main "$@"
