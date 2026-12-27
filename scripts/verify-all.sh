#!/usr/bin/env bash
# Builds and tests all three implementations, then requires bit-for-bit equal results.
set -euo pipefail
# shellcheck source=scripts/common.sh
. "$(dirname "${BASH_SOURCE[0]}")/common.sh"
need jq cargo zig make

TMP="$(mktemp -d)"
trap 'rm -rf "$TMP"' EXIT

# Formatting, lints, native tests and the release build of one language.
check_lang() {
  case "$1" in
    zig) (cd "$ROOT/zig" && zig fmt --check build.zig src && zig build test --summary all) ;;
    cpp26) make -C "$ROOT/cpp26" test ;;
    rust)
      (
        cd "$ROOT/rust"
        cargo "+$RUST_TOOLCHAIN" fmt --check
        cargo "+$RUST_TOOLCHAIN" clippy --all-targets --locked -- -D warnings
        cargo "+$RUST_TOOLCHAIN" test --locked
      )
      ;;
  esac
  build "$1"
}

# Succeeds only if every file reports a pass and all of them agree on every value.
same_golden() {
  jq -es '
    length == 3
    and (map(.lang) | unique | length) == 3
    and all(.[]; .verify == "pass" and .checks_failed == 0 and .checks_passed > 300)
    and (map(del(.lang)) | unique | length) == 1
    and all(.[] | .book_depth_checksum, .crossed_book_checksum, .mutation_checksum;
      test("^0x[0-9a-f]{16}$"))
    and all(.[] | .parity, .batch;
      (.fixture_hash | test("^0x[0-9a-f]{16}$"))
      and (.parity_checksum
        | (length == 7)
        and (.parse_v1 == .parse_v2)
        and (.full_v1_book_microprice_ring == .full_v2_book_microprice_ring)
        and (map(select(test("^0x[0-9a-f]{16}$"))) | length) == 7))
  ' "$@" >/dev/null
}

echo "== build and native tests (three languages in parallel)"
pids=""
for lang in $LANGS; do
  (set -e; check_lang "$lang") >"$TMP/$lang.log" 2>&1 &
  pids="$pids $!"
done
failed=""
for lang in $LANGS; do
  pid="${pids# }"
  pid="${pid%% *}"
  pids="${pids# }"
  pids="${pids#"$pid"}"
  if wait "$pid"; then
    echo "ok    $lang"
  else
    echo "FAIL  $lang"
    cat "$TMP/$lang.log"
    failed=1
  fi
done
[ -z "$failed" ] || die "a build or a native test failed"

echo "== self-verification of the release binaries"
for lang in $LANGS; do
  "$(binary "$lang")" --verify >"$TMP/$lang.json" || die "$lang --verify failed"
  jq -r '"ok    \(.lang): \(.checks_passed) checks"' "$TMP/$lang.json"
done

echo "== parity: Zig == C++26 == Rust, parse_v1 == parse_v2, full_v1 == full_v2"
same_golden "$TMP"/{zig,cpp26,rust}.json || {
  jq -S . "$TMP"/{zig,cpp26,rust}.json
  die "the three implementations disagree"
}
jq -r '
  (.parity, .batch)
  | "ok    \(.msgs) messages, \(.bytes) bytes, fixture_hash \(.fixture_hash)",
    (.parity_checksum | to_entries[] | "        \(.value)  \(.key)")
' "$TMP/rust.json"
jq -r '"ok    \(.checks_passed) checks in each language",
  "ok    book_depth_checksum   \(.book_depth_checksum)",
  "ok    crossed_book_checksum \(.crossed_book_checksum)",
  "ok    mutation_checksum     \(.mutation_checksum)"' "$TMP/rust.json"

echo "== negative checks: the gate and the binaries reject bad input"
reject_golden() { # description, jq edit of the C++ result
  jq "$2" "$TMP/cpp26.json" >"$TMP/bad.json"
  ! same_golden "$TMP/zig.json" "$TMP/bad.json" "$TMP/rust.json" || die "gate accepted: $1"
  echo "ok    gate rejects: $1"
}
reject_golden "a different fixture hash" '.parity.fixture_hash = "0x0000000000000000"'
reject_golden "a different stage checksum" '.batch.parity_checksum.parse_v2_book = "0x0000000000000000"'
reject_golden "a missing stage" 'del(.parity.parity_checksum.scan_newlines_v1)'
reject_golden "a different result on crossed prices" '.crossed_book_checksum = "0x0000000000000000"'
reject_golden "a different number of checks" '.checks_passed += 1'
reject_golden "a failed self-check" '.verify = "fail" | .checks_failed = 1'
for lang in $LANGS; do
  for args in "" "--unknown" "--verify extra" "--bench --iters" "--bench --iters 0" "--bench --iters x"; do
    rc=0
    # shellcheck disable=SC2086 # the arguments are meant to be split
    "$(binary "$lang")" $args >/dev/null 2>&1 || rc=$?
    [ "$rc" -eq 2 ] || die "$lang '$args' exited with $rc instead of 2"
  done
  echo "ok    $lang rejects bad arguments"
done

echo "== appending output to a file keeps what it holds"
for lang in $LANGS; do
  echo "first line" >"$TMP/append"
  "$(binary "$lang")" --verify >>"$TMP/append"
  "$(binary "$lang")" --bench --iters 1 --warmup-ms 0 --json >>"$TMP/append"
  [ "$(head -n 1 "$TMP/append")" = "first line" ] && [ "$(wc -l <"$TMP/append")" -eq 9 ] ||
    die "$lang does not append to its standard output"
  echo "ok    $lang appends"
done

echo "== published pages"
"$ROOT/scripts/check-docs.sh"
echo "PASS"
