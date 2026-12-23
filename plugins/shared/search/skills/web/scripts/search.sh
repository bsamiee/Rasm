#!/usr/bin/env bash
set -euo pipefail
shopt -s inherit_errexit lastpipe

# --- [VALUES] ---------------------------------------------------------------------------

self=${ realpath "${BASH_SOURCE[0]}";}
readonly self

# --- [OPERATIONS] -----------------------------------------------------------------------

Page.write() { printf '%s\n' "$2" >"${round[$1 - 1]}"; }

# --- [ENTRY_POINTS] ---------------------------------------------------------------------

: "${1:?usage: search.sh <question> [<angle>...] [<domain>...] | <section-url>}"
folder=${ mktemp -d;}
cd "${folder}"

jq -nr -L "${self%/*}" 'include "search"; config' --args -- "$@" |
    curl --parallel --silent --show-error --config - || compgen -G '*.json' >/dev/null
jq -n --raw-output0 -L "${self%/*}" 'include "search"; files' -- *.json | mapfile -t -d '' -C Page.write -c 2 round
rm -- *.json

printf '%s\n' "${round[-1]}"
((${#round[@]} > 1))
