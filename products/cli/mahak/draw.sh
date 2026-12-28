#!/usr/bin/env bash
set -euo pipefail

job=$1
site=$(python3 -c 'import msgspec, pathlib; print(pathlib.Path(msgspec.__file__).parents[1])')
enter=()
command -v clang++ >/dev/null || enter=(flakenv exec --)
language=(-std=c++26 -fdeclspec -fno-exceptions -fno-rtti -fno-finite-loops -fno-strict-float-cast-overflow -fPIC -march=x86-64-v3 -O2 -ffp-contract=fast -fno-math-errno -w)

[[ ! -e ${job}/plate.cpp ]] || {
    "${enter[@]}" clang++ -x c++ "${language[@]}" -D__METAL_VERSION__=410 -isystem "${job}/tests/support/cpp/msl" "-I${job}/libs/cpp" "-I${job}" -E -P "${job}/plate.cpp" |
        sed -E -f "${job}/tests/support/cpp/msl/lower.sed" >"${job}/plate.ii"
    "${enter[@]}" sccache clang++ -x c++-cpp-output "${language[@]}" -c "${job}/plate.ii" -o "${job}/plate.o"
    "${enter[@]}" clang++ -shared -nostdlib++ "${job}/plate.o" -o "${job}/plate.so" -lm
}

exec "${BLENDER_BIN:?}" -b --factory-startup --python-exit-code 1 --python-expr 'import site, sys; site.addsitedir(sys.argv[-2]); sys.path.insert(0, sys.argv[-1] + "/python"); from rasm.mahak.scene import drawn; drawn(sys.argv[-1])' -- "${site}" "${job}"
