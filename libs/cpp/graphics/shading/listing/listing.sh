#!/usr/bin/env bash
set -euo pipefail

# --- [INPUTS] ---------------------------------------------------------------------------

math=(-lm)
[[ ${OSTYPE} != msys* ]] || { PATH=/usr/bin:${PATH} && math=(); }
resolved() { realpath -- "$@" | { cygpath -mf - 2>/dev/null || cat; }; }
output=$1
include=$(resolved "$2")
IFS=: read -ra own <<<"$3"
shift 3
folder=$(resolved "$(dirname "$0")")
work=$(mktemp -d)
trap 'rm -r -- "$work"' EXIT
compiler=(clang -x c -std=c2y -w -ferror-limit=0 "-Dstatic_assert(...)=" "-I${include}")
cd -- "${include}"
resolved "${own[@]}" >"${work}/own"
resolved "${own[@]}" "$@" >"${work}/packages"
cd -- "${OLDPWD}"
mapfile -t own <"${work}/own"
mapfile -t packages <"${work}/packages"

# --- [DECLARATIONS] ---------------------------------------------------------------------

find "${packages[@]}" -type f -name '*.h' ! -name presets.h | LC_ALL=C sort -u | sed 's/.*/#include "&"/' >"${work}/headers.h"
"${compiler[@]}" -H -fsyntax-only -Xclang -ast-dump=json -Xclang -skip-function-bodies "${work}/headers.h" >"${work}/declarations.json" 2>"${work}/reached" || {
    sed -E '/^\.+ /d' "${work}/reached" >&2
    exit 1
}
sed -nE 's/^\.+ //p' "${work}/reached" | tr '\134' / | LC_ALL=C sort -u >"${work}/files"
mapfile -t headers <"${work}/files"
{ printf '%s:' "${output}" && sed 's/^/ /' "${work}/files" | tr -d '\n' && echo; } >"${LISTING_DEPFILE:-/dev/null}"
{ find "${packages[@]}" -type d && sed -n 's|/[^/]*\.h$||p' "${work}/files"; } | LC_ALL=C sort -u >"${work}/folders"
mapfile -t folders <"${work}/folders"
find "${own[@]}" "${folders[@]}" -maxdepth 1 -name listing.jq | sed -n "\\|^${folder}/|d; s|^\\(.*\\)/[^/]*\$|-L\\1|p" >"${work}/extensions"
mapfile -t extensions <"${work}/extensions"
filter=(jq -brc "${extensions[@]}" "-L${folder}" -f "${folder}/outputs.jq")
find "${folders[@]}" -maxdepth 1 -type f -name '*.json' -exec jq -bc '{path: input_filename, content: .}' {} + >"${work}/documents.json"
{
    grep -nHoE '^(typedef (struct|enum).*)?\} \w+;$' /dev/null "${headers[@]}"
    find "${folders[@]}" -maxdepth 1 -type f -name '*.json' -exec grep -nHoE '^ {4}( {4})?"[^"]+"' {} +
} >"${work}/places" || true
grep -sHoE '^ *exclude header "[^"]+\.h"' "${own[@]/%//module.modulemap}" /dev/null | sed -E 's|module\.modulemap: *exclude header "(.*)"$|\1|' >"${work}/hidden" || true
find "${own[@]}" -type f -name '*.metal' -exec cat {} + | tr -s '[:space:]' ' ' | { grep -oE '[A-Z_]+\(\w+(, ?&\w+::\w+)+\)' || true; } >"${work}/calls"

# --- [OUTPUT] ---------------------------------------------------------------------------

case ${output} in
    *.h) kind=constants ;;
    *.swift) kind=swift ;;
    *.cpp) kind=limits ;;
    *) kind=facts ;;
esac
"${filter[@]}" --slurpfile documents "${work}/documents.json" --rawfile places "${work}/places" --rawfile packages "${work}/packages" --rawfile own "${work}/own" --rawfile hidden "${work}/hidden" --rawfile calls "${work}/calls" --rawfile headers "${work}/headers.h" \
    --arg output "${kind}" --arg interface "$(<"${INTERFACE_DIGEST:-/dev/null}")" --arg digest "$(<"${LISTING_DIGEST:-/dev/null}")" --arg exports "${LISTING_EXPORTS:-}" --arg imports "${LISTING_IMPORTS:-}" --arg protocols "${LISTING_PROTOCOLS:-}" --arg include "${include}/" "${work}/declarations.json" >"${work}/stated"
case ${kind} in
    facts)
        jq -br --rawfile source "${folder}/measurements.c.in" '
            .state as $state | ($source | sub("@STATE@"; $state // "") | split("@MEASUREMENTS@")) as [$head, $tail] | $head, (.. | objects | .measured | strings | "\(.),"), $tail
        ' "${work}/stated" | "${compiler[@]}" -include "${work}/headers.h" - -o "${work}/measurements" "${math[@]}"
        "${work}/measurements" | "${filter[@]}" --arg output measured "${work}/stated" - >"${output}"
        ;;
    *) cat -- "${work}/stated" >"${output}" ;;
esac
