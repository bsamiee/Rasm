#!/usr/bin/env bash
set -euo pipefail

# --- [INPUTS] ---------------------------------------------------------------------------

output=$1
include=$2
shift 2
folder=$(cd "$(dirname "$0")" && pwd)
work=$(mktemp -d)
trap 'rm -r -- "$work"' EXIT
compiler=(clang -x c -std=c2y -Werror "-I${include}")
filter=(jq -L "${folder}")

# --- [DECLARATIONS] ---------------------------------------------------------------------

{
    realpath -- "$@"
    echo graphics/materials/program.h
    echo graphics/shading/surfaces/substances.h
} | sed 's/.*/#include "&"/' >"${work}/stages.h"
"${compiler[@]}" -nostdlibinc -H -fsyntax-only -Xclang -ast-dump=json "${work}/stages.h" >"${work}/declarations.json" 2>"${work}/headers" || {
    cat -- "${work}/headers" >&2
    exit 1
}
case ${output} in
    *.apinotes | *.swift)
        yq -o=json '.' "${include}/graphics/materials/MaterialsLayout.apinotes" >"${work}/notes.json"
        filter+=(--slurpfile notes "${work}/notes.json")
        ;;&
    *.apinotes)
        "${filter[@]}" -f "${folder}/notes.jq" "${work}/declarations.json" >"${work}/module.json"
        {
            echo ---
            yq -o=yaml -I 4 '... style = "" | (.Tags[], .Globals[]) style = "flow"' "${work}/module.json"
        } >"${work}/module.apinotes"
        mv -- "${work}/module.apinotes" "${output}"
        exit
        ;;
esac
{
    find "${include}/graphics/materials" -type d
    sed -nE 's|^\.+ (.*)/[^/]+\.h$|\1|p' "${work}/headers"
} | LC_ALL=C sort -u >"${work}/folders"
mapfile -t folders <"${work}/folders"
find "${folders[@]}" -maxdepth 1 -type f -name '*.json' -exec realpath -- {} + | LC_ALL=C sort -u >"${work}/documents"
mapfile -t documents <"${work}/documents"
inputs=("${work}/declarations.json" "${documents[@]}")

# --- [OUTPUT] ---------------------------------------------------------------------------

case ${output} in
    *.schema.json)
        "${filter[@]}" -f "${folder}/schema.jq" "${inputs[@]}" >"${output}"
        exit
        ;;
esac
"${filter[@]}" -c --arg digest "$(<"${INTERFACE_DIGEST:-/dev/null}")" --arg listing "$(<"${LISTING_DIGEST:-/dev/null}")" -f "${folder}/listing.jq" "${inputs[@]}" >"${work}/facts.json"
case ${output} in
    *.h)
        jq -r --rawfile stages "${work}/stages.h" '"#pragma once\n", $stages, .constants[]' "${work}/facts.json" >"${output}"
        exit
        ;;
    *.swift) render=(-r -f "${folder}/swift.jq") ;;
    *) render=(-c 'include "measured"; listed') ;;
esac
jq -r --rawfile source "${folder}/listing.c.in" '
    ($source | split("@MEASUREMENTS@")) as [$head, $tail] |
    .constants[], $head, (.. | objects | .measured // empty | "\(.),"), $tail
' "${work}/facts.json" | "${compiler[@]}" -include "${work}/stages.h" - -o "${work}/listing"
"${work}/listing" | "${filter[@]}" "${render[@]}" "${work}/facts.json" /dev/stdin >"${output}"
