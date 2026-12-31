#!/usr/bin/env bash
set -Eeuo pipefail
shopt -s inherit_errexit lastpipe nullglob

# --- [INPUTS] ---------------------------------------------------------------------------

output=$1 work=${ mktemp -d;} place=(cat) math=(-lm)
trap 'rm -rf -- "${work}"' EXIT
case ${OSTYPE} in
    msys* | cygwin*) PATH=/usr/bin:${PATH} place=(cygpath -mf -) math=() ;;
esac
resolved() { xargs -0 realpath -- | "${place[@]}"; }
within() { find "${packages[@]}" -type d -exec test -e '{}/CMakeCache.txt' ';' -prune -o -type f -name "$1" -print; }
beside() { find "${own[@]}" "${folders[@]}" -maxdepth 1 -type f -name "$1"; }

IFS=';' read -ra roots <<<"$2"
IFS=';' read -ra own <<<"$3"
shift 3
words=" ${*@Q} '--'" rest=${words#* \'--\'}
declare -a lenders flags
eval "lenders=(${words%% \'--\'*}) flags=(${rest% \'--\'})"
folder=${ printf '%s\0' "${BASH_SOURCE[0]%/*}" | resolved;} include=${folder%/*/*/*}
cd -- "${include}"
printf '%s\0' "${own[@]}" | resolved | tee "${work}/own" | mapfile -t own
printf '%s\0' "${own[@]}" "${folder%/*}" "${lenders[@]}" | resolved | tee "${work}/packages" | mapfile -t packages
cd -- "${OLDPWD}"
{ find "${roots[@]}" -maxdepth 0 -print0 2>/dev/null || [[ $? == 1 ]]; } | resolved |
    awk -v base="${include}" '$0 != base && !seen[$0]++; END {print base}' | tee "${work}/roots" | mapfile -t roots
[[ ${output} != *.swift ]] || flags+=(-target "arm64-apple-macos${MACOSX_DEPLOYMENT_TARGET:-27.0}" -isysroot "${SDKROOT:-${ xcrun --show-sdk-path;}}")
compiler=(clang -x c -std=c2y -w -ferror-limit=0 "-Dstatic_assert(...)=" "${flags[@]}" "${roots[@]/#/-I}")
touch "${work}"/{files,folders,documents,callers,hooks}

finished() {
    LC_ALL=C sort -u "${work}"/{files,folders,documents,callers,hooks} - <<<"${ printf '%s\n' "${folder}"/*;}" |
        sed 's/[$]/$$/g; s/[ #]/\\&/g' | awk -v target="${output}:" 'BEGIN {printf "%s", target} NF {printf " %s", $0} END {print ""}' >"${LISTING_DEPFILE:-/dev/null}"
    { [[ -f ${output} ]] && cmp -s -- "$1" "${output}"; } || cat -- "$1" >"${output}"
    exit
}

# --- [DECLARATIONS] ---------------------------------------------------------------------

declared() {
    within '*.h' | LC_ALL=C sort -u >"${work}/included"
    sed 's/.*/#include "&"/' "${work}/included" >"${work}/headers.h"
    "${compiler[@]}" -H -fsyntax-only -Xclang -ast-dump=json -Xclang -skip-function-bodies "${work}/headers.h" >"${work}/tree.json" 2>"${work}/reached" ||
        { sed -E '/^\.+ /d' "${work}/reached" >&2 && return 1; }
    sed -nE '/^\.+ /{s/^\.+ //; s|\\\\|/|g; s|\\|/|g; p;}' "${work}/reached" | LC_ALL=C sort -u >"${work}/names"
    tr '\n' '\0' <"${work}/names" | resolved >"${work}/files"
    jq -bc "-L${folder}" --rawfile roots "${work}/roots" --rawfile packages "${work}/packages" --rawfile included "${work}/included" --rawfile names "${work}/names" --rawfile files "${work}/files" \
        'include "declarations"; declarations($ARGS.named)' "${work}/tree.json" >"${work}/declarations.json"
}

declarations=${LISTING_DECLARATIONS:-${work}/declarations.json}
[[ -n ${LISTING_DECLARATIONS-} ]] || declared
[[ ${output} != *declarations.json ]] || finished "${declarations}"
filter=(jq -brc "-L${folder}" -f "${folder}/outputs.jq" --rawfile packages "${work}/packages" --rawfile own "${work}/own" --rawfile roots "${work}/roots")
[[ ${output} != *.cpp ]] || { "${filter[@]}" --arg output cpp "${declarations}" >"${work}/stated" && finished "${work}/stated"; }

# --- [DOCUMENTS] ------------------------------------------------------------------------

jq -br '.included[] | "#include \"\(.)\""' "${declarations}" >"${work}/headers.h"
{ cat -- "${work}/packages" && jq -br "-L${folder}" --rawfile roots "${work}/roots" 'include "declarations"; .files[] | select(relative != .) | sub("/[^/]*$"; "")' "${declarations}"; } |
    LC_ALL=C sort -u | tee "${work}/folders" | mapfile -t folders
beside listing.jq | { grep -vF -- "${folder}/" || [[ $? == 1 ]]; } | mapfile -t hooks
hooks=("${hooks[@]%/*}")
printf '%s\n' "${hooks[@]/%//*.jq}" >"${work}/hooks"
filter=("${filter[@]:0:2}" "${hooks[@]/#/-L}" "${filter[@]:2}")
{
    within '*.json'
    beside '*.json'
} | LC_ALL=C sort -u | tee "${work}/documents" | mapfile -t documents
jq -bnc --stream-errors "-L${folder}" 'include "declarations"; documents' "${documents[@]}" >"${work}/stated.json"
find "${own[@]}" -type f -name '*.metal' -print | LC_ALL=C sort -u >"${work}/callers"
tr '\n' '\0' <"${work}/callers" | xargs -0 cat /dev/null | tr -s '[:space:]' ' ' | { grep -oE '[A-Z_]+\(\w+(, ?&\w+::\w+)+\)' || [[ $? == 1 ]]; } >"${work}/calls"

# --- [OUTPUT] ---------------------------------------------------------------------------

measured() {
    jq -br --rawfile source "${folder}/measurements.c.in" '
        .state as $state | .projection as $layout | ($source | sub("@STATE@"; $state // "") | split("@MEASUREMENTS@")) as [$head, $tail]
        | $head, ([.. | .measured? | strings] | to_entries[] | .value as $number | if $layout then "listing_value_\(.key) = (__int128)(\($number))," else $number end), $tail
    ' "${work}/stated" | "${compiler[@]}" -include "${work}/headers.h" "$@"
}

case ${output} in
    *.swift)
        {
            beside module.modulemap
            jq -br "-L${folder}" --rawfile roots "${work}/roots" 'include "declarations"; .files[] | select(relative != .)' "${declarations}"
        } | LC_ALL=C sort -u | mapfile -t sources
        jq -bcnR 'reduce inputs as $line ({}; .[input_filename | gsub("\\\\"; "/")] += [$line])' "${sources[@]}" >"${work}/sources"
        filter+=(--slurpfile sources "${work}/sources" --arg imports "${LISTING_IMPORTS-}" --arg protocols "${LISTING_PROTOCOLS-}" --arg package "${LISTING_PACKAGE_RECORDS-}" --arg extra "${LISTING_PACKAGE_ROOTS-}")
        ;;
esac
"${filter[@]}" --slurpfile documents "${work}/stated.json" --rawfile calls "${work}/calls" --arg output "${output##*.}" --arg exports "${LISTING_EXPORTS-}" \
    --arg interface "$(<"${INTERFACE_DIGEST:-/dev/null}")" --arg digest "$(<"${LISTING_DIGEST:-/dev/null}")" "${declarations}" >"${work}/stated"
case ${output} in
    *.h) finished "${work}/stated" ;;
    *.swift) measured -DLISTING_LAYOUT -fsyntax-only -Xclang -ast-dump=json -Xclang -ast-dump-filter=listing_measurements - >"${work}/values" ;;
    *)
        measured - -o "${work}/measurements" "${math[@]}"
        "${work}/measurements" >"${work}/values"
        ;;
esac
"${filter[@]}" --arg output "measured.${output##*.}" "${work}/stated" "${work}/values" >"${work}/filled"
finished "${work}/filled"
