#!/usr/bin/env bash
set -uo pipefail
here=$(cd "$(dirname "$0")" && pwd); root=$(cd "$here/../../../.." && pwd); out=$root/.artifacts/plates; mkdir -p "$out"
export here root out
one() {
    unit=$1; name=$(basename "$(dirname "$unit")")-$(basename "$unit" .metal); [[ $unit == *plate.cpp ]] && name=plate
    flags=(-std=c++26 -D__METAL_VERSION__=410 -fdeclspec -fno-exceptions -fno-rtti -fno-finite-loops -fno-strict-float-cast-overflow -fPIC -march=x86-64-v3 -O2 -ffp-contract=fast -fno-math-errno -ferror-limit=20 -w)
    inc=(-isystem "$root/tests/support/cpp/msl" -I"$root/libs/cpp" -I"$root/libs/swift/graphics/OpenPBR")
    clang++ -x c++ "${flags[@]}" "${inc[@]}" -include "$here/stages.h" -E "$unit" 2>"$out/$name.err" | sed -E -f "$root/tests/support/cpp/msl/lower.sed" >"$out/$name.ii" &&
        clang++ -x c++-cpp-output "${flags[@]}" -c "$out/$name.ii" -o "$out/$name.o" 2>>"$out/$name.err" && echo "ok $name ${SECONDS}s" || { echo "FAILED $name"; grep -E "error|note: in inst" "$out/$name.err" | head -12; }
}
export -f one
rm -f "$out"/*.o
printf '%s\n' "$here/plate.cpp" "$root"/libs/cpp/graphics/materials/*/stages.metal | xargs -P "$(nproc)" -I{} bash -c 'one {}'
for folder in "$root"/libs/cpp/graphics/materials/*/stages.metal; do
    bash "$root/libs/cpp/graphics/materials/listing.sh" "$out/$(basename "$(dirname "$folder")").json" "$root/libs/cpp" "$folder" 2>"$out/listing.err" || echo "UNLISTED $(basename "$(dirname "$folder")")"
done
clang++ -shared -Wl,-z,muldefs "$out"/*.o -o "$out/libplates.so" -pthread && ls -la "$out/libplates.so"
