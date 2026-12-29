# --- [SPECIALIZATIONS] -----------------------------------------------------------------

def constant($index; $value):
    {id_type: "FunctionConstantIndex", id: {data: $index},
     value_type: ($value | (booleans | "ConstantBool"), (numbers | "ConstantUInt")), value: {data: $value}};

def stage:
    [constant(0; true), constant(1; true), constant(2; 0), constant(3; true)];

def entry:
    if .kind == "SPAN" or .kind == "SPACINGS" then {name: "\(.name)_\(.kind | ascii_downcase)"}
    elif .kind == "LOSS" or .kind == "BREAK" then {name: (.name, (.name + (if .kind == "BREAK" then "_moved" else "_lost" end))), constants: stage}
    elif .name | IN("material_fields", "material_fields_plane") then empty
    elif .name | IN("material_layer", "material_mixture") then
        range(3) as $mode | {name, label: "\(.name)_\($mode)", constants: (stage + [constant(7; $mode)])}
    elif .kind == "STAGE" or .name == "material_finished" then {name, constants: stage}
    elif .name | IN("material_traced", "material_shaded") then {name, links: ["#material_opening", "#material_relief_opening"]}
    else {name} end;

# --- [PIPELINES] -----------------------------------------------------------------------

def declaration:
    capture("^MATERIAL_(?<kind>STAGE|LOSS|BREAK|SPAN|SPACINGS)\\((?<name>material_\\w+)"),
    capture("^(?:\\[\\[kernel\\]\\] void |\\[\\[host_name\\(\"|INSTANTIATE\\(\")(?<name>material_\\w+)");

def descriptor:
    {label: (.label // .name), function_descriptor: "#\(.name)", constant_values: .constants};

def pipeline:
    {compute_function_descriptor: (if .constants then "fnd:\(.label // .name)" else "#\(.name)" end), options: {shader_reflection: "BindingInfo"}}
    + (if .links then {static_linking_descriptor: {function_descriptors: .links}} else {} end);

# --- [ENTRY_POINT] ---------------------------------------------------------------------

($timings | split("\n")[1:] | map(select(length > 0) | split("\t") | select((.[1] | tonumber) > 3) | {key: .[0], value: (.[2] | tonumber)}) | from_entries) as $counts
| [inputs | declaration | entry | select($counts[.name] != null)
   | (select($counts[.name] > 0) | .constants) //= []
   | .family = (input_filename | split("/") | .[-2])]
| unique_by(.label // .name)
| ("\(length) pipelines, \(group_by(.family) | map("\(.[0].family) \(length)") | join(", "))\n" | stderr | empty), .
| {function_descriptors: {specialized_function_descriptors: map(select(.constants) | descriptor)},
   pipeline_descriptors: {compute_pipeline_descriptors: map(pipeline)}}
