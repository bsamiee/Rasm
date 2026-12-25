#!/usr/bin/env bash
set -euo pipefail

# --- [INPUTS] ---------------------------------------------------------------------------

job=$1
sites=("${PWD}"/libs/python/blender/.venv/lib/python3.*/site-packages)
language=(-std=c++26 -fdeclspec -fno-exceptions -fno-rtti -fno-finite-loops -fno-strict-float-cast-overflow -fPIC -march=x86-64-v3 -O2 -ffp-contract=fast -fno-math-errno -w)

# --- [PLATE] ----------------------------------------------------------------------------

[[ ! -e ${job}/plate.cpp ]] || {
    clang++ -x c++ "${language[@]}" -D__METAL_VERSION__=410 -isystem "${job}/tests/support/cpp/msl" "-I${job}/libs/cpp" "-I${job}" -E -P "${job}/plate.cpp" |
        sed -E -f "${job}/tests/support/cpp/msl/lower.sed" >"${job}/plate.ii"
    cd "${job}"
    sccache clang++ -x c++-cpp-output "${language[@]}" -c plate.ii -o plate.o
    clang++ -shared -nostdlib++ plate.o -o plate.so -lm
}

# --- [SCENE] ----------------------------------------------------------------------------

exec "${BLENDER_BIN:?}" -b --factory-startup --python-exit-code 1 --python-expr "import site; site.addsitedir('${sites[0]}'); from rasm.mahak.scene import drawn; drawn('${job}')"
