include "format";

# --- [OPERATIONS] -----------------------------------------------------------------------

def families:
    def family: .key | sub("(-[0-9a-f]{8,})+$"; "");
    [.[].actions_caches[]] | group_by([.ref, .version, family]) | map(sort_by(.created_at) | {family: (last | family), ref: last.ref, kept: last, deleted: .[:-1]});

def summary:
    "### [CACHE_PRUNE]", "",
    if . == [] then "No cache entries exist."
    else "Deleted \([.[].deleted[]] | length) superseded entries (\([.[].deleted[].size_in_bytes] | add // 0 | iec)) and kept the newest entry of \(length) families (\([.[].kept.size_in_bytes] | add // 0 | iec)):", "",
        (sort_by(-.kept.size_in_bytes)
            | map({cache: "`\(.family)`\(if .ref != $ENV.GITHUB_REF then " on `\(.ref)`" else "" end)", kept: (.kept.size_in_bytes | iec), idle: (now - (.kept.last_accessed_at | epoch) | duration), deleted: (.deleted | length), freed: ([.deleted[].size_in_bytes] | add // 0 | iec)})
            | table({kept: "-:", idle: "-:", deleted: "-:", freed: "-:"})) end;
