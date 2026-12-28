#!/usr/bin/env bash
set -euo pipefail

# --- [INPUTS] ---------------------------------------------------------------------------

case ${OSTYPE} in
    msys* | cygwin*) PATH=/usr/bin:${PATH} && math=() ;;
    *) math=(-lm) ;;
esac
resolved() { xargs -0 realpath -- | { cygpath -mf - 2>/dev/null || cat; }; }
output=$1
folder=$(dirname "$0" | tr '\n' '\0' | resolved)
include=${folder%/*/*/*}
work=$(mktemp -d)
trap 'rm -r -- "$work"' EXIT
IFS=';' read -ra roots <<<"$2"
IFS=';' read -ra own <<<"$3"
shift 3
cd -- "${include}"
printf '%s\0' "${own[@]}" | resolved >"${work}/own"
printf '%s\0' "${own[@]}" "${folder%/*}" "$@" | resolved >"${work}/packages"
cd -- "${OLDPWD}"
{ find "${roots[@]}" "${include}" -maxdepth 0 -print0 2>/dev/null || true; } | resolved >"${work}/roots"
mapfile -t own <"${work}/own"
mapfile -t packages <"${work}/packages"
mapfile -t roots <"${work}/roots"
compiler=(clang -x c -std=c2y -w -ferror-limit=0 "-Dstatic_assert(...)=" "${roots[@]/#/-I}")
finished() {
    { printf '%s:' "${output}" && sed 's/ /\\ /g; s/^/ /' "${work}"/{files,documents,callers} | tr -d '\n' && echo; } >"${LISTING_DEPFILE:-/dev/null}"
    { [[ -f ${output} ]] && cmp -s -- "$1" "${output}"; } || cat -- "$1" >"${output}"
    exit
}

within() { find "${packages[@]}" -type d \( -name host -o -exec test -e '{}/CMakeCache.txt' ';' \) -prune -o -type f -name "$1" -print; }

# --- [DECLARATIONS] ---------------------------------------------------------------------

declared() {
    within '*.h' | LC_ALL=C sort -u >"${work}/included"
    sed 's/.*/#include "&"/' "${work}/included" >"${work}/headers.h"
    "${compiler[@]}" -H -fsyntax-only -Xclang -ast-dump=json -Xclang -skip-function-bodies "${work}/headers.h" >"${work}/tree.json" 2>"${work}/reached" || {
        sed -E '/^\.+ /d' "${work}/reached" >&2
        return 1
    }
    sed -nE '/^\.+ /{s/^\.+ //; s|\\\\|/|g; s|\\|/|g; p;}' "${work}/reached" | LC_ALL=C sort -u >"${work}/files"
    tr '\n' '\0' <"${work}/files" | xargs -0 grep -nHoE '^(typedef (struct|enum).*)?\} ?\w+ ?;' /dev/null >"${work}/homes" || true
    jq -bc "-L${folder}" --rawfile included "${work}/included" --rawfile files "${work}/files" --rawfile homes "${work}/homes" 'include "declarations"; declarations($included; $files; $homes)' "${work}/tree.json" >"${work}/declarations.json"
}

declarations=${LISTING_DECLARATIONS:-${work}/declarations.json}
touch "${work}"/{files,documents,callers}
[[ -n ${LISTING_DECLARATIONS:-} ]] || declared
[[ ${output} != *declarations.json ]] || finished "${declarations}"

# --- [DOCUMENTS] ------------------------------------------------------------------------

jq -br '.included[] | "#include \"\(.)\""' "${declarations}" >"${work}/headers.h"
{ cat "${work}/packages" && jq -br "-L${folder}" --rawfile roots "${work}/roots" 'include "declarations"; .files[] | select(relative != .) | sub("/[^/]*$"; "")' "${declarations}"; } | LC_ALL=C sort -u >"${work}/folders"
mapfile -t folders <"${work}/folders"
find "${own[@]}" "${folders[@]}" -maxdepth 1 -name listing.jq | sed -n "\\|^${folder}/|d; s|^\\(.*\\)/[^/]*\$|-L\\1|p" >"${work}/extensions"
mapfile -t extensions <"${work}/extensions"
within '*.json' >"${work}/found"
find "${folders[@]}" -maxdepth 1 -type f -name '*.json' >>"${work}/found"
LC_ALL=C sort -u "${work}/found" >"${work}/documents"
mapfile -t documents <"${work}/documents"
jq -nc --stream "-L${folder}" 'include "declarations"; documents' "${documents[@]}" </dev/null >"${work}/stated.json" 2>/dev/null || {
    jq -nrR "-L${folder}" 'include "declarations"; unread' "${documents[@]}" >&2
    exit 1
}
find "${own[@]}" -type f -name '*.metal' -exec grep -lE '&\w+::\w+' {} + >"${work}/callers" || true
tr '\n' '\0' <"${work}/callers" | xargs -0 cat /dev/null | tr -s '[:space:]' ' ' | { grep -oE '[A-Z_]+\(\w+(, ?&\w+::\w+)+\)' || true; } >"${work}/calls"
grep -sHE '^(module | *exclude header )' /dev/null "${own[@]/%//module.modulemap}" >"${work}/modules" || true

# --- [OUTPUT] ---------------------------------------------------------------------------

measured() {
    jq -br --rawfile source "${folder}/measurements.c.in" '
        .state as $state | ($source | sub("@STATE@"; $state // "") | split("@MEASUREMENTS@")) as [$head, $tail] | $head, (.. | objects | .measured | strings), $tail
    ' "${work}/stated" | "${compiler[@]}" -include "${work}/headers.h" - -o "${work}/measurements" "${math[@]}"
    "${work}/measurements" | "${filter[@]}" --arg output measured "${work}/stated" - >"${work}/filled"
    mv -- "${work}/filled" "${work}/stated"
}

filter=(jq -brc "${extensions[@]}" "-L${folder}" -f "${folder}/outputs.jq")
"${filter[@]}" --slurpfile documents "${work}/stated.json" --rawfile packages "${work}/packages" --rawfile own "${work}/own" --rawfile roots "${work}/roots" --rawfile modules "${work}/modules" --rawfile calls "${work}/calls" \
    --arg output "${output##*.}" --arg interface "$(<"${INTERFACE_DIGEST:-/dev/null}")" --arg digest "$(<"${LISTING_DIGEST:-/dev/null}")" --arg exports "${LISTING_EXPORTS:-}" --arg imports "${LISTING_IMPORTS:-}" --arg protocols "${LISTING_PROTOCOLS:-}" "${declarations}" >"${work}/stated"
[[ ${output} == *.@(h|swift|cpp) ]] || measured
finished "${work}/stated"
