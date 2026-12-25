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
"${compiler[@]}" -ffreestanding -fsyntax-only -Xclang -ast-dump=json "$work/stages.h" >"$work/declarations.json"

# --- [OUTPUT] ---------------------------------------------------------------------------

case $output in
*.apinotes) "${filter[@]}" -r -f "$folder/notes.jq" "$work/declarations.json" >"$output" ;;
*)
    "${filter[@]}" --arg digest "$(cat -- "${INTERFACE_DIGEST:-/dev/null}")" -f "$folder/listing.jq" "$work/declarations.json" >"$work/facts.json"
    jq -r '.. | objects | .measured // empty | tostring + ","' "$work/facts.json" >"$work/values.inc"
    "${compiler[@]}" "$folder/listing.c" -o "$work/listing"
    "$work/listing" | jq -s . | jq --slurpfile values /dev/stdin -f "$folder/measured.jq" "$work/facts.json" >"$output"
    ;;
esac
