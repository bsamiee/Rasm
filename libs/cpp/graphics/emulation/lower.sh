#!/usr/bin/env bash
set -Eeuo pipefail
shopt -s extglob inherit_errexit

# --- [VALUES] ---------------------------------------------------------------------------

output=${1:?output}
shift
folder=$(cd "${0%/*}" && pwd)
placed=(-fPIC)
[[ ${OSTYPE} != @(msys|cygwin)* ]] || { folder=${ cygpath -m "${folder}";} && placed=(); }

work=$(mktemp -d)
trap 'rm -r -- "${work}"' EXIT

compiler=${SHADER_COMPILER:-clang++}
metal=("@${folder}/language.rsp")
host=(-std=c++2d -fexperimental-library)

# --- [ENTRY_POINTS] ---------------------------------------------------------------------

case ${output} in
    *.ii)
        "${compiler}" "${metal[@]}" -x c++ "-isystem${folder}" "${@:2}" -E "$1" | awk -f "${folder}/kernels.awk" | sed -E -f "${folder}/lower.sed" >"${work}/output"
        ;;
    *.@(o|obj))
        launcher=${ type -P sccache || :;}
        [[ $1 == *.ii ]] && language=("${metal[@]}") || language=("${host[@]}")
        ${launcher:+"${launcher}"} "${compiler}" "${language[@]}" "${placed[@]}" "${@:2}" -c "$1" -o "${work}/output"
        ;;
    *)
        objects=("${@##*/}")
        printf -v given '%s\n' "${objects[@]%.@(o|obj)}"
        mapfile -t support < <(grep -vxF -- "${given}" <<<$'groups\nkernel' || :)
        runtime=()
        [[ ${OSTYPE} != linux* ]] || {
            library=${ "${compiler}" -print-file-name=libc++.a;}
            runtime=(-static-libgcc '-Wl,--exclude-libs,ALL')
            [[ ${library} == */* ]] && runtime+=(-nostdlib++ "${library}" "${ "${compiler}" -print-file-name=libc++abi.a;}") || runtime+=(-static-libstdc++)
        }
        sources=("${support[@]/#/"${folder}"/}")
        ((${#support[@]} == 0)) || (cd "${work}" && "${compiler}" "${host[@]}" "${placed[@]}" "-I${folder}/../.." -O2 -c "${sources[@]/%/.cpp}")
        support=("${support[@]/#/"${work}"/}")
        "${compiler}" "${metal[@]}" "${placed[@]}" -shared "$@" "${support[@]/%/.o}" "${runtime[@]}" -o "${work}/output"
        ;;
esac
mv -- "${work}/output" "${output}"
