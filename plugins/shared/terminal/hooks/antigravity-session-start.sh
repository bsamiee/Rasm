#!/usr/bin/env -S -u BASH_ENV bash

# --- [ENTRY_POINTS] ---------------------------------------------------------------------

payload=$(</dev/stdin)
[[ -n ${ZELLIJ_PANE_ID-} ]] &&
    jq -e 'objects | (.conversationId | strings) as $id | .rootConversationId == $id' <<<"${payload}" >/dev/null 2>&1 &&
    exec zellij-agent-resume agy <<<"${payload}"
printf '{}\n'
