#!/usr/bin/env bash
set -euo pipefail

job=$1
enter=()
! command -v flakenv >/dev/null || enter=(env --chdir="${PRJ_ROOT:-${PWD}}" flakenv exec --dev-shell default --)
processor=()
[[ ${HOSTTYPE} != x86_64 ]] || processor=(-march=x86-64-v3)

lower=("${enter[@]}" bash "${job}/graphics/emulation/lower.sh")

"${lower[@]}" "${job}/plate.o" "${job}/plate.ii" -O2 "${processor[@]}"
"${lower[@]}" "${job}/plate.so" "${job}/plate.o"
