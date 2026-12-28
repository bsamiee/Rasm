include "declarations";

# --- [OPERATIONS] -----------------------------------------------------------------------

def claimed: ["chains", "deliveries", "file_names", "packed_letters", "profiles"];

def role($name; $enumerations): .role // (if $name | ltrimstr("field_") | "field_\(.)" == $name and IN($enumerations.field_kind.cases[1:-1][]?.name) then [{symbol: "material_role_field"}, {value: 1}] else null end);

def joined: .name as $name | .enumerations as $enumerations | .notes | role($name; $enumerations)[0].symbol? == "material_role_field";

def stated($book; $name): .notes as $notes | ($notes | role($name; $book.enumerations)) as $stated | if $stated == null then {} else ($stated[0].symbol | ltrimstr("material_role_")) as $role | if $role == "part" then {} else {
    role: $role,
    surfaces: (if $role == "join" then 2 elif $role == "field" and ($book.homes[$name] | owned($book) | not) then 0 else 1 end),
    width: $stated[1].value,
    lanes: ($notes.lanes | if . == null then null else length end),
    lane_names: $notes.lanes,
    omitted: ($book.calls[$name] // [] | if length > 32 then error("\($name) names \(length) parts to leave out, 32 fit") else map(. as $part | $book.fields[$name][$part] as $member
        | if $member == null or $member.kind != "part" or $member.count != null then error("\($name) leaves out \($part), no single part of it") else {path: $part, offset: ("offsetof(\($name), \($part))" | measure), size: ("sizeof(\($member.part))" | measure)} end) end)
} end end;

def lane($type; $place; $lane): {measured: "LANE(\($type), \($place), \($lane))"};

def channels($book): [$book.enumerations.material_property.cases[]? | .notes as $notes | (if $notes.exchanged != null then [.name] else $notes.exchange // [] | map(strings | select(. != "")) end) as $inputs | $notes.channel as $channel | {
    name, title: ($notes.title[0] // (.name | titled)), property: .value, derived: {measured: "TRUTH(\(.symbol) * sizeof(float) >= sizeof(material_texel))"}, lanes: $channel[1].value,
    color: ($notes.colored != null), transform: ($notes.transform[0].symbol // "none" | ltrimstr("material_transform_")), sources: [$notes.sources // [] | .[] | .symbol | ltrimstr("material_property_")], inputs: $inputs, exchange: ($inputs[0] // .name), meaning: ($notes | meaning)
} + ($notes | limits("float32") | {unit: .unit, code: $book.codes[.unit], least: (.least | if . == null then null else {measured: "FLOAT(\(.))"} end), most: (.most | if . == null then null else {measured: "FLOAT(\(.))"} end)} | with_entries(select(.value != null)))
  + {unformed: [range($channel[1].value) | lane("float"; "unformed"; $channel[0].value + .)]}];

def colors($book): [$book.constants | to_entries[] | .key as $type | (if $book.scalars[$type] == null then $book.records[$type].fields[0]? // {} | {type, place: ".\(.name)"} else {type: $type, place: ""} end) as $first
    | ($book.scalars[$first.type // ""] // {}) as $scalar | select($scalar.scalar == "float32" and $scalar.lanes == 3) | .value | keys[] | {key: ., value: [range(3) as $lane | lane($scalar.lane; "\(.)\($first.place)"; $lane)]}] | from_entries;

def deliveries($book): $book.claims.deliveries[0].value // {} | . as $deliveries
    | ([.[].properties | keys_unsorted[]] | unique - [$book.enumerations.material_property.cases[]?.name]) as $strangers
    | ([.[].properties[][] | .conversion | strings] | unique - $book.operations) as $unknown
    | if $strangers != [] then error("deliveries name \($strangers | join(", ")), no material_property") elif $unknown != [] then error("deliveries convert by \($unknown | join(", ")), no function of a header") else $deliveries end;

def pictures($book): ["profiles", "file_names", "packed_letters"] | map(. as $key | {$key: ($book.claims[$key][0].value // {})}) | add | . as $pictures
    | ([$book.enumerations.material_property.cases[]? | .notes.channel[1].value as $lanes | (.name, (.notes.exchange[0]? | strings)) | {key: ., value: $lanes}] | from_entries) as $lanes
    | ([(.profiles[][], .file_names[] | .channels[], .assumed[]?), .packed_letters[]] | unique | map(select(capture("^-?(?<name>\\w+)(\\.(?<lane>\\d+))?$") | ($lanes[.name] // 0) <= (.lane // "0" | tonumber)))) as $strangers
    | ([.file_names[] | .names[], .final_letters[]?] | group_by(.) | map(select(length > 1)[0])) as $twice
    | if $strangers != [] then error("texture files hold \($strangers | join(", ")), no lane of a material_property") elif $twice != [] then error("\($twice | join(", ")) names two kinds of texture file") else $pictures end;

def chains($book): ([$book.claims.chains // [] | .[].value] | add) as $laid
    | def steps($name): $laid[$name] // error("no chain is named \($name)") | (if type == "array" then .[] else .stages[] end) | if .chain? then steps(.chain) else .stage? | strings | {name: $name, stage: .} end;
    [$book.claims.chains // [] | .[] | .path as $path | .value | to_entries[] | .key as $name | .value |= (
    [steps($name) | $book.records[.stage].notes.role // error("chain \(.name) lays \(.stage), no stage of a header") | {role: (.[0].symbol | ltrimstr("material_role_")), width: .[1].value}] as $roles
    | ([$roles[] | select(.role == "substance")]) as $formed
    | {title: ($name | titled), family: ($path | family($book)), role: (if $formed == [] then $roles[-1].role else "substance" end), width: ($formed + $roles | map(.width) | max)} + (if type == "array" then {stages: .} else . end)
    | with_entries(select(.value != null)))] | from_entries;

def extended($book): (if $book.enumerations.material_property == null then {} else {state: "const material_texel unformed = material_texel_unformed();", channels: channels($book), colors: colors($book), deliveries: deliveries($book)} + pictures($book) end)
    + {chains: chains($book)} + interface($book; ["material_"]; ["texture_memory"]; ["material_role", "material_transform", "parameter_scalar", "parameter_unit"]);
