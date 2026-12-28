include "flat";

def filled: if type == "object" and has("measured") then input | if type == "number" then . + 0 else . end elif type == "object" or type == "array" then .[] |= filled else . end;

def dense: .values |= with_entries(if .value | type == "object" then .value |= .counted[:.count * .lanes] else select(any(.value[]; . != 0)) end) | if .rows then .rows |= map_values(map(dense)) else . end
    | if .follows then .follows |= map_values(.field |= dense) else . end;

filled | del(.state) | .records[].presets[] |= dense | if .channels then flat else . end
