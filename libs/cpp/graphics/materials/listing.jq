include "declarations";

records as $records
| enumerations as $enumerations
| presets as $presets
| scalars as $scalars
| def measured: {measured: .};
def cases: [.[] | .name | {name: ., value: measured}];
def limits: annotations(4) as $limits
    | {meaning: (if $limits == null then annotations(1) as $words | if $words == null then "" else $words[0] | literal end else $limits[3] | literal end)}
        + (if $limits == null then {unit: 0, code: "1"} else {unit: ($limits[0] | constant), code: ("parameter_unit_code(\($limits[0] | constant))" | measured), least: ($limits[1] | constant), most: ($limits[2] | constant)} end)
    | with_entries(select(.value != null));
def controls($type; $path): ($records[$type] // error("no record \($type) for \($path)"))[]
    | held as $held
    | (if $held.count == null then "" else range($held.count | tonumber) | "[\(.)]" end) as $index
    | "\($path)\(.name)\($index)" as $place
    | if .name == "reserved" then empty
      elif $scalars[$held.name] == null and $enumerations[$held.name] == null then controls($held.name; "\($place).")
      else ($scalars[$held.name] // ["uint32", 1]) as $scalar | annotations(2) as $usual
          | {path: $place, scalar: $scalar[0], lanes: $scalar[1], cases: ($enumerations[$held.name] // [] | cases)} + limits
              + (if $usual == null then {} else {usual_least: ($usual[0] | constant), usual_most: ($usual[1] | constant)} | with_entries(select(.value != null)) end)
      end;
def lanes_of($place): . as $scalar | {float32: "float", uint32: "uint32_t", int32: "int32_t", uint16: "uint16_t", uint8: "uint8_t"}[$scalar.scalar] as $type | [range($scalar.lanes) | "((const \($type)*)&\($place))[\(.)]" | measured];
{
    stages: [declared("TypedefDecl")[].name | capture("^material_(?<form>formed|joined)_(?<name>\\w+)$") | .name as $name | [controls($name; "")] as $controls | {
        name: $name,
        surfaces: (if .form == "joined" then 2 else 1 end),
        parameters: $controls,
        presets: [$presets[] | select(.type == $name) | .name as $preset | {name: ($preset | ltrimstr("\($name)_")), values: ($controls | map(. as $control | {key: .path, value: ($control | lanes_of("\($preset).\($control.path)"))}) | from_entries)}]
    }],
    channels: [$enumerations.material_property // [] | .[] | (.name | ltrimstr("material_property_")) as $name | annotations(2) as $channel | annotations(3) as $exchange
        | ($exchange // [] | .[1:] | map(literal) | map(select(. != ""))) as $inputs
        | {name: $name, property: (.name | measured), derived: ("\(.name) * sizeof(float) >= sizeof(material_texel)" | measured), source: ($channel[0] | constant), lanes: ($channel[1] | constant), color: ($exchange != null and ($exchange[0] | constant) == 1), inputs: $inputs, exchange: ($inputs[0] // $name)} + limits
        | .unformed = (. as $row | [range($row.lanes) | "((const float*)&unformed)[\($row.source + .)]" | measured])]
} + (interface($records) as $interface | if $interface == [] then {} else {interface: {
    digest: $digest,
    records: ($interface | map(. as $record | {key: $record, value: {size: ("sizeof(\($record))" | measured), fields: [$records[$record][] | .name as $field | held as $held | ($scalars[$held.name] // [if $enumerations[$held.name] != null then "uint32" else $held.name end, 1]) as $scalar | {
        name: $field, offset: ("offsetof(\($record), \($field))" | measured), type: $scalar[0], pointer: ($held.pointer != null), count: (if $held.pointer != null then 1 else $scalar[1] * ($held.count // "1" | tonumber) end)
    }]}}) | from_entries),
    cases: ([$interface[] | $records[.][] | held.name | select($enumerations[.] != null)] + ["material_status"] | unique | map(. as $type | {key: $type, value: ($enumerations[$type] | map({key: (.name | ltrimstr("\($type)_")), value: (.name | measured)}) | from_entries)}) | from_entries)
}} end)
