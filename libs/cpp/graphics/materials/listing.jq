include "declarations";

# --- [OPERATIONS] -----------------------------------------------------------------------

def claimed: ["chains", "deliveries", "file_names", "packed_letters", "profiles"];

def joined: .notes.role[0].symbol == "material_role_field";

def stated($book; $name): .notes as $notes | if $notes.role == null then {} else ($notes.role[0].symbol | ltrimstr("material_role_")) as $role | if $role == "part" then {} else {
    role: $role,
    surfaces: (if $role == "join" then 2 elif $role == "field" and ($book.homes[$name] | startswith("\($book.package)/") | not) then 0 else 1 end),
    width: $notes.role[1].value,
    neighbors: ($notes.neighbors != null),
    lanes: $notes.gives[0].value
} end end;

def lane($type; $place; $lane): {measured: "LANE(\($type), \($place), \($lane))"};

def number: {measured: "NUMBER(\(.))"};

def channels($book): [$book.enumerations.material_property.cases[]? | .notes as $notes | (if $notes.exchanged != null then [.name] else $notes.exchange // [] | map(strings | select(. != "")) end) as $inputs | $notes.channel as $channel | {
    name, title: ($notes.title[0] // (.name | titled)), property: .value, derived: {measured: "TRUTH(\(.symbol) * sizeof(float) >= sizeof(material_texel))"}, lanes: $channel[1].value,
    color: ($notes.colored != null), transform: ($notes.transform[0].symbol // "none" | ltrimstr("material_transform_")), sources: [$notes.sources // [] | .[] | .symbol | ltrimstr("material_property_")], inputs: $inputs, exchange: ($inputs[0] // .name), meaning: ($notes | meaning)
} + ($notes | limits("float32") | {unit: .unit, code: $book.codes[.unit], least: (.least | if . == null then null else {measured: "FLOAT(\(.))"} end), most: (.most | if . == null then null else {measured: "FLOAT(\(.))"} end)} | with_entries(select(.value != null)))
  + {unformed: [range($channel[1].value) | lane("float"; "unformed"; $channel[0].value + .)]}];

def interface($book): functions("material_") as $functions
    | def members: [.[] | select(. != "material_interface") | $book.records[.]?.fields[]? | .type];
      def layout: . as $record | if $book.records[.] == null then {} else {
          size: ("sizeof(\($record))" | number), alignment: ("alignof(\($record))" | number),
          fields: [$book.records[$record].fields | to_entries[] | .key as $index | .value
              | {name, offset: ((if $book.scalars[$record] != null then "\($index) * sizeof(\(.type))" else "offsetof(\($record), \(.name))" end) | number)}
                + (if $record == "material_interface" then {kind: "function"} + ($functions[.name] // error("no declaration for material_\(.name)"))
                   else {kind: "field", type, pointer, count: (.count // 1)} end)]
      } end;
      ([$functions[] | (.result, .parameters[]) | .type] | unique | until((members - .) == []; . + members | unique)) as $reached
    | if $reached == [] then {} else {interface: {
        digest: $interface,
        records: ($reached | map(select(in($book.records)) | {key: ., value: layout}) | from_entries),
        scalars: ($reached - ($book.records | keys) - ["void", "char", "bool", "size_t"] | map({key: ., value: {measured: "SCALAR(\(.))"}}) | from_entries),
        cases: ($reached + ["material_role", "material_transform", "parameter_scalar", "parameter_unit"] | unique | map(select(in($book.enumerations)) | . as $enum | {
            key: $enum, value: ($book.enumerations[$enum].cases | map({key: (.notes.ucum[0] // .name), value}) | from_entries)}) | from_entries)
    }} end;

def deliveries($book): $book.claims.deliveries[0].value // {} | . as $deliveries
    | ([.[].properties | keys_unsorted[]] | unique - [$book.enumerations.material_property.cases[]?.name]) as $strangers
    | if $strangers != [] then error("deliveries name \($strangers | join(", ")), no material_property") else $deliveries end;

def pictures($book): ["profiles", "file_names", "packed_letters"] | map(. as $key | {$key: ($book.claims[$key][0].value // {})}) | add | . as $pictures
    | ([$book.enumerations.material_property.cases[]? | .notes.channel[1].value as $lanes | (.name, (.notes.exchange[0]? // empty)) | {key: ., value: $lanes}] | from_entries) as $lanes
    | ([(.profiles[][], .file_names[] | .channels[], .assumed[]?), .packed_letters[]] | unique | map(select(capture("^-?(?<name>\\w+)(\\.(?<lane>\\d+))?$") | ($lanes[.name] // 0) <= (.lane // "0" | tonumber)))) as $strangers
    | ([.file_names[] | .names[], (.letter // empty)] | group_by(.) | map(select(length > 1)[0])) as $twice
    | if $strangers != [] then error("texture files hold \($strangers | join(", ")), no lane of a material_property") elif $twice != [] then error("\($twice | join(", ")) names two kinds of texture file") else $pictures end;

def chains($book): [$book.claims.chains // [] | .[] | .path as $path | .value | to_entries[] | .key as $name | .value |= (
    [(if type == "array" then .[] else .stages[] end) | .stage? | strings | $book.records[.].notes.role // error("chain \($name) lays \(.), no stage of a header") | {role: (.[0].symbol | ltrimstr("material_role_")), width: .[1].value}] as $roles
    | ([$roles[] | select(.role == "substance")]) as $formed
    | {title: ($name | titled), family: ($path | family($book)), role: (if $formed == [] then $roles[-1].role else "substance" end), width: ($formed + $roles | map(.width) | max)} + (if type == "array" then {stages: .} else . end)
    | with_entries(select(.value != null)))] | from_entries;

def extended($book): (if $book.enumerations.material_property == null then {} else {state: "const material_texel unformed = material_texel_unformed();", channels: channels($book), deliveries: deliveries($book)} + pictures($book) end)
    + {chains: chains($book)} + interface($book);
