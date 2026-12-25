include "declarations";

def ours: with_entries(select(.key | startswith("material_")));

(records | ours) as $records
| (enumerations | ours) as $enumerations
| ([declared("EnumDecl")[] | select(any(.inner[]?; .kind == "FlagEnumAttr")) | .name]) as $flags
| (presets | map(select((.name | startswith("material_")) and (.type | contains("[") | not)))) as $presets
| "---",
"Name: MaterialsLayout",
"",
"# --- [TAGS] -----------------------------------------------------------------------------",
"",
"Tags:",
"",
"    # --- [ENUMERATIONS]",
"",
($enumerations | keys_unsorted[] | "    - { Name: \(.), SwiftName: \(pascal)\(if IN($flags[]) then "" else ", EnumKind: CFClosedEnum" end) }"),
"",
"    # --- [STRUCTURES]",
"",
($records | to_entries[] | .key as $record | [.value[].name | select(test("_"))] as $renamed
    | if $renamed == [] then "    - { Name: \($record), SwiftName: \($record | pascal) }"
      else "    - Name: \($record)", "      SwiftName: \($record | pascal)", "      Fields:", ($renamed[] | "          - { Name: \(.), SwiftName: \(camel) }") end),
"",
"# --- [ENUMERATORS] ----------------------------------------------------------------------",
"",
"Enumerators:",
"",
($enumerations | to_entries[] | .key as $enumeration | .value[].name | select(ltrimstr($enumeration + "_") | test("_"))
    | "    - { Name: \(.), SwiftName: \(ltrimstr($enumeration + "_") | camel) }"),
"",
"# --- [PRESETS] --------------------------------------------------------------------------",
"",
"Globals:",
"",
($presets[] | "    - { Name: \(.name), SwiftName: \(.type as $type | .name | ltrimstr($type + "_") | camel | "\($type | pascal).\(.)") }")
