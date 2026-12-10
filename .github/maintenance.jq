include "format";

# --- [OPERATIONS] -----------------------------------------------------------------------

def families:
    map(.actions_caches[] | {family: (.key | sub("(-[0-9a-f]{8,})+$"; "")), ref, kept: .})
    | group_by(.ref, .kept.version, .family) | map(sort_by(.kept.created_at) | last + {deleted: [.[:-1][].kept]});

def summary($ref; $now):
    "### [CACHE_PRUNE]", "",
    (select(length > 0) | "Deleted \(add(.[].deleted | length)) superseded entries (\(add(0, .[].deleted[].size_in_bytes) | iec)) and kept the newest entry of \(length) families (\(add(.[].kept.size_in_bytes) | iec)):", "",
        (sort_by(-.kept.size_in_bytes) | map({cache: add("`\(.family)`", (select(.ref != $ref) | " on `\(.ref)`")), kept: (.kept.size_in_bytes | iec), idle: ($now - (.kept.last_accessed_at | epoch) | duration), deleted: (.deleted | length), freed: (add(0, .deleted[].size_in_bytes) | iec)}) | table(first | del(.cache) | .[] = "-:")))
    // "No cache entries exist.";
