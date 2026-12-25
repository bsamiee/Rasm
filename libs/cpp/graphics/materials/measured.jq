def filled: if type == "object" and has("measured") then input elif type == "object" or type == "array" then .[] |= filled else . end;

del(.constants)
| filled
| (.stages, .parts)[].presets[].values |= with_entries(select(any(.value[]; . != 0)))
| .channels[] |= (.derived |= . != 0 | if .source != .property and (.derived | not) then error("\(.name) is numbered \(.property) and lies at \(.source)") else del(.source) end)
