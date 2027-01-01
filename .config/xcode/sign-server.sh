#!/usr/bin/env bash
set -eo pipefail

# --- [VALUES] ---------------------------------------------------------------------------

binary=${SCRIPT_INPUT_FILE_0:?}
bundle=${PRODUCT_BUNDLE_IDENTIFIER:?}
entitlements=${SCRIPT_OUTPUT_FILE_0:?}
agent=${SCRIPT_OUTPUT_FILE_1:?}
label=$(basename -- "${agent}" .plist)

# --- [ENTRY_POINTS] ---------------------------------------------------------------------

# --- [LAUNCH_AGENT]

jq -e --arg Label "${label}" --arg BundleProgram "${binary#"${CODESIGNING_FOLDER_PATH:?}/"}" \
    --arg server "${bundle##*.}" --arg team "${DEVELOPMENT_TEAM:?}" --argjson ExitTimeOut "${SERVER_EXIT_TIMEOUT:?}" '
    .mcpServers[$server].url
    | capture("\\Ahttps?://(?<host>\\[[[:xdigit:].:]+\\]|[^:/?#@\\[\\][:space:]]+):(?<port>[0-9]+)(?:[/?#]|\\z)")
    | (.port | tonumber | select(0 < . and . <= 65535)) as $port
    | {
        $Label, $BundleProgram, $ExitTimeOut, ProcessType: "Interactive", KeepAlive: true,
        Sockets: {Listeners: {SockNodeName: (.host | ltrimstr("[") | rtrimstr("]")), SockServiceName: $port}},
        SpawnConstraint: {"signing-identifier": $Label, "team-identifier": $team}
    }' "${SCRIPT_INPUT_FILE_2:?}" | plutil -convert xml1 -o "${agent}" -

# --- [ENTITLEMENTS]

plutil -replace 'com\.apple\.security\.cs\.allow-jit' -bool YES -o "${entitlements}" "${SCRIPT_INPUT_FILE_1:?}"
[[ ${DEPLOYMENT_POSTPROCESSING-} == YES ]] || plutil -replace 'com\.apple\.security\.get-task-allow' -bool YES "${entitlements}"

# --- [SIGNING]

exec codesign --force --sign "${EXPANDED_CODE_SIGN_IDENTITY:?}" --identifier "${label}" --options runtime --entitlements "${entitlements}" "${binary}"
