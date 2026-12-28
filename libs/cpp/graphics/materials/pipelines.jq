# --- [SPECIALIZATIONS] -----------------------------------------------------------------

def constant($index; $type; $value):
    {id_type: "FunctionConstantIndex", id: {data: $index}, value_type: $type, value: {data: $value}};

def points: [constant(4; "ConstantBool"; 1)];

def stage($varied; $omitted; $losing):
    [constant(0; "ConstantBool"; $varied), constant(1; "ConstantBool"; $varied),
     constant(2; "ConstantUInt"; $omitted), constant(3; "ConstantBool"; $losing)];

def occupied:
    [(.values // {} | to_entries[] | select(any(.value[]; . != 0))),
     (.rows // {} | to_entries[] | select(.value | length > 0))]
    | map(.key | split(".") | .[:range(1; length + 1)] | join(".")) | unique;

def masks:
    [.omitted[]?.path] as $parts
    | [0, (select($parts | length > 0) | .presets[]? | occupied as $used
        | [range($parts | length) as $bit | select($used | index($parts[$bit]) == null) | pow(2; $bit)] | add // 0)] | unique[];

def stages($record):
    .name as $name | (.kind == "LOSS") as $loss
    | (if $loss then 1 else 0, 1 end) as $losing
    | (if $loss then $name, "\($name)_lost" else $name end) as $function
    | {name: $function, constants: (stage(0; ($record | masks); $losing), stage(1; 0; $losing))};

def guided($book):
    any(recurse(.parameters[]?.part | strings | $book[.] | values) | .parameters[]?; .kind == "guide");

def entry($book):
    if .kind == "SPAN" or .kind == "SPACINGS" then {name: "\(.name)_\(.kind | ascii_downcase)"}
    elif .kind != null then $book[.name] as $record | stages($record)
        | ., (select(.constants[2].value.data == 0 and ($record | guided($book)))
              | .constants += [constant(6; "ConstantBool"; 1)] | .direct = ["#material_guide_sample"])
    elif .name == "material_fields" then {name, constants: (stage(0; 0; 0, 1) + ([], points))}
    elif .name == "material_finished" then {name, constants: stage(0; 0; 0, 1)}
    elif .name == "material_open_sky" or .name == "material_pieces_counted" then {name, constants: []}
    elif (.name | test("^material_(placed|surrounded|closed|joined|rows(_measured)?|export(_integer|_counts)?)$")) then {name, constants: ([], points)}
    elif .name == "material_traced" or .name == "material_shaded" then {name, links: ["#material_opening", "#material_relief_opening"]}
    else {name} end;

# --- [PIPELINES] -----------------------------------------------------------------------

def declaration:
    capture("^MATERIAL_(?<kind>STAGE|LOSS|SPAN|SPACINGS)\\((?<name>material_\\w+)"),
    capture("^(?:\\[\\[kernel\\]\\] void |\\[\\[host_name\\(\"|INSTANTIATE\\(\")(?<name>material_\\w+)");

def descriptor:
    {label: .label, function_descriptor: "#\(.name)", constant_values: .constants};

def pipeline:
    {compute_function_descriptor: (if .constants then "fnd:\(.label)" else "#\(.name)" end)}
    + (if .links then {static_linking_descriptor: {function_descriptors: .links}}
       elif .direct then {static_linking_descriptor: {private_function_descriptors: .direct}}
       else {} end);

# --- [ENTRY_POINT] ---------------------------------------------------------------------

INDEX($listing[0].records[]; .name) as $book
| [inputs | declaration | (input_filename | split("/") | .[-2]) as $folder
   | ($book[.name].family // $folder) as $family | entry($book) + {family: $family}]
| unique_by(del(.family)) | to_entries | map(.value + {label: "stage_\(.key)"})
| ("\(length) pipelines, \(group_by(.family) | map("\(.[0].family) \(length)") | join(", "))\n" | stderr | empty), .
| {function_descriptors: {specialized_function_descriptors: map(select(.constants) | descriptor)},
   pipeline_descriptors: {compute_pipeline_descriptors: map(pipeline)}}
