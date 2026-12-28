# --- [SPECIALIZATIONS] -----------------------------------------------------------------

def constant($index; $type; $value):
    {id_type: "FunctionConstantIndex", id: {data: $index}, value_type: $type, value: {data: $value}};

def stage:
    [constant(0; "ConstantBool"; 1), constant(1; "ConstantBool"; 1),
     constant(2; "ConstantUInt"; 0), constant(3; "ConstantBool"; 1)];

def entry:
    if .kind == "SPAN" or .kind == "SPACINGS" then {name: "\(.name)_\(.kind | ascii_downcase)"}
    elif .kind == "LOSS" or .kind == "BREAK" then {name: (.name, (.name + (if .kind == "BREAK" then "_moved" else "_lost" end))), constants: stage}
    elif .name == "material_fields" or .name == "material_fields_plane" then empty
    elif .name == "material_layer" or .name == "material_mixture" then
        range(3) as $mode | {name, label: "\(.name)_\($mode)", constants: (stage + [constant(7; "ConstantUInt"; $mode)])}
    elif .kind == "STAGE" or .name == "material_finished" then {name, constants: stage}
    elif (.name | test("^material_(placed|surrounded|closed|joined|open_sky|pieces_counted|rows(_measured)?|export(_integer|_counts)?)$")) then {name, constants: []}
    elif .name == "material_traced" or .name == "material_shaded" then {name, links: ["#material_opening", "#material_relief_opening"]}
    else {name} end;

# --- [PIPELINES] -----------------------------------------------------------------------

def declaration:
    capture("^MATERIAL_(?<kind>STAGE|LOSS|BREAK|SPAN|SPACINGS)\\((?<name>material_\\w+)"),
    capture("^(?:\\[\\[kernel\\]\\] void |\\[\\[host_name\\(\"|INSTANTIATE\\(\")(?<name>material_\\w+)");

def descriptor:
    {label: (.label // .name), function_descriptor: "#\(.name)", constant_values: .constants};

def pipeline:
    {compute_function_descriptor: (if .constants then "fnd:\(.label // .name)" else "#\(.name)" end)}
    + (if .links then {static_linking_descriptor: {function_descriptors: .links}} else {} end);

# --- [ENTRY_POINT] ---------------------------------------------------------------------

($timings | split("\n")[1:] | map(select(length > 0) | split("\t") | {key: .[0], value: (.[1] | tonumber)}) | from_entries) as $seconds
| [inputs | declaration | entry | select($seconds[.name] > 3) | .family = (input_filename | split("/") | .[-2])]
| unique_by(.label // .name)
| ("\(length) pipelines, \(group_by(.family) | map("\(.[0].family) \(length)") | join(", "))\n" | stderr | empty), .
| {function_descriptors: {specialized_function_descriptors: map(select(.constants) | descriptor)},
   pipeline_descriptors: {compute_pipeline_descriptors: map(pipeline)}}
