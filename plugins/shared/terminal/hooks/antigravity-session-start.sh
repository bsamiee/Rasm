#!/usr/bin/env bash
set -Eeuo pipefail
shopt -s nullglob
trap 'printf "defect: %s exited %s at %s:%s in %s\n" "${BASH_COMMAND}" "$?" "${BASH_SOURCE[0]}" "${LINENO}" "${FUNCNAME[*]-main}" >&2' ERR

# --- [COMPOSITION] ----------------------------------------------------------------------

[[ -n ${ZELLIJ_PANE_ID-} ]] && hash zellij-agent-resume 2>/dev/null && mapfile -d '' payload &&
    fields=${ jq -r '.conversationId // "", .transcriptPath // ""' <<<"${payload[*]}" 2>/dev/null || :;} && ! {
        [[ ${fields} =~ ^([[:xdigit:]-]{36})$'\n'(.*)/brain/ ]] &&
            id=${BASH_REMATCH[1]} app_data=${BASH_REMATCH[2]} &&
            case ${ sqlite3 -noheader -list -readonly "${app_data}/conversation_summaries.db" \
                "SELECT nesting_depth FROM conversation_summaries WHERE conversation_id = '${id}'" 2>/dev/null || :;} in
                '') [[ ! -f ${app_data}/brain/${id}/.system_generated/swarm/members.json ]] &&
                    rg -q -e "\"conversation_id\"\s*:\s*\"${id}\"" -- "${app_data}"/brain/*/.system_generated/swarm/members.json /dev/null 2>/dev/null ;;
                0) false ;;
            esac
    } && exec zellij-agent-resume agy <<<"${payload[*]}"
printf '{}\n'
