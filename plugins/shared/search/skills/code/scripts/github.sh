#!/usr/bin/env bash
set -euo pipefail
shopt -s inherit_errexit

# --- [ENTRY_POINTS] ---------------------------------------------------------------------

GH_TOKEN=${ gh-token generate --token-only --app-id "${GITHUB_APP_ID:?}" --installation-id "${GITHUB_APP_INSTALLATION_ID:?}" \
    --key <(printf '%s' "${GITHUB_APP_PRIVATE_KEY:?}");}
export GH_TOKEN
exec gh "$@"
