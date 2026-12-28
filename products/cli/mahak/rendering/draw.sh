#!/usr/bin/env bash
set -euo pipefail

job=$1
enter=()
! command -v flakenv >/dev/null || enter=(env --chdir="${PRJ_ROOT:-${PWD}}" flakenv exec --dev-shell default --)
processor=()
[[ ${HOSTTYPE} != x86_64 ]] || processor=(-march=x86-64-v3)

exec "${enter[@]}" bash "${job}/graphics/emulation/lower.sh" "${job}/plate.so" "${job}/plate.ii" -O2 "${processor[@]}" -ffp-contract=fast -fno-math-errno -fno-exceptions -fno-rtti
