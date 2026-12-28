include "flat";

def filled: if type == "object" and has("measured") then input | if type == "number" then . + 0 else . end elif type == "object" or type == "array" then .[] |= filled else . end;

def dense: .values |= with_entries(select(any(.value[]; . != 0))) | if .rows then .rows |= map_values(map(dense)) else . end
    | if .follows then .follows |= map_values(.field |= (def grown: dense | if .on then .on |= (if type == "array" then map(grown) else grown end) else . end
        | if .with then .with |= (if type == "array" then map(grown) else grown end) else . end; grown)) else . end;

filled | del(.state) | .records[].presets[] |= dense | if .channels then flat else . end
