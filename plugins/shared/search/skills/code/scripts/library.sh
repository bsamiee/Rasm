#!/usr/bin/env bash
set -euo pipefail
shopt -s extglob inherit_errexit

# --- [VALUES] ---------------------------------------------------------------------------

self=${ realpath "${BASH_SOURCE[0]}";}
question=${1:?usage: library.sh <question> <pkg:type/name[@version]|owner/repo[@version]> [<symbol>...]}
package=${2:?package or repository}
package=${package%@+([^@/])}
version=${2#"${package}"}
symbols=("${@:3}")
readonly self question package version symbols

# --- [OPERATIONS] -----------------------------------------------------------------------

Library.jq() { jq -L "${self%/*}" "include \"library\"; $1" "${@:2}"; }

Registry.release() {
    local listing default
    listing=${ Registry.read "${package}";}
    default=${ Library.jq stable.version -r <<<"${listing}";}
    printf '%s\n' "${listing}"
    Registry.read "${package}${version:-@${default}}"
}

Registry.read() { Library.jq endpoint -nr --args -- "$1" | curl --fail --silent --show-error --compressed --max-time 30 --config -; }

# --- [ENTRY_POINTS] ---------------------------------------------------------------------

library=${ case ${package} in
    pkg:*) Registry.release ;;
    *) ;;
esac | Library.jq library -n --arg package "${package}" --arg version "${version#@}";}
github=${ Library.jq request -n --argjson library "${library}" --args -- "${symbols[@]}" | "${self%/*}/github.sh" api graphql --input -;}
Library.jq commands --raw-output0 --argjson library "${library}" --arg question "${question}" --args -- "${symbols[@]}" <<<"${github}" |
    { parallel --null --keep-order --jobs 0 || (($? <= 100)); }
