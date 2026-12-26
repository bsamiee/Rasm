#!/usr/bin/env bash
set -euo pipefail

# --- [INPUTS] ---------------------------------------------------------------------------

output=$1
include=$2
shift 2
folder=$(cd "$(dirname "$0")" && pwd)
work=$(mktemp -d)
trap 'rm -r -- "$work"' EXIT
compiler=(clang -x c -std=c2y -w "-I${include}" "-I${work}")
filter=(jq -L "${folder}")

# --- [DECLARATIONS] ---------------------------------------------------------------------

{
    realpath -- "$@"
    echo graphics/shading/substances.h
} | sed 's/.*/#include "&"/' >"${work}/stages.h"
"${compiler[@]}" -nostdlibinc -H -fsyntax-only -Xclang -ast-dump=json "${work}/stages.h" >"${work}/declarations.json" 2>"${work}/headers" || {
    cat -- "${work}/headers" >&2
    exit 1
}
sed -nE 's|^\.+ (.*)/[^/]+\.h$|\1|p' "${work}/headers" | LC_ALL=C sort -u >"${work}/folders"
mapfile -t folders <"${work}/folders"
find "${folders[@]}" -maxdepth 1 -type f -name '*.json' -exec realpath -- {} + | LC_ALL=C sort -u >"${work}/documents"
mapfile -t documents <"${work}/documents"
jq -c 'del(."$schema")' "${documents[@]:-/dev/null}" >"${work}/documents.json"
digest=$(cat -- "${INTERFACE_DIGEST:-/dev/null}")
listing=$(cat -- "${LISTING_DIGEST:-/dev/null}")
facts() {
    "${filter[@]}" --slurpfile documents "${work}/documents.json" --arg digest "${digest}" --arg listing "${listing}" -f "${folder}/listing.jq" "${work}/declarations.json" >"${work}/facts.json"
    jq -r --rawfile stages "${work}/stages.h" '"#pragma once\n", $stages, .constants[]' "${work}/facts.json" >"${work}/presets.h"
}

# --- [OUTPUT] ---------------------------------------------------------------------------

case ${output} in
    *.apinotes) "${filter[@]}" -r -f "${folder}/notes.jq" "${work}/declarations.json" >"${output}" ;;
    *.schema.json) "${filter[@]}" --slurpfile documents "${work}/documents.json" -f "${folder}/schema.jq" "${work}/declarations.json" >"${output}" ;;
    *.h)
        facts
        cat -- "${work}/presets.h" >"${output}"
        ;;
    *)
        facts
        jq -r '.. | objects | .measured // empty | "\(.),"' "${work}/facts.json" >"${work}/values.inc"
        "${compiler[@]}" "${folder}/listing.c" -o "${work}/listing"
        "${work}/listing" | jq -f "${folder}/measured.jq" "${work}/facts.json" /dev/stdin >"${work}/listing.json"
        case ${output} in
            *.swift) "${filter[@]}" -r -f "${folder}/swift.jq" "${work}/listing.json" >"${output}" ;;
            *) cat -- "${work}/listing.json" >"${output}" ;;
        esac
        ;;
esac
