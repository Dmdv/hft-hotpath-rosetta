#!/usr/bin/env bash
# Interleaved benchmark of the three release binaries on an idle host.
#
#   scripts/run-bench.sh [--rounds N] [--iters N] [--warmup-ms N] [--min-idle PCT]
#                        [--max-wait SEC] [--out FILE]
#
# Every round runs all three binaries once and rotates their order, so a multiple of three rounds
# puts each language into each position equally often. The raw rows go to FILE, by default
# bench-out/local.jsonl, and a description of the host, the compilers and the settings goes next to
# it with a .meta.json suffix. The published data is replaced only when FILE names it.
set -euo pipefail
# shellcheck source=scripts/common.sh
. "$(dirname "${BASH_SOURCE[0]}")/common.sh"
need jq cargo zig make

rounds=12 iters=2000 warmup_ms=40 min_idle=80 max_wait=600
out="$ROOT/bench-out/local.jsonl"
while [ "$#" -gt 0 ]; do
  [ "$#" -ge 2 ] || die "$1 needs a value"
  case "$1" in
    --rounds) rounds=$2 ;;
    --iters) iters=$2 ;;
    --warmup-ms) warmup_ms=$2 ;;
    --min-idle) min_idle=$2 ;;
    --max-wait) max_wait=$2 ;;
    --out) out=$2 ;;
    *) die "unknown argument: $1" ;;
  esac
  shift 2
done
[ $((rounds % 3)) -eq 0 ] || echo "note: $rounds rounds do not balance the three start orders" >&2

TMP="$(mktemp -d)"
trap 'rm -rf "$TMP"' EXIT

# Idle CPU of the whole host over one second, in whole percent.
host_idle() {
  if [ "$(uname -s)" = Darwin ]; then
    top -l 2 -n 0 -s 1 | awk '/^CPU usage/ { idle = $7 } END { printf "%d\n", idle }'
  else
    { head -n 1 /proc/stat; sleep 1; head -n 1 /proc/stat; } | awk '
      { total = 0; for (i = 2; i <= 9; i++) total += $i; idle = $5 + $6 }
      NR == 1 { t = total; d = idle }
      END { printf "%d\n", 100 * (idle - d) / (total - t) }'
  fi
}
# Sets $idle once the host is idle enough.
wait_for_idle() {
  local deadline=$((SECONDS + max_wait))
  while :; do
    idle="$(host_idle)"
    [ "$idle" -lt "$min_idle" ] || return 0
    [ "$SECONDS" -lt "$deadline" ] ||
      die "host is only $idle% idle, $min_idle% is required (see --min-idle, --max-wait)"
    echo "      host is $idle% idle, waiting for $min_idle%" >&2
    sleep 5
  done
}

for lang in $LANGS; do
  build "$lang" >"$TMP/build.log" 2>&1 || {
    cat "$TMP/build.log"
    die "$lang build failed"
  }
  "$(binary "$lang")" --verify | jq -c .batch >"$TMP/golden.$lang"
done
for lang in cpp26 rust; do
  cmp -s "$TMP/golden.zig" "$TMP/golden.$lang" ||
    die "the implementations disagree: run scripts/verify-all.sh"
done

started="$(date -u +%Y-%m-%dT%H:%M:%SZ)"
round=1
while [ "$round" -le "$rounds" ]; do
  case $((round % 3)) in
    1) order="zig cpp26 rust" ;;
    2) order="cpp26 rust zig" ;;
    0) order="rust zig cpp26" ;;
  esac
  position=1
  for lang in $order; do
    wait_for_idle
    "$(binary "$lang")" --bench --runs 1 --iters "$iters" --warmup-ms "$warmup_ms" --json |
      jq -c --argjson round "$round" --argjson position "$position" --argjson idle "$idle" \
        '{lang, round: $round, position: $position, host_idle_pct: $idle} + del(.lang, .run)' \
        >>"$TMP/rows.jsonl"
    position=$((position + 1))
  done
  echo "ok    round $round/$rounds: $order"
  round=$((round + 1))
done

# Every row must carry the checksum that --verify computed for its stage.
jq -es --slurpfile golden "$TMP/golden.zig" --argjson rounds "$rounds" --argjson iters "$iters" '
  length == $rounds * 3 * 7
  and all(.[]; .checksum == $golden[0].parity_checksum[.stage]
    and .msgs == $iters * $golden[0].msgs and .elapsed_ns > 0)
  and (group_by([.lang, .stage]) | all(.[]; length == $rounds))
' "$TMP/rows.jsonl" >/dev/null || die "a row is missing or has a wrong checksum"

if [ "$(uname -s)" = Darwin ]; then
  cpu_name="$(sysctl -n machdep.cpu.brand_string)" os="macOS $(sw_vers -productVersion)"
  cxx="${CXX:-/opt/homebrew/opt/llvm/bin/clang++}"
else
  cpu_name="$(awk -F ': ' '/^model name/ { print $2; exit }' /proc/cpuinfo)" os="Linux $(uname -r)"
  cxx="${CXX:-clang++}"
fi
# From the temporary directory, because `zig cc --version` leaves an empty a.o behind.
zig_llvm="$(cd "$TMP" && zig cc --version | sed -n '1s/.*version \([0-9.]*\).*/\1/p')"
revision="$(git -C "$ROOT" log -1 --format=%h -- rust cpp26 zig)"
[ -z "$(git -C "$ROOT" status --porcelain -- rust cpp26 zig)" ] || revision="$revision (modified)"
jq -n --arg started "$started" --arg cpu "$cpu_name" --arg cores "$(getconf _NPROCESSORS_ONLN)" \
  --arg os "$os" --arg revision "$revision" \
  --arg zig "$(zig version) (LLVM $zig_llvm)" \
  --arg cxx "$("$cxx" --version | head -n 1)" \
  --arg rust "$(rustc "+$RUST_TOOLCHAIN" --version) (LLVM $(rustc "+$RUST_TOOLCHAIN" -vV | sed -n 's/^LLVM version: //p'))" \
  --argjson rounds "$rounds" --argjson iters "$iters" --argjson warmup "$warmup_ms" \
  --argjson min_idle "$min_idle" --slurpfile golden "$TMP/golden.zig" --slurpfile rows "$TMP/rows.jsonl" '
  {started: $started, source_revision: $revision, cpu: $cpu, logical_cpus: ($cores | tonumber), os: $os,
   compilers: {zig: $zig, cpp26: $cxx, rust: $rust},
   rounds: $rounds, iterations: $iters, messages_per_batch: $golden[0].msgs,
   batch_bytes: $golden[0].bytes, batch_fixture_hash: $golden[0].fixture_hash, warmup_ms: $warmup,
   required_idle_pct: $min_idle, observed_idle_pct: ($rows | map(.host_idle_pct) | {min: min, max: max})}
' >"$TMP/meta.json"

mkdir -p "$(dirname "$out")"
mv "$TMP/rows.jsonl" "$out"
mv "$TMP/meta.json" "${out%.jsonl}.meta.json"
echo "wrote $((rounds * 21)) rows to ${out#"$ROOT"/}"
"$ROOT/scripts/summarize-bench.sh" "$out"
