def filled: if type == "object" and has("measured") then input elif type == "object" or type == "array" then .[] |= filled else . end;

def measured: del(.constants)
| filled
| ((.stages, .parts)[].parameters[] | select(.cases | length > 0)) |= ((.cases | map(.value)) as $values | . + {least: ($values | min), most: ($values | max)})
| (.stages, .parts)[].presets[].values |= with_entries(select(any(.value[]; . != 0)))
| .channels[] |= (.derived |= . != 0 | if .source != .property and (.derived | not) then error("\(.name) is numbered \(.property) and lies at \(.source)") else del(.source) end);

def listed: measured | (.stages, .parts)[].parameters[] |= (del(.lane, .components) | (.enumeration | values) |= .type);
