#!/usr/bin/env bash
set -Eeuo pipefail
shopt -s array_expand_once extglob inherit_errexit lastpipe nullglob varredir_close
trap 'printf "defect: %s exited %s at %s:%s in %s\n" "${BASH_COMMAND}" "$?" "${BASH_SOURCE[0]}" "${LINENO}" "${FUNCNAME[*]-main}" >&2' ERR

# --- [COMPOSITION] ----------------------------------------------------------------------

[[ -n ${ZELLIJ_PANE_ID-} ]] && hash zellij-agent-resume 2>/dev/null && mapfile -d '' payload &&
    hook=${ jq -r '.conversationId // "", .transcriptPath // ""' <<<"${payload[*]}";} && ! {
        [[ ${hook} =~ ^([[:xdigit:]-]{36})$'\n'(.*)/brain/ ]] &&
            id=${BASH_REMATCH[1]} app=${BASH_REMATCH[2]} db=${app}/conversation_summaries.db &&
            case ${ [[ -f ${db} ]] && hash sqlite3 2>/dev/null && sqlite3 -batch -noheader -list -readonly "${db}" \
                "SELECT nesting_depth FROM conversation_summaries WHERE conversation_id = '${id}'";} in
                '') [[ ! -f ${app}/brain/${id}/.system_generated/swarm/members.json ]] &&
                    swarm=("${app}"/brain/*/.system_generated/swarm/members.json) && ((${#swarm[@]})) &&
                    rg -q -e "\"conversation_id\"\s*:\s*\"${id}\"" -- "${swarm[@]}" ;;
                0) false ;;
                *) ;;
            esac
    } && {
        zellij-agent-resume agy <<<"${payload[*]}"
        exit
    }
printf '{}\n'
