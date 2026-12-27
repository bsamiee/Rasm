include "declarations";
include "presets";

records as $records
| enumerations as $enumerations
| roles($enumerations) as $roles
| book($records; $enumerations) as $book
| [resolved($book)] as $resolved
| ([$book.constants[][]] + [$resolved[] | {type: .record, name, symbol, source, names: (.record as $record | [.value | called($book.fields; $record; "")] | from_entries)}]) as $presets
| $book.scalars as $scalars
| def measured: {measured: "NUMBER(\(.))"};
def lane($type; $place; $lane): {measured: "LANE(\($type), \($place), \($lane))"};
def cases: [.cases[]? | {name, value: (.symbol | measured)}];
def bound: .type.qualType as $type | constant | if . != null and $type == "float" then "(float)(\(.))" | measured else . end;
def range_of($enum): if .lane == "float" or $enum != null then {} else {least: ("LEAST(\(.lane))" | measured), most: ("MOST(\(.lane))" | measured)} end;
def limits: (annotations(5) // annotations(4)) as $limits
    | {meaning: (if $limits == null then annotations(1) as $words | if $words == null then "" else $words[0] | literal end else $limits[3] | literal end)}
        + (if $limits == null then {unit: 0, code: "1"} else {unit: ($limits[0] | constant), code: {measured: "UNIT(\($limits[0] | constant))"}, least: ($limits[1] | bound), most: ($limits[2] | bound)} end)
    | with_entries(select(.value != null));
def places($path): "\($path)\(.name)\(if .count == null then "" else range(.count) | "[\(.)]" end)";
def controls($root; $type; $path): ($records[$type] // error("no record \($type) for \($path)"))[]
    | places($path) as $place
    | if .name == "reserved" then empty
      elif .name | IN("base", "name", "source", "stage", "with", "on") then error("\($type).\(.name) is a word of the preset documents")
      elif $scalars[.type] == null and $enumerations[.type] == null then controls($root; .type; "\($place).")
      elif $scalars[.type].lane == "float" and (annotations(5) // annotations(4)) == null then error("\($type).\(.name) states no limits")
      else $enumerations[.type] as $enum | annotations(2) as $usual
          | ($scalars[.type] // $scalars[$enum.underlying // ""] // error("\($root).\($place) uses enum \(.type) with unsupported underlying type \($enum.underlying // "implicit")")) as $scalar
          | $scalar + ($scalar | range_of($enum)) + {path: $place, offset: ("offsetof(\($root), \($place))" | measured), color: (annotations(5) != null)} + limits
              + (if $enum == null then {} else {enumeration: {type, flags: $enum.flags, extensible: $enum.extensible}, cases: ($enum | cases)} end)
              + (if $usual == null then {} else {usual_least: ($usual[0] | bound), usual_most: ($usual[1] | bound)} | with_entries(select(.value != null)) end)
      end;
def members($root; $type; $path): $records[$type][] | select($records[.type] != null and $scalars[.type] == null)
    | places($path) as $place
    | {path: $place, offset: ("offsetof(\($root), \($place))" | measured), part: .type}, members($root; .type; "\($place).");
def lanes_of($place): . as $control | [range(.lanes) | lane($control.lane; $place; .)];
def described: . as $name | [controls($name; $name; "")] as $controls | {
    name: $name,
    size: ("sizeof(\($name))" | measured),
    parameters: $controls,
    parts: [members($name; $name; "")],
    presets: [$presets[] | select(.type == $name) | .symbol as $preset | ({name, source, names} | with_entries(select(.value != null and .value != {}))) + {values: ($controls | map(. as $control | {key: .path, value: ($control | lanes_of("\($preset).\($control.path)"))}) | from_entries)}]
};
def layout($functions): . as $record | if $records[.] == null then {} else {
    size: ("sizeof(\($record))" | measured), alignment: ("alignof(\($record))" | measured),
    fields: [$records[$record] | to_entries[] | .key as $index | .value
        | {name, offset: ((if $scalars[$record] != null then "\($index) * sizeof(\(.type))" else "offsetof(\($record), \(.name))" end) | measured)}
          + (if $record == "material_interface" then {kind: "function"} + ($functions[.name] // error("no declaration for material_\(.name)"))
             else {kind: "field", type, pointer, count: (.count // 1)} end)]
} end;
[declared("TypedefDecl")[].name | capture("^material_(?<form>formed|joined)_(?<name>\\w+)$")] as $published
| [$published[] | .form as $form | .name | described + ($roles[.] // error("\(.) states no ROLE")) + {surfaces: (if $form == "joined" then 2 else 1 end)}] as $stages
| {
    digest: $listing,
    constants: ($resolved | map("PRESET \(.record) \(.symbol) = \(.record as $record | .name as $name | .value | written($book.fields; $record; "\($record).\($name)"; []));")),
    stages: $stages,
    parts: ([$stages[].parts[].part] | unique | map(select(. as $part | any($published[]; .name == $part) | not) | described)),
    channels: [$enumerations.material_property.cases[]? | annotations(2) as $channel | annotations(3) as $exchange
        | ($exchange // [] | .[1:] | map(literal) | map(select(. != ""))) as $inputs
        | {name, property: (.symbol | measured), derived: ("\(.symbol) * sizeof(float) >= sizeof(material_texel)" | measured), source: ($channel[0] | constant), lanes: ($channel[1] | constant), color: ($exchange != null and ($exchange[0] | constant) == 1), inputs: $inputs, exchange: ($inputs[0] // .name)} + limits
        | .unformed = (. as $row | [range($row.lanes) | lane("float"; "unformed"; $row.source + .)])]
} + (functions as $functions | interface($records; $functions) as $interface | if $interface == [] and $stages == [] then {} else {interface: {
    digest: $digest,
    records: ($interface | INDEX(.[] | select(in($records)); .) | map_values(layout($functions))),
    scalars: ($interface - ($records | keys) - ["void", "char", "bool", "size_t"] | INDEX(.) | map_values({measured: "SCALAR(\(.))"})),
    cases: ($interface + ["material_role", "material_scalar", "material_field_kind"] | INDEX(.[] | select(in($enumerations)); .) | map_values($enumerations[.] | cases | INDEX(.name) | map_values(.value)))
}} end)
