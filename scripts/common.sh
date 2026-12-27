# Shared by the other scripts; source it, do not run it.
# shellcheck shell=bash disable=SC2034 # the variables are used by the scripts that source it

ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
LANGS="zig cpp26 rust"
STAGES="scan_newlines_v1 parse_v1 parse_v2 parse_v2_book parse_v2_book_microprice
full_v2_book_microprice_ring full_v1_book_microprice_ring"
RUST_TOOLCHAIN="1.101.0"
ZIG_VERSION="0.17.1"

die() {
  printf 'error: %s\n' "$*" >&2
  exit 1
}

need() {
  local tool
  for tool in "$@"; do
    command -v "$tool" >/dev/null 2>&1 || die "$tool is not installed"
  done
}

binary() {
  case "$1" in
    zig) echo "$ROOT/zig/zig-out/bin/hft_rosetta_zig" ;;
    cpp26) echo "$ROOT/cpp26/bin/hft_rosetta_cpp26" ;;
    rust) echo "$ROOT/rust/target/release/hft_rosetta_rust" ;;
    *) die "unknown language: $1" ;;
  esac
}

# Release builds. The CPU baseline is native on Apple silicon, x86-64-v3 on x86_64 and the generic
# Armv8 baseline on Linux arm64.
build() {
  case "$1" in
    zig)
      [ "$(zig version)" = "$ZIG_VERSION" ] || die "Zig $ZIG_VERSION is required"
      local cpu=()
      case "$(uname -m)" in
        x86_64) cpu=(-Dcpu=x86_64_v3) ;;
        aarch64) cpu=(-Dcpu=baseline) ;;
      esac
      (cd "$ROOT/zig" && zig build -Doptimize=ReleaseFast ${cpu[@]+"${cpu[@]}"})
      ;;
    cpp26) make -C "$ROOT/cpp26" build ;;
    # `cd`, because cargo looks for .cargo/config.toml from the current directory.
    rust) (cd "$ROOT/rust" && cargo "+$RUST_TOOLCHAIN" build --release --locked) ;;
  esac
}
