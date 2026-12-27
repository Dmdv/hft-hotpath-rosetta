#!/usr/bin/env bash
# Checks the published pages: every local link leads to a file, every line anchor leads to a line
# with the named symbol, and the result tables are those of the committed raw data.
set -euo pipefail
# shellcheck source=scripts/common.sh
. "$(dirname "${BASH_SOURCE[0]}")/common.sh"
need jq

TMP="$(mktemp -d)"
trap 'rm -rf "$TMP"' EXIT

# The anchors that GitHub gives to the headings of a page.
headings() { # page file
  sed -nE 's/^#+ //p' "$1" | tr '[:upper:]' '[:lower:]' | sed -E 's/[^a-z0-9 _-]//g; s/ /-/g'
}

# Reads one page and resolves its links from the directory that the page is published in.
# Prints the number of line anchors.
check_links() { # page file, directory
  local link label url path line anchors=0 bad=0
  while IFS= read -r link; do
    label="${link#\[}" label="${label%%\]*}" label="${label//\`/}"
    url="${link##*\](}" url="${url%\)}"
    case "$url" in http://* | https://* | \#*) continue ;; esac
    path="$2/${url%%#*}"
    if [ ! -e "$path" ]; then
      echo "broken link: $url" >&2
      bad=1
      continue
    fi
    case "$url" in
      *\#L[0-9]*) ;;
      *\#*)
        headings "$path" | grep -Fx -- "${url##*#}" >/dev/null || {
          echo "no such heading: $url" >&2
          bad=1
        }
        continue
        ;;
      *) continue ;;
    esac
    line="${url##*#L}"
    anchors=$((anchors + 1))
    line="$(awk -v n="$line" 'NR == n' "$path")"
    if ! grep -qwF -- "$label" <<<"$line"; then
      echo "wrong anchor: $url does not name $label" >&2
      bad=1
    fi
  done < <(grep -oE '\[[^][]+\]\([^()]+\)' "$1")
  [ "$bad" -eq 0 ] || return 1
  echo "$anchors"
}

for page in README.md docs/ARCHITECTURE.md docs/BENCHMARKS.md; do
  anchors="$(check_links "$ROOT/$page" "$(dirname "$ROOT/$page")")" || die "$page has bad links"
  case "$page" in docs/BENCHMARKS.md) ;; *) [ "$anchors" -ge 30 ] || die "$page has only $anchors anchors" ;; esac
  echo "ok    $page: links and $anchors line anchors"
done

"$ROOT/scripts/summarize-bench.sh" >"$TMP/tables"
expected_rows="$(grep -cE '^\| `' "$TMP/tables")"
for page in README.md docs/BENCHMARKS.md; do
  while IFS= read -r row; do
    [ -z "$row" ] || grep -Fxq -- "$row" "$ROOT/$page" || die "$page does not contain: $row"
  done <"$TMP/tables"
  actual_rows="$(grep -cE '^\| `' "$ROOT/$page")"
  [ "$actual_rows" -eq "$expected_rows" ] ||
    die "$page has $actual_rows result table rows instead of $expected_rows"
  echo "ok    $page: tables equal the raw data ($actual_rows rows)"
done

# The link check itself must fail when a line moves.
awk '{ while (match($0, /#L[0-9]+/)) { printf "%s#L%d", substr($0, 1, RSTART - 1), substr($0, RSTART + 2, RLENGTH - 2) + 1; $0 = substr($0, RSTART + RLENGTH) } print }' \
  "$ROOT/README.md" >"$TMP/moved.md"
! check_links "$TMP/moved.md" "$ROOT" >/dev/null 2>&1 || die "the check accepts anchors that are off by one"
echo "ok    anchors that are off by one are rejected"
