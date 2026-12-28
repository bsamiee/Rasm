#!/usr/bin/env bash
set -euo pipefail

# --- [INPUTS] ---------------------------------------------------------------------------

job=$1
unit=${2:-}
command -v clang++ >/dev/null || exec env --chdir="${PRJ_ROOT:-${PWD}}" flakenv exec -- bash "${BASH_SOURCE[0]}" "${job}"
cd -- "${job}"
lower=graphics/emulation/lower.sh
flags=(-I. -O2)
[[ ${HOSTTYPE} != x86_64 ]] || flags+=(-march=x86-64-v3)

# --- [OUTPUT] ---------------------------------------------------------------------------

case ${unit} in
    *.metal)
        bash "${lower}" "${unit}.ii" "${unit}" -I. -P
        bash "${lower}" "${unit}.o" "${unit}.ii" "${flags[@]}"
        exit
        ;;
    *.cpp)
        bash "${lower}" "${unit%.cpp}.o" "${unit}" "${flags[@]}" -fexperimental-library
        exit
        ;;
esac
case ${OSTYPE} in
    darwin*) others=linux ;;
    *) others=darwin ;;
esac
threads=$(getconf _NPROCESSORS_ONLN)
own=$(grep -vE "/(${others}|windows)[.]cpp$" units.txt)
mapfile -t units <<<"${own}"
printf '%s\0' "${units[@]}" | xargs -0 -n 1 -P "${threads}" bash build.sh .
objects=("${units[@]%.cpp}")
bash "${lower}" surface.so "${objects[@]/%/.o}"
