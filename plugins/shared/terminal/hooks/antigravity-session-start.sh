#!/usr/bin/env bash
set -euo pipefail

# --- [OPERATIONS] -----------------------------------------------------------------------

skip() {
    printf '{}\n'
    exit 0
}

# --- [COMPOSITION] ----------------------------------------------------------------------

resume_bin=$(command -v zellij-agent-resume 2>/dev/null || true)
[[ -n ${ZELLIJ_PANE_ID-} && -n ${resume_bin} && -x ${resume_bin} ]] || skip
payload=$(cat)

conv_id=""
transcript=""
{
    IFS= read -r conv_id || true
    IFS= read -r transcript || true
} < <(printf '%s' "${payload}" | jq -r '(.conversationId // ""), (.transcriptPath // "")' 2>/dev/null || true)

if [[ -n ${conv_id} && ${transcript} == */brain/* ]]; then
    app_data="${transcript%/brain/*}"
    db="${app_data}/conversation_summaries.db"
    depth=""
    if [[ -f ${db} ]] && command -v sqlite3 >/dev/null 2>&1; then
        depth=$(sqlite3 -batch -noheader -list -readonly "${db}" \
            "SELECT COALESCE(nesting_depth, 0) FROM conversation_summaries WHERE conversation_id = '${conv_id//\'/\'\'}' LIMIT 1;" 2>/dev/null || true)
        [[ -z ${depth} || ${depth} == "0" ]] || skip
    fi
    if [[ -z ${depth} && -d "${app_data}/brain" && ! -f "${app_data}/brain/${conv_id}/.system_generated/swarm/members.json" ]]; then
        conv_lit="${conv_id//\\E/\\E\\\\E\\Q}"
        rg -q --hidden --no-ignore --max-depth 7 --pcre2 \
            --glob '!{steps,logs,messages,scratch,browser_recordings,tasks,.user_uploaded}' --glob 'members.json' \
            -e "\"conversation_id\"\s*:\s*\"\Q${conv_lit}\E\"" "${app_data}/brain" 2>/dev/null && skip
    fi
fi

printf '%s' "${payload}" | "${resume_bin}" agy
