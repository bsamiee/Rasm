#!/usr/bin/env bash
set -uo pipefail
here=$(cd "$(dirname "$0")" && pwd)
root=$(cd "${here}/../../../.." && pwd)
out=${root}/.artifacts/plates
tree=${TREE:-${root}}
store=${HOME}/.local/share/plates/objects
compiler=$(clang++ --version)
mkdir -p "${out}" "${store}"
export here root out tree store compiler
one() {
    set -o pipefail
    unit=$1
    name=$(basename "$(dirname "${unit}")")-$(basename "${unit}" .metal)
    [[ ${unit} == "${here}"/* ]] && name=$(basename "${unit}" .cpp)
    [[ ${unit} == */values/* ]] && name=values-$(basename "${unit}" .cpp)
    flags=(-std=c++26 -D__METAL_VERSION__=410 -fdeclspec -fno-exceptions -fno-rtti -fno-finite-loops -fno-strict-float-cast-overflow -fPIC -march=x86-64-v3 -O2 -ffp-contract=fast -fno-math-errno -ferror-limit=20 -w)
    inc=(-isystem "${root}/tests/support/cpp/msl" -I"${tree}/libs/cpp" -I"${out}")
    clang++ -x c++ "${flags[@]}" "${inc[@]}" -include "${here}/stages.h" -E "${unit}" 2>"${out}/${name}.err" | sed -E -f "${root}/tests/support/cpp/msl/lower.sed" >"${out}/${name}.ii" &&
        object=${store}/$({ echo "${compiler}" "${flags[@]}"; sed '/^# [0-9]/d' "${out}/${name}.ii"; } | sha256sum | cut -d' ' -f1) &&
        { [[ -e ${object} ]] || { clang++ -x c++-cpp-output "${flags[@]}" -c "${out}/${name}.ii" -o "${object}.$$" 2>>"${out}/${name}.err" && mv "${object}.$$" "${object}"; }; } &&
        touch "${object}" && ln -f "${object}" "${out}/${name}.o" && echo "ok ${name} ${SECONDS}s" || {
            echo "FAILED ${name}"
            grep -E "error|note: in inst" "${out}/${name}.err" | head -12
        }
}
export -f one
[[ ! -e ${root}/jobs.json ]] || python3 "${here}/crops.py" "${root}" || exit 3
folders=("$@")
(($#)) || folders=("${tree}"/libs/cpp/graphics/materials/*/stages.metal)
(($#)) && folders=("${@/#/${tree}/libs/cpp/graphics/materials/}") && folders=("${folders[@]/%//stages.metal}")
rm -f "${out}"/*.{o,so,json,h}
shopt -s nullglob
values=("${VALUES:-${root}/values}"/*.cpp)
listed() { bash "${tree}/libs/cpp/graphics/materials/listing.sh" "$1" "${tree}/libs/cpp" "${@:2}" || echo "FAILED $(basename "$1")"; }
listed "${out}/channels.json" "${tree}/libs/cpp/graphics/materials/program.h" &
printf '%s\n' "${here}/plate.cpp" "${folders[@]}" | xargs -P "$(nproc)" -I{} bash -c 'one {}'
sound=()
for unit in "${folders[@]}"; do [[ ! -e ${out}/$(basename "$(dirname "${unit}")")-stages.o ]] || sound+=("${unit}"); done
listed "${out}/presets.h" "${sound[@]}"
wait
echo "stages and documents after ${SECONDS}s"
one "${here}/presets.cpp" | tee "${out}/presets.said"
refused=$(sed -nE 's/.*presets\.h:([0-9]+):[0-9]+: error.*/\1/p' "${out}/presets.said" | sort -u)
[[ -z ${refused} ]] || for line in ${refused}; do echo "REFUSED PRESET $(sed -n "${line}p" "${out}/presets.h" | cut -d' ' -f3)"; done
[[ -z ${refused} ]] || sed -i "$(sed 's/$/d;/' <<<"${refused}" | tr -d '\n')" "${out}/presets.h"
printf '%s\n' ${refused:+"${here}/presets.cpp"} "${values[@]}" | xargs -r -P "$(nproc)" -I{} bash -c 'one {}'
echo "presets after ${SECONDS}s"
find "${store}" -type f -mtime +7 -delete
clang++ -shared -nostdlib++ -Wl,-z,defs,-z,muldefs "${out}"/*.o -o "${out}/libplates.so" -lm
