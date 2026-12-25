include "declarations";

def ours: with_entries(select(.key | startswith("material_")));

records as $all
| ($all | ours) as $records
| (enumerations | ours) as $enumerations
| (presets | map(select(.name | startswith("material_")))) as $presets
| interface($all) as $interface
| def swift: . as $name | ltrimstr("material_") | pascal | if $name == "material_texel" or $enumerations[$name] != null then "Material" + . elif any($interface[]; . == $name) then "Material" + . + "Record" else . end;
"---",
"Name: MaterialsLayout",
"",
"# --- [TAGS] -----------------------------------------------------------------------------",
"",
"Tags:",
"",
"    # --- [ENUMERATIONS]",
"",
($enumerations | keys_unsorted[] | "    - { Name: \(.), SwiftName: \(swift), EnumKind: CFClosedEnum }"),
"",
"    # --- [STRUCTURES]",
"",
($records | to_entries[] | .key as $record | [.value[].name | select(test("_"))] as $renamed
    | if $renamed == [] then "    - { Name: \($record), SwiftName: \($record | swift) }"
      else "    - Name: \($record)", "      SwiftName: \($record | swift)", "      Fields:", ($renamed[] | "          - { Name: \(.), SwiftName: \(camel) }") end),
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
($presets[] | "    - { Name: \(.name), SwiftName: \(.type as $type | .name | ltrimstr($type + "_") | camel | "\($type | swift).\(.)") }")
