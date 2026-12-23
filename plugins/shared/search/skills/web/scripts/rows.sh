#!/usr/bin/env bash
set -euo pipefail
shopt -s inherit_errexit

# --- [VALUES] ---------------------------------------------------------------------------

self=${ realpath "${BASH_SOURCE[0]}";}
readonly self

# --- [ENTRY_POINTS] ---------------------------------------------------------------------

: "${2:?usage: rows.sh <rows and criteria> <field>[: <meaning>]... [+<row to fill>...] [-<row to leave out>...] [<run id>]}"
jq -nr -L "${self%/*}" 'include "rows"; run' --args -- "$@" |
    curl --silent --show-error --no-buffer --config - |
    jq -nRr -L "${self%/*}" 'include "rows"; table'
