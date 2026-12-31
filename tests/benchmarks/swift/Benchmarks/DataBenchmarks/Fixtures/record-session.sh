#!/usr/bin/env bash
set -eu
shopt -s inherit_errexit

# --- [ENTRY_POINTS] ---------------------------------------------------------------------

script=${ realpath "${BASH_SOURCE[0]}";}
home=${ mktemp -d;}
trap '[[ ! -v COPROC_PID ]] || { kill "${server}" 2>/dev/null || :; wait "${server}" || :; }
    rm -rf -- "${home}"' EXIT
cd "${home}"
requests=${ jq -cn '[
    {id: 1, method: "initialize", params: {clientInfo: {name: "recorder", version: "1.0.0"}, capabilities: {experimentalApi: true}}},
    {method: "initialized"},
    (["model/list", "experimentalFeature/list", "collaborationMode/list", "skills/list", "config/read", "absent/method", "thread/start"]
        | to_entries[] | {id: (.key + 2), method: .value, params: {}})]';}

coproc { exec env -i PATH="${PATH}" HOME="${home}" CODEX_HOME="${home}" codex app-server; }
server=$!
writer=${COPROC[1]}
jq -c '{jsonrpc: "2.0"} + .[]' <<<"${requests}" >&"${writer}"
recording=${ jq -nr --argjson requests "${requests}" --arg folder "${home}" --arg host "${HOSTNAME}" '
    ($requests[] | select(.method == "thread/start").id) as $start |
    label $done | foreach inputs as $frame (
        [($requests[].id // empty), "thread/started"];
        . - [$frame.id, $frame.method, ("thread/started" | select($frame.id == $start and $frame.error))];
        ($frame | tojson | split($folder) | join("/home/recorder") | split(env.HOME) | join("/home/recorder")
            | split(env.USER) | join("recorder") | split($host) | join("host")),
        (select(length == 0) | break $done)
    )' <&"${COPROC[0]}";}
exec {writer}>&-
wait "${server}"
printf '%s\n' "${recording}" >"${script%/*}/session.jsonl"
