[paths(type == "object" and has("measured"))] as $places
| reduce range($places | length) as $index (.; setpath($places[$index]; $values[0][$index]))
| ["1", "m", "um", "m-1", "rad", "a", "K", "cd/m2"] as $codes
| (.stages[].parameters[], .channels[]) |= (.code = (if .code | type == "object" then $codes[.code.code] else .code end))
| .stages[].presets[].values |= with_entries(select(any(.value[]; . != 0)))
| .channels[] |= if .source != .property and .property < 100 then error("\(.name) is numbered \(.property) and lies at \(.source)") else del(.source) end
