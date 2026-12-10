#!/usr/bin/env bash
set -eo pipefail

# --- [COMPOSITION] ----------------------------------------------------------------------

plutil -convert json -o - "${SCRIPT_INPUT_FILE_1:?}" |
    jq '(."com.apple.security.cs.allow-jit", (select($ENV.DEPLOYMENT_POSTPROCESSING != "YES") | ."com.apple.security.get-task-allow")) = true' |
    plutil -convert xml1 -o "${SCRIPT_OUTPUT_FILE_0:?}" -
codesign --force --sign "${EXPANDED_CODE_SIGN_IDENTITY:?}" --prefix "${PRODUCT_BUNDLE_IDENTIFIER:?}." --options runtime --entitlements "${SCRIPT_OUTPUT_FILE_0}" "${SCRIPT_INPUT_FILE_0:?}"
jq --arg Label "${PRODUCT_BUNDLE_IDENTIFIER}.${SCRIPT_INPUT_FILE_0##*/}" --arg BundleProgram "${SCRIPT_INPUT_FILE_0#"${CODESIGNING_FOLDER_PATH:?}/"}" \
    --arg server "${PRODUCT_BUNDLE_IDENTIFIER##*.}" --arg team "${DEVELOPMENT_TEAM:?}" '{
        $Label, $BundleProgram, ProcessType: "Interactive", KeepAlive: true, ExitTimeOut: 30,
        Sockets: {Listeners: (.mcpServers[$server].url | capture("//(?<SockNodeName>[^/]+):(?<SockServiceName>[0-9]+)") | .SockServiceName |= tonumber)},
        SpawnConstraint: {"signing-identifier": $Label, "team-identifier": $team}
    }' "${SCRIPT_INPUT_FILE_2:?}" | plutil -convert xml1 -o "${SCRIPT_OUTPUT_FILE_1:?}" -
