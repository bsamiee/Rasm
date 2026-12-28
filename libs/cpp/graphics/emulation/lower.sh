#!/usr/bin/env bash
set -euo pipefail

# --- [INPUTS] ---------------------------------------------------------------------------

output=$1
shift
folder=$(cd "$(dirname "$0")" && pwd)
! command -v cygpath >/dev/null || folder=$(cygpath -m "${folder}")
work=$(mktemp -d)
trap 'rm -r -- "$work"' EXIT
compiler=${SHADER_COMPILER:-clang++}
metal=("@${folder}/language.rsp")
placed=(-fPIC)
runtime=()
case ${OSTYPE} in
    msys* | cygwin*) placed=() ;;
    linux*)
        library=$("${compiler}" -print-file-name=libc++.a)
        support=$("${compiler}" -print-file-name=libc++abi.a)
        case ${library} in
            */*) runtime=(-nostdlib++ -static-libgcc "-Wl,--exclude-libs,ALL" "${library}" "${support}") ;;
            *) runtime=(-static-libstdc++ -static-libgcc "-Wl,--exclude-libs,ALL") ;;
        esac
        ;;
esac

# --- [OUTPUT] ---------------------------------------------------------------------------

case ${output} in
    *.ii)
        source=$1
        shift
        "${compiler}" "${metal[@]}" -x c++ "-isystem${folder}" "$@" -E "${source}" | awk -f "${folder}/kernels.awk" | sed -E -f "${folder}/lower.sed" >"${work}/output"
        ;;
    *.o | *.obj)
        source=$1
        shift
        launcher=()
        ! command -v sccache >/dev/null || launcher=(sccache)
        case ${source} in
            *.ii) language=("${metal[@]}") ;;
            *) language=(-std=c++2d) ;;
        esac
        "${launcher[@]}" "${compiler}" "${language[@]}" "${placed[@]}" "$@" -c "${source}" -o "${work}/output"
        ;;
    *)
        own=("${work}"/{groups,kernel}.o)
        case " $* " in
            *kernel.o*) own=() ;;
            *) (cd "${work}" && "${compiler}" -std=c++2d "${placed[@]}" "-I${folder}/../.." -O2 -c "${folder}"/{groups,kernel}.cpp) ;;
        esac
        "${compiler}" "${metal[@]}" "${placed[@]}" -shared "$@" "${own[@]}" "${runtime[@]}" -o "${work}/output"
        ;;
esac
mv -- "${work}/output" "${output}"
