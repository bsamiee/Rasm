include "measured";

def assigned($parameters; $tags): .key as $path | .value as $value | $parameters[$path] as $parameter | $parameter.enumeration as $enum
    | "        made.\($path | gsub("\\[(?<index>\\d+)\\]"; ".\(.index)")) = " + if $enum != null then
            ".init(rawValue: \($value[0]))" + (if ($enum.flags | not) and ($enum.extensible or ($tags[$enum.type].EnumKind | IN("CFEnum", "CFClosedEnum"))) then "!" else "" end)
        elif $parameter.lanes == 1 then $value[0] | tojson
        else ".init(" + ($parameter.components | to_entries | map("\(.value): \($value[.key])") | join(", ")) + ")" end;

($notes[0].Tags | INDEX(.Name)) as $tags
| measured
| "public import \($notes[0].Name)",
"",
"// --- [PRESETS] -------------------------------------------------------------------------",
(.stages, .parts | .[] | select(.presets != []) | (.parameters | INDEX(.path)) as $parameters | "",
    "extension \(.name) {",
    (.presets[] | "    public static let \(.name): Self = {",
        "        var made = Self()",
        (.values | to_entries[] | assigned($parameters; $tags)),
        "        return made",
        "    }()"),
    "}")
