#!/usr/bin/env bash
# Disassembles the three release binaries and checks the claims about their hot paths:
#
#   1. a hot function leaves itself only for the scalar fallbacks listed here, so it contains no
#      library call, allocation, panic, indirect call or system call;
#   2. the measured stages contain exactly the expected number of SIMD mask instructions;
#   3. every v2 stage converts all twelve digit groups of a message, so they do equal work;
#   4. creating an inplace vector does not zero its storage;
#   5. on arm64, the ring publish paths execute the expected full barriers (dmb ish).
#
# Control functions break the rules on purpose. The script fails if it accepts one of them.
set -euo pipefail
# shellcheck source=scripts/common.sh
. "$(dirname "${BASH_SOURCE[0]}")/common.sh"

TMP="$(mktemp -d)"
trap 'rm -rf "$TMP"' EXIT

if [ "$(uname -s)" = Darwin ]; then
  # Mach-O mode prints the names behind symbol stubs, such as _bzero.
  OBJDUMP="${OBJDUMP:-/opt/homebrew/opt/llvm/bin/llvm-objdump}"
  FLAGS="--macho -d --no-show-raw-insn" MACHO=1
else
  # GNU objdump prints the names behind PLT and GOT entries, such as memset.
  OBJDUMP="${OBJDUMP:-objdump}"
  FLAGS="-d --no-show-raw-insn" MACHO=0
fi
need "$OBJDUMP"

# Per 64-byte block: how many byte compares and mask extractions one eq_mask_64 takes.
case "$(uname -m)" in
  arm64 | aarch64)
    ISA="NEON" PER_BLOCK=4
    COMPARE='cmeq(\.16b|[[:space:]]+v[0-9]+\.16b)'
    MASK='addp(\.16b|[[:space:]]+v[0-9]+\.16b)'
    DIGITS='#0xf0f0f0f0f0f0f0f$'
    ;;
  x86_64)
    ISA="AVX2" PER_BLOCK=2
    COMPARE='vpcmpeqb.*%ymm'
    MASK='vpmovmskb.*%ymm'
    # shellcheck disable=SC2016 # a literal dollar sign
    DIGITS='imul[a-z]*[[:space:]]+\$0x640001,'
    ;;
  *) die "unsupported architecture: $(uname -m)" ;;
esac

# Function, a colon, and the fallbacks it calls. The list is exact in both directions.
HOT="
stage_scan_newlines_v1:
stage_parse_v2:uint,fixed9,ticker
stage_parse_v2_book:uint,fixed9,ticker
stage_parse_v2_book_microprice:uint,fixed9,ticker,microprice
stage_full_v2_book_microprice_ring:uint,fixed9,ticker,microprice
probe_inplace_vec_init:
probe_parse_fixed9_v2:fixed9
probe_parse_ticker_v2:uint,fixed9,ticker
probe_book_apply:
probe_ring_push:
"
V2_STAGES="stage_parse_v2 stage_parse_v2_book stage_parse_v2_book_microprice stage_full_v2_book_microprice_ring"

# Prints the short name of a fallback symbol, or the symbol itself if it is not one of them.
short_names() { # language
  local uint fixed9 ticker microprice
  case "$1" in
    zig)
      uint='parser\.scalarUint' fixed9='parser\.scalarFixed9' ticker='parser\.scalarTicker'
      microprice='book_ring\.micropriceI128'
      ;;
    cpp26)
      uint='_ZN3hft11scalar_uintE[A-Za-z0-9_]*' fixed9='_ZN3hft13scalar_fixed9E[A-Za-z0-9_]*'
      ticker='_ZN3hft13scalar_tickerE[A-Za-z0-9_]*' microprice='_ZN3hft15microprice_i128E[a-z]*'
      ;;
    rust)
      uint='_RNvNtCs[A-Za-z0-9]+_16hft_rosetta_rust11simd_parser11scalar_uint'
      fixed9='_RNvNtCs[A-Za-z0-9]+_16hft_rosetta_rust11simd_parser13scalar_fixed9'
      ticker='_RNvNtCs[A-Za-z0-9]+_16hft_rosetta_rust11simd_parser13scalar_ticker'
      microprice='_RNvNtCs[A-Za-z0-9]+_16hft_rosetta_rust9book_ring15microprice_i128'
      ;;
  esac
  sed -E -e "s/^$uint\$/uint/" -e "s/^$fixed9\$/fixed9/" -e "s/^$ticker\$/ticker/" \
    -e "s/^$microprice\$/microprice/"
}

# Writes every probe, control and stage of a disassembly to its own file.
split_functions() { # language
  awk -v prefix="$TMP/$1." '
    /^[^ \t].*:$/ {
      label = $NF
      gsub(/[<>:]/, "", label)
      sub(/^_/, "", label)
      if (file != "") close(file)
      file = label ~ /^(probe|control|stage)_[a-z0-9_]+$/ ? prefix label : ""
      next
    }
    file != "" { print > file }
  '
}

# Lists where a function transfers control to outside of itself, one target per line: calls, tail
# calls and conditional branches. Indirect transfers and system calls are listed by their kind.
exits() { # language, function
  awk -v self="$2" -v macho="$MACHO" '
    function pad(hex) { sub(/^0x/, "", hex); return sprintf("%16s", hex) } # comparable as text
    $1 !~ /^[0-9a-f]+:$/ { next }
    {
      here = $1; sub(/:$/, "", here); last = pad(here)
      if (first == "") first = last
      op = $2; arg = 3
      while (op ~ /^(notrack|bnd|lock|rep[a-z]*)$/) { op = $arg; arg++ }
      if (op ~ /^(svc|syscall|sysenter|int|hvc|smc)$/) { print "system-call"; next }
      if (op ~ /^(blr|br|blra|bra)[a-z]*$/) { print "indirect"; next }
      arm = op ~ /^(b|bl|b\.[a-z]+|bc\.[a-z]+|cbn?z|tbn?z)$/
      x86 = op ~ /^(callq?|j[a-z]+)$/
      if (!arm && !x86) next
      named = ""
      if (match($0, /symbol stub for: .*/)) named = substr($0, RSTART + 17)
      else if (match($0, /<.*>/)) named = substr($0, RSTART + 1, RLENGTH - 2)
      if (named == "" && $arg ~ /^\*/) { print "indirect"; next }
      if (named == "") {
        named = $NF
        if (named ~ /^0x[0-9a-f]+$/) { address[++n] = pad(named); next }
      }
      if (macho) sub(/^_/, "", named)
      if (named != self && index(named, self "+0x") != 1) print named
    }
    END { for (i = 1; i <= n; i++) if (address[i] < first || address[i] > last) print "address " address[i] }
  ' "$TMP/$1.$2" | short_names "$1" | sort | uniq -c | awk '{ n = $1; $1 = ""; print substr($0, 2), n }'
}

body() { # language, function. Fails if it is missing, so a renamed symbol cannot pass a check.
  [ -s "$TMP/$1.$2" ] || die "$1: no function $2 in the binary"
}
ok() { printf 'ok    %-6s %-36s %s\n' "$@"; }

calls_exactly() { # language, function, comma-separated fallbacks
  body "$1" "$2"
  local found expected
  found="$(exits "$1" "$2")"
  expected="$(printf '%s' "$3" | tr ',' '\n' | sort)"
  [ "$(printf '%s\n' "$found" | sed -E 's/ [0-9]+$//')" = "$expected" ] ||
    die "$1: $2 may only call [$3] but leaves to: $(printf '%s' "$found" | tr '\n' ';')"
  found="$(printf '%s' "$found" | sed -E 's/ ([0-9]+)$/ x\1/' | paste -sd , - | sed 's/,/, /g')"
  ok "$1" "$2" "calls: ${found:-none}"
}
rejected() { # language, control function, pattern of a target that makes it fail
  body "$1" "$2"
  local found
  found="$(exits "$1" "$2" | grep -iE "$3")" ||
    die "$1: the rule accepts $2, which calls: $(exits "$1" "$2" | tr '\n' ';')"
  found="${found%%$'\n'*}"
  ok "$1" "$2" "rejected, as it must be: ${found% *}"
}
exactly() { # language, function, pattern, count, description
  body "$1" "$2"
  local n
  n="$(grep -cE "$3" "$TMP/$1.$2" || true)"
  [ "$n" -eq "$4" ] || die "$1: $2 has $n x $5 instead of $4"
  ok "$1" "$2" "$n x $5"
}

for lang in $LANGS; do
  bin="$(binary "$lang")"
  [ -x "$bin" ] || die "$bin is missing: run scripts/verify-all.sh first"
  # shellcheck disable=SC2086 # the flags are meant to be split
  "$OBJDUMP" $FLAGS "$bin" | split_functions "$lang" &
done
wait

echo "== hot functions leave only for the documented scalar fallbacks"
for lang in $LANGS; do
  for entry in $HOT; do
    calls_exactly "$lang" "${entry%%:*}" "${entry#*:}"
  done
done

echo "== controls: the same rule rejects a library call, an allocation, an indirect call, a panic"
for lang in $LANGS; do
  rejected "$lang" control_zeroed_init 'memset|bzero'
  case "$lang" in
    cpp26) allocation='^_Zn[wa]' ;; # operator new
    zig) allocation='alloc|mmap|system-call' ;;
    rust) allocation='___?rust_alloc|___?rdl_alloc|malloc' ;;
  esac
  rejected "$lang" control_heap_allocation "$allocation"
  rejected "$lang" control_indirect_call '^indirect'
done
rejected rust control_bounds_check 'panic_bounds_check'

echo "== $ISA: exact number of mask instructions (1 block in the scan, 2 more in the parser)"
for lang in $LANGS; do
  exactly "$lang" stage_scan_newlines_v1 "$COMPARE" "$PER_BLOCK" "byte compare"
  exactly "$lang" stage_scan_newlines_v1 "$MASK" "$PER_BLOCK" "mask extraction"
  for fn in $V2_STAGES; do
    exactly "$lang" "$fn" "$COMPARE" $((3 * PER_BLOCK)) "byte compare"
    exactly "$lang" "$fn" "$MASK" $((3 * PER_BLOCK)) "mask extraction"
  done
done

echo "== equal work: every v2 stage converts all twelve digit groups"
for lang in $LANGS; do
  for fn in $V2_STAGES; do
    exactly "$lang" "$fn" "$DIGITS" 12 "digit group conversion"
  done
done

echo "== creating an inplace vector does not zero its storage inline either"
for lang in $LANGS; do
  exactly "$lang" probe_inplace_vec_init 'rep[[:space:]]+stos' 0 "inline fill"
done

if [ "$ISA" = NEON ]; then
  echo "== arm64: exact number of full barriers in the ring publish paths"
  for lang in $LANGS; do
    exactly "$lang" probe_ring_push 'dmb[[:space:]]+ish' 1 "full barrier"
    exactly "$lang" stage_full_v2_book_microprice_ring 'dmb[[:space:]]+ish' 2 "full barrier"
    exactly "$lang" stage_full_v1_book_microprice_ring 'dmb[[:space:]]+ish' 2 "full barrier"
  done
fi
echo "PASS"
