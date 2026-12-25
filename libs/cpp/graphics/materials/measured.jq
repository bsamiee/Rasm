[paths(type == "object" and has("measured"))] as $places
| reduce range($places | length) as $index (.; setpath($places[$index]; $values[$index]))
| (.stages, .parts)[].presets[].values |= with_entries(select(any(.value[]; . != 0)))
| .channels[] |= (.derived |= . != 0 | if .source != .property and (.derived | not) then error("\(.name) is numbered \(.property) and lies at \(.source)") else del(.source) end)
