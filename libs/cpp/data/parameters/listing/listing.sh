#!/usr/bin/env bash
set -Eeuo pipefail
shopt -s inherit_errexit lastpipe nullglob

# --- [OPERATIONS] -----------------------------------------------------------------------

resolved() { xargs -0 realpath -- | "${place[@]}"; }
within() { find -L "${packages[@]}" -type d -exec test -e '{}/CMakeCache.txt' ';' -prune -o -type f "${visible[@]}" -name "$1" -print; }
beside() { find -L "${own[@]}" "${folders[@]}" -maxdepth 1 -type f "${visible[@]}" -name "$1"; }

finished() {
    [[ -z ${LISTING_DEPFILE-} ]] || {
        {
            printf '%s\n' "${output}"
            printf '%s\n' "${inputs[@]}" | LC_ALL=C sort -u "${work}"/{files,folders,documents,callers,hooks,maps} -
        } | sed 's/[$]/$$/g; s/[ #]/\\&/g' | awk 'NR == 1 {printf "%s:", $0; next} NF {printf " %s", $0} END {print ""}' >"${LISTING_DEPFILE}"
    }
    case ${output} in
        /dev/stdout) cat -- "$1" ;;
        *)
            [[ -f ${output} ]] && cmp -s -- "$1" "${output}" && exit
            stage=${ mktemp "${output}.XXXXXXXX";}
            cat -- "$1" >"${stage}"
            mv -f -- "${stage}" "${output}"
            ;;
    esac
    exit
}

declared() {
    within '*.h' | LC_ALL=C sort -u >"${work}/included"
    sed 's/.*/#include "&"/' "${work}/included" >"${work}/headers.h"
    "${compiler[@]}" -H -fshow-skipped-includes -fsyntax-only -Xclang -ast-dump=json -Xclang -skip-function-bodies "${work}/headers.h" >"${work}/tree.json" 2>"${work}/reached" ||
        { sed -E '/^\.+ /d' "${work}/reached" >&2 && return 1; }
    sed -nE '/^\.+ /{s|\\\\|/|g; s|\\|/|g; p;}' "${work}/reached" | tr -d '\r' >"${work}/trace"
    cut -d' ' -f2- "${work}/trace" | LC_ALL=C sort -u >"${work}/names"
    tr '\n' '\0' <"${work}/names" | resolved >"${work}/files"
    "${jq}" -bc "-L${folder}" --rawfile roots "${work}/roots" --rawfile packages "${work}/packages" --rawfile included "${work}/included" --rawfile names "${work}/names" --rawfile files "${work}/files" \
        --rawfile trace "${work}/trace" 'include "declarations"; declarations' "${work}/tree.json" >"${work}/declarations.json"
}

measured() {
    "${jq}" -br "-L${folder}" --rawfile source "${folder}/measurements.c.in" 'include "declarations"; measurements' "${work}/stated" |
        "${compiler[@]}" -include "${work}/headers.h" "$@"
}

# --- [ENTRY_POINTS] ---------------------------------------------------------------------

# --- [INPUTS]

output=$1 work=${ mktemp -d;} stage='' jq=${LISTING_JQ:-jq} place=(cat) math=(-lm) visible=()
trap 'rm -rf -- "${work}" ${stage:+"${stage}"}' EXIT
case ${OSTYPE} in
    darwin*) visible=('!' -name '._*') ;;
    msys* | cygwin*) PATH=/usr/bin:${PATH} place=(cygpath -mf -) math=() ;;
esac

IFS=';' read -ra roots <<<"$2"
IFS=';' read -ra own <<<"$3"
shift 3
separator=${ printf '%q\n' "$@" -- | awk '!at && $0 == "--" {at = NR} END {print at}';}
lenders=("${@:1:separator-1}") flags=("${@:separator+1}")
script=${ printf '%s\0' "${BASH_SOURCE[0]}" | resolved;} folder=${script%/*} include=${folder%/*/*/*}
inputs=("${script}" "${folder}/declarations.jq")
cd -- "${include}"
printf '%s\0' "${own[@]}" | resolved | tee "${work}/own" | mapfile -t own
printf '%s\0' "${own[@]}" "${folder%/*}" "${lenders[@]}" | resolved | tee "${work}/packages" | mapfile -t packages
cd -- "${OLDPWD}"
{ find "${roots[@]}" -maxdepth 0 -print0 2>/dev/null || [[ $? == 1 ]]; } | resolved |
    awk -v base="${include}" '$0 != base && !seen[$0]++; END {print base}' | tee "${work}/roots" | mapfile -t roots
case ${OSTYPE} in
    darwin*)
        printf -v options '\n%q' "${flags[@]}" ''
        [[ ${LISTING_SWIFTPM-} != 1 || ${options} =~ $'\n'--?target(=|$'\n') ]] || {
            read -r arch _ <<<"${ARCHS-}"
            [[ -z ${arch} || ${options} == *$'\n-arch\n'* ]] || flags+=(-arch "${arch}")
            [[ -z ${MACOSX_DEPLOYMENT_TARGET-} || ${options} == *$'\n-mmacos'*'-version-min='* ]] || flags+=("-mmacosx-version-min=${MACOSX_DEPLOYMENT_TARGET}")
        }
        [[ ${options} == *$'\n-isysroot'* || ${options} == *$'\n--sysroot'* ]] || {
            sdk=${SDKROOT-}
            [[ ${sdk} == /* ]] || sdk=${ /usr/bin/xcrun --sdk macosx --show-sdk-path;}
            flags+=(-isysroot "${sdk}")
        }
        ;;
esac
compiler=("${LISTING_CLANG:-clang}" -x c -std=c2y -w -ferror-limit=0 "-Dstatic_assert(...)=" "${flags[@]}" "${roots[@]/#/-I}")
touch "${work}"/{files,folders,documents,callers,hooks,maps,calls}

# --- [DECLARATIONS]

declarations=${LISTING_DECLARATIONS:-${work}/declarations.json}
[[ -n ${LISTING_DECLARATIONS-} ]] || declared
case ${output} in
    *declarations.json) finished "${declarations}" ;;
esac
inputs+=("${folder}"/{outputs,listing,presets}.jq)
filter=("${jq}" -brc "-L${folder}" -f "${folder}/outputs.jq" --rawfile packages "${work}/packages" --rawfile own "${work}/own" --rawfile roots "${work}/roots")
case ${output} in
    *.cpp)
        "${filter[@]}" --arg output cpp "${declarations}" >"${work}/stated"
        finished "${work}/stated"
        ;;
esac

# --- [DOCUMENTS]

{ cat -- "${work}/packages" && "${jq}" -br '.files[] | sub("/[^/]*$"; "")' "${declarations}"; } |
    LC_ALL=C sort -u | tee "${work}/folders" | mapfile -t folders
beside listing.jq | awk -v generator="${folder}/listing.jq" '$0 != generator && !seen[$0]++' | mapfile -t hooks
((! ${#hooks[@]})) || {
    hooks=("${hooks[@]%/*}")
    find -L "${hooks[@]}" -maxdepth 1 -type f "${visible[@]}" -name '*.jq' -print >"${work}/hooks"
    awk '/\/(presets|declarations)\.jq$/ {print $0 " shadows a listing module" > "/dev/stderr"; exit 1}' "${work}/hooks"
    filter=("${filter[@]:0:2}" "${hooks[@]/#/-L}" "${filter[@]:2}")
}
{
    within '*.json'
    beside '*.json'
} | LC_ALL=C sort -u | tee "${work}/documents" | mapfile -t documents
"${jq}" -bnc --stream-errors "-L${folder}" 'include "declarations"; documents' "${documents[@]}" </dev/null >"${work}/stated.json"

# --- [OUTPUTS]

case ${output} in
    *.swift)
        {
            beside module.modulemap
            find -L "${roots[@]}" -maxdepth 1 -type f -name module.modulemap
        } | LC_ALL=C sort -u >"${work}/maps"
        "${jq}" -br '.files[]' "${declarations}" | LC_ALL=C sort -u "${work}/maps" - | mapfile -t sources
        inputs+=("${sources[@]}")
        "${jq}" -bcnR "-L${folder}" 'include "declarations"; sources' "${sources[@]}" >"${work}/sources"
        filter+=(--slurpfile sources "${work}/sources" --arg imports "${LISTING_IMPORTS-}" --arg protocols "${LISTING_PROTOCOLS-}" --arg package "${LISTING_PACKAGE_RECORDS-}" --arg extra "${LISTING_PACKAGE_ROOTS-}")
        ;;
    *.h) ;;
    *)
        find -L "${own[@]}" -type f "${visible[@]}" -name '*.metal' -print | LC_ALL=C sort -u >"${work}/callers"
        tr '\n' '\0' <"${work}/callers" | xargs -0 cat /dev/null | tr -s '[:space:]' ' ' | { grep -oE '[A-Z_]+\(\w+(, ?&\w+::\w+)+\)' || [[ $? == 1 ]]; } >"${work}/calls"
        ;;
esac
"${filter[@]}" --slurpfile documents "${work}/stated.json" --rawfile calls "${work}/calls" --arg output "${output##*.}" --arg exports "${LISTING_EXPORTS-}" \
    --arg interface "$(<"${INTERFACE_DIGEST:-/dev/null}")" --arg digest "$(<"${LISTING_DIGEST:-/dev/null}")" "${declarations}" >"${work}/stated"
[[ ${output} != *.h ]] || finished "${work}/stated"
[[ -z ${LISTING_DECLARATIONS-} ]] || "${jq}" -br '.included[] | "#include \"\(.)\""' "${declarations}" >"${work}/headers.h"
case ${output} in
    *.swift) measured -DLISTING_LAYOUT -fsyntax-only -Xclang -ast-dump=json -Xclang -ast-dump-filter=listing_measurements - >"${work}/values" ;;
    *)
        measured - -o "${work}/measurements" "${math[@]}"
        "${work}/measurements" >"${work}/values"
        ;;
esac
inputs+=("${folder}/measurements.c.in")
"${filter[@]}" --arg output "measured.${output##*.}" "${work}/stated" "${work}/values" >"${work}/filled"
finished "${work}/filled"
