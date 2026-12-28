#!/usr/bin/env bash
set -euo pipefail

# --- [INPUTS] ---------------------------------------------------------------------------

output=$1
shift
folder=$(cd "$(dirname "$0")" && pwd)
! command -v cygpath >/dev/null || folder=$(cygpath -m "${folder}")
work=$(mktemp -d)
trap 'rm -r -- "$work"' EXIT
compiler=("${CXX:-clang++}" "@${folder}/language.rsp")

# --- [OUTPUT] ---------------------------------------------------------------------------

case ${output} in
    *.ii)
        source=$1
        shift
        "${compiler[@]}" -x c++ "-isystem${folder}" "$@" -E "${source}" | awk -f "${folder}/kernels.awk" | sed -E -f "${folder}/lower.sed" >"${work}/output"
        ;;
    *)
        kind=(-fPIC -shared)
        runtime=()
        case ${OSTYPE} in
            msys* | cygwin*) kind=(-shared) ;;
            linux*)
                library=$("${compiler[0]}" -print-file-name=libc++.a)
                support=$("${compiler[0]}" -print-file-name=libc++abi.a)
                runtime=(-nostdlib++ "-Wl,--exclude-libs,ALL" "${library}" "${support}")
                ;;
        esac
        "${compiler[@]}" "${kind[@]}" "${folder}"/{groups,kernel,rows}.cpp -x c++-cpp-output "$@" -x none "${runtime[@]}" -o "${work}/output"
        ;;
esac
mv -- "${work}/output" "${output}"
