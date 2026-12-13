#!/usr/bin/env bash
shopt -s nullglob

# --- [COMPOSITION] ----------------------------------------------------------------------

[[ -n ${ZELLIJ_PANE_ID-} ]] && hash zellij-agent-resume 2>/dev/null && payload=$(</dev/stdin) && {
    transcript=${ jq -ers '
        select(length == 1) | .[]
        | select(.rootConversationId == null or .rootConversationId == (.conversationId | strings))
        | .transcriptPath | strings
    ' <<<"${payload}";} &&
        [[ ${transcript} =~ ^(/.*)/brain/([[:xdigit:]]{8}(-[[:xdigit:]]{4}){3}-[[:xdigit:]]{12})/ ]] &&
        cd -- "${BASH_REMATCH[1]}" && id=${BASH_REMATCH[2]} GLOBIGNORE="brain/${id}/*" &&
        depth=${ [[ ! -e conversation_summaries.db ]] || sqlite3 -noinit -ifexists conversation_summaries.db '.timeout 5000' \
            "SELECT nesting_depth FROM conversation_summaries WHERE conversation_id = '${id}'";} &&
        case ${depth} in
            0) : ;;
            '')
                rg --no-config -qF -- "\"${id}\"" brain/*/.system_generated/swarm/members.json /dev/null
                [[ $? == 1 ]]
                ;;
            *) false ;;
        esac
} 2>/dev/null && exec zellij-agent-resume agy <<<"${payload}"
printf '{}\n'
