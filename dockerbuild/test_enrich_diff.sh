#!/usr/bin/env bash
# Runs enrich_diff_markdown from kbuild2 on a config diff and prints the result.
# Usage: test_enrich_diff.sh [diff_file]   (in the container: make test-enrich DIFF=/release/...)
set -euo pipefail

diff_file="${1:-$(ls -t /release/config_changes-*.diff 2>/dev/null | head -n1)}"
[[ -n "$diff_file" && -f "$diff_file" ]] || { echo "No diff file given or found" >&2; exit 1; }

# kbuild2 only runs main when executed, so sourcing just loads its functions.
kbuild="/usr/local/bin/kbuild2"
[[ -f "$kbuild" ]] || kbuild="$(dirname "$0")/kbuild2.sh"
# shellcheck source=kbuild2.sh
source "$kbuild"

echo "Enriching $diff_file ..." >&2
enrich_diff_markdown "$diff_file"
