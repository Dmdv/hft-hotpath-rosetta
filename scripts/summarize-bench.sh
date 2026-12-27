#!/usr/bin/env bash
# Prints the median [min..max] table of a raw benchmark file.
set -euo pipefail
# shellcheck source=scripts/common.sh
. "$(dirname "${BASH_SOURCE[0]}")/common.sh"
need jq

file="${1:-$ROOT/benchmarks/data/cost_model_m3_ultra.jsonl}"
# shellcheck disable=SC2086 # the stage names are meant to be split
jq -rs --args '
  def median: sort | (.[(length - 1) / 2 | floor] + .[length / 2 | floor]) / 2;
  def fixed($digits): . * pow(10; $digits) | round | tostring
    | (("0" * ([0, $digits + 1 - length] | max)) // "") + .
    | .[:-$digits] + "." + .[-$digits:];
  . as $rows
  | def cell($lang; $stage): [$rows[] | select(.lang == $lang and .stage == $stage).ns_per_msg];
    def show: "\(median | fixed(2)) [\(min | fixed(2))..\(max | fixed(2))]";
  "| Stage (ns per message) | Zig | C++26 | Rust | Spread of medians |",
  "| :--- | ---: | ---: | ---: | ---: |",
  ($ARGS.positional[] as $stage
    | [cell("zig"; $stage), cell("cpp26"; $stage), cell("rust"; $stage)]
    | "| `\($stage)` | \(map(show) | join(" | ")) | \(map(median) | max - min | fixed(2)) |"),
  "",
  "| Speedup of medians | Zig | C++26 | Rust |",
  "| :--- | ---: | ---: | ---: |",
  ([["parse_v1", "parse_v2"], ["full_v1_book_microprice_ring", "full_v2_book_microprice_ring"]][]
    | . as [$v1, $v2]
    | "| `\($v1)` / `\($v2)` | \(["zig", "cpp26", "rust"]
        | map("\((cell(.; $v1) | median) / (cell(.; $v2) | median) | fixed(2))x") | join(" | ")) |")
' $STAGES <"$file"
