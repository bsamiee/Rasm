#!/usr/bin/env bash
set -euo pipefail

# --- [ENTRY_POINTS] ---------------------------------------------------------------------

folder=$(dirname "$0")
recording=$(realpath "${folder}")/session.jsonl
home=$(mktemp -d)
host=$(hostname)
trap 'rm -rf "${home}"' EXIT
cd "${home}"
{
    jq -cn '{jsonrpc: "2.0"} + (
        {id: 1, method: "initialize", params: {clientInfo: {name: "recorder", version: "1.0.0"}, capabilities: {experimentalApi: true}}},
        {method: "initialized"},
        (["model/list", "experimentalFeature/list", "collaborationMode/list", "skills/list", "config/read", "absent/method", "thread/start"]
            | to_entries[] | {id: (.key + 2), method: .value, params: {}}))'
    sleep 12
} | env -i PATH="${PATH}" HOME="${home}" CODEX_HOME="${home}" codex app-server 2>/dev/null |
    sed -e "s|${home}|/home/recorder|g" -e "s|${HOME}|/home/recorder|g" -e "s|${USER}|recorder|g" -e "s|${host}|host|g" | jq -c . >"${recording}"
