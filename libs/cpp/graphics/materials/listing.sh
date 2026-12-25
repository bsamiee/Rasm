#!/usr/bin/env bash
set -euo pipefail

# --- [INPUTS] ---------------------------------------------------------------------------

output=$1
include=$2
shift 2
folder=$(cd "$(dirname "$0")" && pwd)
work=$(mktemp -d)
trap 'rm -r -- "$work"' EXIT
compiler=("${CC:-clang}" -x c -std=c2y -w "-I$include" "-I$work")
filter=(jq -L "$folder")

# --- [DECLARATIONS] ---------------------------------------------------------------------

for source in "$@"; do printf '#include "%s"\n' "$(realpath "$source")"; done >"$work/stages.h"
"${compiler[@]}" -nostdlibinc -fsyntax-only -Xclang -ast-dump=json "$work/stages.h" >"$work/declarations.json"
documents=()
for header in $("${compiler[@]}" -nostdlibinc -MM -MT stages "$work/stages.h"); do
    [[ $header == *.h && -f ${header%.h}.json ]] && documents+=("${header%.h}.json")
done
jq -c 'del(."$schema")' "${documents[@]:-/dev/null}" >"$work/documents.json"
facts() {
    "${filter[@]}" --slurpfile documents "$work/documents.json" --arg digest "$(cat -- "${INTERFACE_DIGEST:-/dev/null}")" --arg listing "$(cat -- "${LISTING_DIGEST:-/dev/null}")" -f "$folder/listing.jq" "$work/declarations.json" >"$work/facts.json"
    jq -r '.constants[]' "$work/facts.json" >"$work/presets.h"
}

# --- [OUTPUT] ---------------------------------------------------------------------------

case $output in
*.apinotes) "${filter[@]}" -r -f "$folder/notes.jq" "$work/declarations.json" >"$output" ;;
*.schema.json) "${filter[@]}" --slurpfile documents "$work/documents.json" -f "$folder/schema.jq" "$work/declarations.json" >"$output" ;;
*.h)
    facts
    printf '#pragma once\n\n' | cat - "$work/stages.h" "$work/presets.h" >"$output"
    ;;
*)
    facts
    jq -r '.. | objects | .measured // empty | "\(.),"' "$work/facts.json" >"$work/values.inc"
    "${compiler[@]}" "$folder/listing.c" -o "$work/listing"
    "$work/listing" | jq -f "$folder/measured.jq" "$work/facts.json" /dev/stdin >"$output"
    ;;
esac
