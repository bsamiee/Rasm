#!/usr/bin/env bash
set -uo pipefail
here=$(cd "$(dirname "$0")" && pwd); root=$(cd "$here/../../../.." && pwd); out=$root/.artifacts/plates; tree=${TREE:-$root}; mkdir -p "$out"
export here root out tree
one() {
    unit=$1; name=$(basename "$(dirname "$unit")")-$(basename "$unit" .metal); [[ $unit == *plate.cpp ]] && name=plate; [[ $unit == */values/* ]] && name=values-$(basename "$unit" .cpp)
    flags=(-std=c++26 -D__METAL_VERSION__=410 -fdeclspec -fno-exceptions -fno-rtti -fno-finite-loops -fno-strict-float-cast-overflow -fPIC -march=x86-64-v3 -O2 -ffp-contract=fast -fno-math-errno -ferror-limit=20 -w)
    inc=(-isystem "$root/tests/support/cpp/msl" -I"$tree/libs/cpp")
    clang++ -x c++ "${flags[@]}" "${inc[@]}" -include "$here/stages.h" -E "$unit" 2>"$out/$name.err" | sed -E -f "$root/tests/support/cpp/msl/lower.sed" >"$out/$name.ii" &&
        clang++ -x c++-cpp-output "${flags[@]}" -c "$out/$name.ii" -o "$out/$name.o" 2>>"$out/$name.err" && echo "ok $name ${SECONDS}s" || { echo "FAILED $name"; grep -E "error|note: in inst" "$out/$name.err" | head -12; }
}
export -f one
[[ ! -e $root/jobs.json ]] || python3 "$here/crops.py" "$root" || exit 3
folders=("$@"); (($#)) || folders=("$tree"/libs/cpp/graphics/materials/*/stages.metal)
(($#)) && folders=("${@/#/$tree/libs/cpp/graphics/materials/}") && folders=("${folders[@]/%//stages.metal}")
rm -f "$out"/*.{o,so,json}
shopt -s nullglob; values=("$root"/values/*.cpp)
printf '%s\n' "$here/plate.cpp" "${folders[@]}" "${values[@]}" | xargs -P "$(nproc)" -I{} bash -c 'one {}'
echo "stages after ${SECONDS}s"
bash "$tree/libs/cpp/graphics/materials/listing.sh" "$out/channels.json" "$tree/libs/cpp" "$tree/libs/cpp/graphics/materials/program.h" || exit 1
echo "channels after ${SECONDS}s"
clang++ -shared -nostdlib++ -Wl,-z,defs,-z,muldefs "$out"/*.o -o "$out/libplates.so" -lm
