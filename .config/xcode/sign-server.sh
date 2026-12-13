#!/usr/bin/env bash
set -eo pipefail

# --- [COMPOSITION] ----------------------------------------------------------------------

binary=${SCRIPT_INPUT_FILE_0:?}
bundle=${PRODUCT_BUNDLE_IDENTIFIER:?}
label=${bundle}.${binary##*/}
entitlements=${SCRIPT_OUTPUT_FILE_0:?}
jq -e --arg Label "${label}" --arg BundleProgram "${binary#"${CODESIGNING_FOLDER_PATH:?}/"}" \
    --arg server "${bundle##*.}" --arg team "${DEVELOPMENT_TEAM:?}" '
    .mcpServers[$server].url
    | capture("\\Ahttps?://(?<host>\\[[[:xdigit:].:]+\\]|[^:/?#@\\[\\][:space:]]+):(?<port>[0-9]+)(?:[/?#]|\\z)")
    | (.port | tonumber | select(0 < . and . <= 65535)) as $port
    | {
        $Label, $BundleProgram, ProcessType: "Interactive", KeepAlive: true, ExitTimeOut: 30,
        Sockets: {Listeners: {SockNodeName: (.host | ltrimstr("[") | rtrimstr("]")), SockServiceName: $port}},
        SpawnConstraint: {"signing-identifier": $Label, "team-identifier": $team}
    }' "${SCRIPT_INPUT_FILE_2:?}" | plutil -convert xml1 -o "${SCRIPT_OUTPUT_FILE_1:?}" -
plutil -replace 'com\.apple\.security\.cs\.allow-jit' -bool YES -o "${entitlements}" "${SCRIPT_INPUT_FILE_1:?}"
if [[ ${DEPLOYMENT_POSTPROCESSING-} != YES ]]; then
    plutil -replace 'com\.apple\.security\.get-task-allow' -bool YES "${entitlements}"
fi
exec codesign --force --sign "${EXPANDED_CODE_SIGN_IDENTITY:?}" --identifier "${label}" --options runtime --entitlements "${entitlements}" "${binary}"
