#!/usr/bin/env bash
set -euo pipefail

# --- [VALUES] ---------------------------------------------------------------------------

job=$1
unit=${2:-}
command -v clang++ >/dev/null || exec env --chdir="${PRJ_ROOT:-${PWD}}" flakenv exec -- bash "${BASH_SOURCE[0]}" "$@"
cd -- "${job}"
lower=(bash graphics/emulation/lower.sh)
flags=(-I. -O2)
[[ ${HOSTTYPE} != x86_64 ]] || flags+=(-march=x86-64-v3)

# --- [ENTRY_POINTS] ---------------------------------------------------------------------

case ${unit} in
    *.metal)
        "${lower[@]}" "${unit}.ii" "${unit}" -I.
        exec "${lower[@]}" "${unit}.o" "${unit}.ii" "${flags[@]}"
        ;;
    *.cpp) exec "${lower[@]}" "${unit%.cpp}.o" "${unit}" "${flags[@]}" -fexperimental-library ;;
esac
declare -A systems=([msys]=windows [cygwin]=windows)
host=${OSTYPE%%[-0-9]*}
own=$(awk -v host="${systems[${host}]:-${host}}" -F '[/_.]' '!/[/_](darwin|linux|windows)[.]cpp$/ || $(NF - 1) == host' units.txt)
mapfile -t units <<<"${own}"
threads=$(getconf _NPROCESSORS_ONLN)
printf '%s\0' "${units[@]}" | xargs -0 -n 1 -P "${threads}" bash build.sh .
objects=("${units[@]%.cpp}")
"${lower[@]}" surface.so "${objects[@]/%/.o}"
