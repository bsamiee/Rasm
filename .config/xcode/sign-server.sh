#!/usr/bin/env bash
set -euo pipefail

# --- [OPERATIONS] -----------------------------------------------------------------------

label="${PRODUCT_BUNDLE_IDENTIFIER:?}.server"
url="$(plutil -extract "mcpServers.${PRODUCT_BUNDLE_IDENTIFIER##*.}.url" raw -o - "${SCRIPT_INPUT_FILE_2:?}")"
authority="${url#*//}"
authority="${authority%%/*}"
output_entitlements="${SCRIPT_OUTPUT_FILE_0:?}"
output_plist="${SCRIPT_OUTPUT_FILE_1:?}"
plutil -convert xml1 -o "${output_entitlements}" "${SCRIPT_INPUT_FILE_1:?}"
plutil -insert 'com\.apple\.security\.cs\.allow-jit' -bool YES "${output_entitlements}"
if [[ ${DEPLOYMENT_POSTPROCESSING:-} != "YES" ]]; then
    plutil -insert 'com\.apple\.security\.get-task-allow' -bool YES "${output_entitlements}"
fi
codesign --force --sign "${EXPANDED_CODE_SIGN_IDENTITY:?}" --identifier "${label}" --options runtime --entitlements "${output_entitlements}" "${SCRIPT_INPUT_FILE_0:?}"
mkdir -p "${output_plist%/*}"
printf '{"Label":"%s","ProcessType":"Interactive","KeepAlive":true,"ExitTimeOut":30,"Sockets":{"Listeners":{"SockNodeName":"%s","SockServiceName":%s}},"BundleProgram":"Contents/Helpers/server","SpawnConstraint":{"signing-identifier":"%s","team-identifier":"%s"}}' \
    "${label}" "${authority%:*}" "${authority##*:}" "${label}" "${DEVELOPMENT_TEAM:?}" | plutil -convert xml1 -o "${output_plist}" -
