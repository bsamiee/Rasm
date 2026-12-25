include "declarations";
include "presets";

records as $records
| roles as $roles
| enumerations as $enumerations
| book($documents) as $book
| [resolved($book)] as $resolved
| (presets + ($resolved | map({type: .record, name: "\(.record)_\(.name)", source, names: (.record as $record | [.value | called($book.fields; $record; "")] | from_entries)}))) as $presets
| scalars as $scalars
| def measured: {measured: "NUMBER(\(.))"};
def lane($type; $place; $lane): {measured: "LANE(\($type), \($place), \($lane))"};
def cases: [.[] | .name | {name: ., value: measured}];
def limits: (annotations(5) // annotations(4)) as $limits
    | {meaning: (if $limits == null then annotations(1) as $words | if $words == null then "" else $words[0] | literal end else $limits[3] | literal end)}
        + (if $limits == null then {unit: 0, code: "1"} else {unit: ($limits[0] | constant), code: {measured: "UNIT(\($limits[0] | constant))"}, least: ($limits[1] | constant), most: ($limits[2] | constant)} end)
    | with_entries(select(.value != null));
def controls($root; $type; $path): ($records[$type] // error("no record \($type) for \($path)"))[]
    | held as $held
    | (if $held.count == null then "" else range($held.count | tonumber) | "[\(.)]" end) as $index
    | "\($path)\(.name)\($index)" as $place
    | if .name == "reserved" then empty
      elif .name | IN("base", "name", "source", "stage", "with", "on") then error("\($type).\(.name) is a word of the preset documents")
      elif $scalars[$held.name] == null and $enumerations[$held.name] == null then controls($root; $held.name; "\($place).")
      elif $scalars[$held.name][0] == "float32" and (annotations(5) // annotations(4)) == null then error("\($type).\(.name) states no limits")
      else ($scalars[$held.name] // ["uint32", 1]) as $scalar | annotations(2) as $usual
          | ($scalars[$held.name][0] | range_of) + {path: $place, offset: ("offsetof(\($root), \($place))" | measured), scalar: $scalar[0], lanes: $scalar[1], cases: ($enumerations[$held.name] // [] | cases), color: (annotations(5) != null)} + limits
              + (if $enumerations[$held.name] == null then {} else {enumeration: $held.name} end)
              + (if $usual == null then {} else {usual_least: ($usual[0] | constant), usual_most: ($usual[1] | constant)} | with_entries(select(.value != null)) end)
      end;
def members($root; $type; $path): $records[$type][]
    | held as $held
    | select($records[$held.name] != null and $scalars[$held.name] == null)
    | "\($path)\(.name)\(if $held.count == null then "" else range($held.count | tonumber) | "[\(.)]" end)" as $place
    | {path: $place, offset: ("offsetof(\($root), \($place))" | measured), part: $held.name}, members($root; $held.name; "\($place).");
def lanes_of($place): . as $scalar | {float32: "float", uint32: "uint32_t", int32: "int32_t", uint16: "uint16_t", uint8: "uint8_t"}[$scalar.scalar] as $type | [range($scalar.lanes) | lane($type; $place; .)];
def described: . as $name | [controls($name; $name; "")] as $controls | {
    name: $name,
    size: ("sizeof(\($name))" | measured),
    parameters: $controls,
    parts: [members($name; $name; "")],
    presets: [$presets[] | select(.type == $name) | .name as $preset | ({source, names} | with_entries(select(.value != null and .value != {}))) + {name: ($preset | ltrimstr("\($name)_") | ltrimstr("material_")), values: ($controls | map(. as $control | {key: .path, value: ($control | lanes_of("\($preset).\($control.path)"))}) | from_entries)}]
};
[declared("TypedefDecl")[].name | capture("^material_(?<form>formed|joined)_(?<name>\\w+)$")] as $published
| [$published[] | .form as $form | .name | ($roles[.] // error("\(.) states no ROLE")) as $role | described + {surfaces: (if $form == "joined" then 2 else 1 end), role: ($role[0] | constant | $enumerations.material_role[.].name | ltrimstr("material_role_")), width: ($role[1] | constant)}] as $stages
| {
    digest: $listing,
    constants: ($resolved | map("PRESET \(.record) \(.record)_\(.name) = \(.record as $record | .name as $name | .value | written($book.fields; $record; "\($record).\($name)"; []));")),
    stages: $stages,
    parts: ([$stages[].parts[].part] | unique | map(select(. as $part | any($published[]; .name == $part) | not) | described)),
    channels: [$enumerations.material_property // [] | .[] | (.name | ltrimstr("material_property_")) as $name | annotations(2) as $channel | annotations(3) as $exchange
        | ($exchange // [] | .[1:] | map(literal) | map(select(. != ""))) as $inputs
        | {name: $name, property: (.name | measured), derived: ("\(.name) * sizeof(float) >= sizeof(material_texel)" | measured), source: ($channel[0] | constant), lanes: ($channel[1] | constant), color: ($exchange != null and ($exchange[0] | constant) == 1), inputs: $inputs, exchange: ($inputs[0] // $name)} + limits
        | .unformed = (. as $row | [range($row.lanes) | lane("float"; "unformed"; $row.source + .)])]
} + (interface($records) as $interface | if $interface == [] then {} else {interface: {
    digest: $digest,
    records: ($interface | map(. as $record | {key: $record, value: {size: ("sizeof(\($record))" | measured), fields: [$records[$record][] | .name as $field | held as $held | ($scalars[$held.name] // [if $enumerations[$held.name] != null then "uint32" else $held.name end, 1]) as $scalar | {
        name: $field, offset: ("offsetof(\($record), \($field))" | measured), type: $scalar[0], pointer: ($held.pointer != null), count: (if $held.pointer != null then 1 else $scalar[1] * ($held.count // "1" | tonumber) end)
    }]}}) | from_entries),
    cases: ([$interface[] | $records[.][] | held.name | select($enumerations[.] != null)] + ["material_status"] | unique | map(. as $type | {key: $type, value: ($enumerations[$type] | map({key: (.name | ltrimstr("\($type)_")), value: (.name | measured)}) | from_entries)}) | from_entries)
}} end)
