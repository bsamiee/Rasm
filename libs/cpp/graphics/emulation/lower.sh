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
case ${OSTYPE} in
    msys* | cygwin*) placed=() ;;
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
        runtime=()
        case ${OSTYPE} in
            linux*)
                library=$("${compiler}" -print-file-name=libc++.a)
                runtime=(-static-libgcc "-Wl,--exclude-libs,ALL")
                case ${library} in
                    */*) runtime+=(-nostdlib++ "${library}" "$("${compiler}" -print-file-name=libc++abi.a)") ;;
                    *) runtime+=(-static-libstdc++) ;;
                esac
                ;;
        esac
        shopt -s lastpipe
        objects=("${@##*/}")
        printf '%s\n' "${objects[@]}" | sed -nE 's/\.(o|obj)$//p' | sort -u | comm -23 <(printf '%s\n' groups kernel) - | mapfile -t missing
        sources=("${missing[@]/#/"${folder}"/}")
        support=("${missing[@]/#/"${work}"/}")
        case ${#missing[@]} in
            0) ;;
            *) (cd "${work}" && "${compiler}" -std=c++2d "${placed[@]}" "-I${folder}/../.." -O2 -c "${sources[@]/%/.cpp}") ;;
        esac
        "${compiler}" "${metal[@]}" "${placed[@]}" -shared "$@" "${support[@]/%/.o}" "${runtime[@]}" -o "${work}/output"
        ;;
esac
mv -- "${work}/output" "${output}"
