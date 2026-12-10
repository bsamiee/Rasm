#!/usr/bin/env bash

# --- [COMPOSITION] ----------------------------------------------------------------------

[[ -n ${ZELLIJ_PANE_ID} ]] && hash zellij-agent-resume 2>/dev/null && payload=$(</dev/stdin) && ! {
    transcript=${ jq -r .transcriptPath <<<"${payload}";} &&
        [[ ${transcript} =~ ^(.*)/brain/([[:xdigit:]-]{36})/ ]] &&
        cd "${BASH_REMATCH[1]}" && id=${BASH_REMATCH[2]} GLOBIGNORE="brain/${id}/*" &&
        case ${ sqlite3 -noinit -ifexists conversation_summaries.db '.timeout 5000' \
            "SELECT nesting_depth FROM conversation_summaries WHERE conversation_id = '${id}'";} in
            '') rg -q "\"${id}\"" brain/*/.system_generated/swarm/members.json ;;
            0) false ;;
        esac
} 2>/dev/null && exec zellij-agent-resume agy <<<"${payload}"
printf '{}\n'
