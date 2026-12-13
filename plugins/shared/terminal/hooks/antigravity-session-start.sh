#!/usr/bin/env -S -u BASH_ENV bash
shopt -s extglob nullglob

# --- [COMPOSITION] ----------------------------------------------------------------------

[[ -n ${ZELLIJ_PANE_ID-} ]] && hash zellij-agent-resume 2>/dev/null && payload=$(</dev/stdin) && {
    conversation=${ jq -ers '
        select(length == 1) | .[0] | objects
        | select(.rootConversationId == null or .rootConversationId == .conversationId)
        | .conversationId as $id
        | .transcriptPath | strings | select(contains("\u0000") | not)
        | capture("^(?<directory>/.*/brain/(?<id>[[:xdigit:]]{8}(?:-[[:xdigit:]]{4}){3}-[[:xdigit:]]{12}))/"; "p")
        | select(.id == $id).directory
    ' <<<"${payload}";} &&
        app=${conversation%/brain/*} id=${conversation##*/} && [[ -d ${app} && -x ${app} ]] &&
        db=${app}/conversation_summaries.db &&
        depth=${ [[ ! -e ${db} ]] || sqlite3 -noinit -ifexists "${db}" '.timeout 5000' \
            "SELECT nesting_depth FROM conversation_summaries WHERE conversation_id = '${id}'";} &&
        case ${depth} in
            0) : ;;
            '')
                rg --no-config -qF -- "\"${id}\"" "${app}"/brain/!("${id}")/.system_generated/swarm/members.json /dev/null
                [[ $? == 1 ]]
                ;;
            *) false ;;
        esac
} 2>/dev/null && exec zellij-agent-resume agy <<<"${payload}"
printf '{}\n'
