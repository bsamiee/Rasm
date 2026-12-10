include "format";

# --- [OPERATIONS] -----------------------------------------------------------------------

def families:
    map(.actions_caches[] | {family: (.key | sub("(-[0-9a-f]{8,})+$"; "")), ref, kept: .})
    | group_by(.ref, .kept.version, .family) | map(sort_by(.kept.created_at) | last + {deleted: [.[:-1][].kept]});

def summary($ref; $now):
    map({cache: add("`\(.family)`", (.ref | select(. != $ref) | " on `\(.)`")), kept: .kept.size_in_bytes, idle: ($now - (.kept.last_accessed_at | epoch) | duration), deleted: (.deleted | length), freed: add(0, .deleted[].size_in_bytes)})
    | "### [CACHE_PRUNE]", "",
      (select(length > 0) | "Deleted \(add(.[].deleted)) superseded entries (\(add(.[].freed) | iec)) and kept the newest entry of \(length) families (\(add(.[].kept) | iec)):", "",
          (sort_by(-.kept) | map((.kept, .freed) |= iec) | table({kept: "-:", idle: "-:", deleted: "-:", freed: "-:"})))
      // "No cache entries exist.";
