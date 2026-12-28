#!/usr/bin/env bash
set -euo pipefail

# --- [INPUTS] ---------------------------------------------------------------------------

output=$1
shift
folder=$(cd "$(dirname "$0")" && pwd)
! command -v cygpath >/dev/null || folder=$(cygpath -m "${folder}")
work=$(mktemp -d)
trap 'rm -r -- "$work"' EXIT
compiler=${CXX:-clang++}
metal=("@${folder}/language.rsp")
placed=(-fPIC)
runtime=()
case ${OSTYPE} in
    msys* | cygwin*) placed=() ;;
    linux*)
        library=$("${compiler}" -print-file-name=libc++.a)
        support=$("${compiler}" -print-file-name=libc++abi.a)
        case ${library} in
            */*) runtime=(-nostdlib++ "-Wl,--exclude-libs,ALL" "${library}" "${support}") ;;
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
            *.ii) language=("${metal[@]}" -x c++-cpp-output) ;;
            *) language=(-std=c++2d) ;;
        esac
        "${launcher[@]}" "${compiler}" "${language[@]}" "${placed[@]}" "$@" -c "${source}" -o "${work}/output"
        ;;
    *)
        units=("${folder}"/{groups,kernel,rows}.cpp)
        objects=()
        flags=()
        for word in "$@"; do
            case ${word} in
                *.ii | *.cpp) units+=("${word}") ;;
                *.o | *.obj) objects+=("${word}") ;;
                *) flags+=("${word}") ;;
            esac
        done
        jobs=()
        for unit in "${!units[@]}"; do
            bash "$0" "${work}/${unit}.o" "${units[unit]}" "${flags[@]}" &
            jobs+=("$!")
        done
        for job in "${jobs[@]}"; do
            wait "${job}"
        done
        "${compiler}" -shared "${flags[@]}" "${objects[@]}" "${work}"/*.o "${runtime[@]}" -o "${work}/output"
        ;;
esac
mv -- "${work}/output" "${output}"
