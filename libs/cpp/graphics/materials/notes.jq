include "declarations";

enumerations as $enums
| ($notes[0].Globals // [] | INDEX(.Name)) as $globals
| [presets[] | select((.type | startswith("material_") and (contains("[") | not)) and $globals[.symbol] == null)
    | {Name: .symbol, SwiftName: "\(.type).\(.name)"}] as $members
| $notes[0]
| .Tags |= map($enums[.Name] as $enum | if $enum.flags or $enum.extensible then del(.EnumKind) | select(keys != ["Name"]) else . end)
| if $members == [] then . else .Globals += $members end
