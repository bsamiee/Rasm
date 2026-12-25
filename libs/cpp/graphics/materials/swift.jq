include "declarations";

def place: split(".") | map(capture("^(?<name>\\w+?)(?:\\[(?<index>\\d+)\\])?$") | (.name | camel) + if .index == null then "" else ".\(.index)" end) | join(".");

def assigned($parameters): .key as $path | .value as $value | $parameters[$path] as $parameter
    | "        made.\($path | place) = " + if $parameter.enumeration != null then $parameter.enumeration as $prefix | "." + (first($parameter.cases[] | select(.value == $value[0])).name | ltrimstr("\($prefix)_") | camel)
        elif $parameter.lanes == 1 then $value[0] | tojson
        else ".init(" + ([$value, ["x", "y", "z", "w"]] | transpose | map(select(.[0] != null) | "\(.[1]): \(.[0])") | join(", ")) + ")" end;

"public import MaterialsLayout",
"",
"// --- [PRESETS] -------------------------------------------------------------------------",
(.stages, .parts | .[] | select(.presets != []) | (.parameters | map({key: .path, value: .}) | from_entries) as $parameters | "",
    "extension \(.name | pascal) {",
    (.presets[] | "    public static let \(.name | camel): Self = {",
        "        var made = Self()",
        (.values | to_entries[] | assigned($parameters)),
        "        return made",
        "    }()"),
    "}")
