#!/usr/bin/env bash
set -euo pipefail

# --- [INPUTS] ---------------------------------------------------------------------------

output=$1
include=$(realpath -- "$2")
IFS=: read -ra own <<<"$3"
shift 3
folder=$(cd "$(dirname "$0")" && pwd)
work=$(mktemp -d)
trap 'rm -r -- "$work"' EXIT
compiler=(clang -x c -std=c2y -w "-Dstatic_assert(...)=" "-I${include}")
cd -- "${include}"
realpath -- "${own[@]}" >"${work}/own"
realpath -- "${own[@]}" "$@" >"${work}/packages"
cd -- "${OLDPWD}"
mapfile -t own <"${work}/own"
mapfile -t packages <"${work}/packages"

# --- [DECLARATIONS] ---------------------------------------------------------------------

{
    find "${packages[@]}" -type f -name '*.h' ! -name presets.h
    printf '%s\n' "${packages[@]}" | sed -n '/\.[a-z]*$/p'
} | LC_ALL=C sort -u | sed 's/.*/#include "&"/' >"${work}/headers.h"
"${compiler[@]}" -H -fsyntax-only -Xclang -ast-dump=json "${work}/headers.h" >"${work}/declarations.json" 2>"${work}/reached" || {
    sed -E '/^\.+ /d' "${work}/reached" >&2
    exit 1
}
{
    printf '%s:' "${output}"
    sed -nE 's|^\.+ (.*)$| \1|p' "${work}/reached" | tr -d '\n'
    echo
} >"${LISTING_DEPFILE:-/dev/null}"
{
    find "${packages[@]}" -type d
    sed -nE 's|^\.+ (.*)/[^/]+\.h$|\1|p' "${work}/reached"
} | LC_ALL=C sort -u >"${work}/folders"
mapfile -t folders <"${work}/folders"
find "${own[@]}" "${folders[@]}" -maxdepth 1 -name listing.jq -exec dirname {} \; | sed "\\|^${folder}\$|d" >"${work}/extensions"
mapfile -t extensions <"${work}/extensions"
filter=(jq -rc "${extensions[@]/#/-L}" "-L${folder}" -f "${folder}/outputs.jq")
find "${folders[@]}" -maxdepth 1 -type f -name '*.json' -exec jq -c '{path: input_filename, content: .}' {} + >"${work}/documents.json"
{
    grep -rnHoE --include='*.h' '^(typedef (struct|enum).*)?\} \w+;$' "${packages[@]}"
    find "${folders[@]}" -maxdepth 1 -type f -name '*.json' -exec grep -nHoE '^ {4}( {4})?"[^"]+"' {} +
} >"${work}/places" || true
find "${own[@]}" -type f -name '*.metal' -exec cat {} + | tr '\n' ' ' | tr -s ' ' | { grep -oE '[A-Z_]+\(\w+(, ?&\w+::\w+)+\)' || true; } >"${work}/calls"
facts=(--slurpfile documents "${work}/documents.json" --rawfile places "${work}/places" --rawfile packages "${work}/packages" --rawfile own "${work}/own" --rawfile calls "${work}/calls")

# --- [OUTPUT] ---------------------------------------------------------------------------

case ${output} in
    *.schema.json) kind=schema ;;
    *.h) kind=constants ;;
    *.swift) kind=swift ;;
    *) kind=facts ;;
esac
"${filter[@]}" "${facts[@]}" --arg output "${kind}" --arg interface "$(<"${INTERFACE_DIGEST:-/dev/null}")" --arg digest "$(<"${LISTING_DIGEST:-/dev/null}")" --arg exports "${LISTING_EXPORTS:-}" --arg modules "${LISTING_MODULES:-}" --arg package "${own[*]#"${include}"/}" "${work}/declarations.json" >"${work}/${kind}"
case ${kind} in
    schema | swift) cat -- "${work}/${kind}" >"${output}" ;;
    constants)
        find "${own[@]}" -type f -name '*.h' ! -name presets.h | LC_ALL=C sort | sed "s|^${include}/||; s|.*|#include \"&\"|" >"${work}/own.h"
        cat -- <(echo '#pragma once') "${work}/own.h" "${work}/constants" >"${output}"
        ;;
    *)
        jq -r --rawfile source "${folder}/measurements.c.in" '
            .state as $state | ($source | sub("@STATE@"; $state // "") | split("@MEASUREMENTS@")) as [$head, $tail] | $head, (.. | objects | .measured | strings | "\(.),"), $tail
        ' "${work}/facts" | "${compiler[@]}" -include "${work}/headers.h" - -o "${work}/measurements"
        "${work}/measurements" | "${filter[@]}" --arg output measured "${work}/facts" - >"${output}"
        ;;
esac
