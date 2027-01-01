include "declarations";

# --- [VALUES] ---------------------------------------------------------------------------

def claimed: ["chains", "deliveries", "file_names", "models", "packed_letters", "profiles", "weights"];
def exported: {functions: ["material_"], records: ["shading_texture_memory"]};

# --- [OPERATIONS] -----------------------------------------------------------------------

# --- [RECORDS]

def joined: (.notes.role[0].symbol? // "material_role_part") != "material_role_part";

def selection($book): .records as $records
    | {listed: (["material_view"] | map(select(in($records)))), choices: [], looks: [],
        package: ([$records | to_entries[] | .key as $name | select((.value | joined) or any($book.kinds[]; has($name))) | $name]
            | contained($book) | map(select(in($records))))};

def stated($book; $name):
    def part:
        . as [$owner, $field] | $book.fields[$owner][$field] as $member
        | (if $owner == $name then [$field] else [$book.fields[$name] | to_entries[] | select(.value.type == $owner and .value.kind == "part") | "\(.key).\($field)"] end) as $paths
        | if $member == null or $member.count != null or ($paths | length) != 1 then refused($name; "leaves out \($owner)::\($field), no single member of it")
          else {path: $paths[0], offset: ("offsetof(\($name), \($paths[0]))" | measure), size: ("sizeof(\($member.type))" | measure)} end;
    .notes as $notes | ($notes.role // (if any($book.kinds[]; has($name)) then [{symbol: "material_role_field"}, {value: 1}] else null end)) as $stated | if $stated == null then {} else ($stated[0].symbol | ltrimstr("material_role_")) as $role | if $role == "part" then {} else {
    role: $role,
    surfaces: (if $role == "join" then 2 elif $role == "field" and ($book.homes[$name].path | owned($book.own) | not) then 0 else 1 end),
    width: $stated[1].value,
    lanes: ($notes.lanes | if . == null then null else length end),
    lane_names: $notes.lanes,
    omitted: ($book.calls[$name] // [] | if length > 32 then refused($name; "names \(length) parts to leave out, 32 fit") else map(part) end)
} end end;

# --- [EXTENSIONS]

def lane($type; $place; $lane): {measured: "LANE(\($type), \($place), \($lane))", scalar: "float32"};

def channels($book): [$book.enumerations.material_property.cases[]? | .notes as $notes | (if $notes.exchanged != null then [.name] else $notes.exchange // [] | map(strings | select(. != "")) end) as $inputs | $notes.channel as $channel | {
    name, title: ($notes.title[0] // (.name | titled)), property: .value, derived: {measured: "TRUTH(\(.symbol) * sizeof(float) >= sizeof(material_texel))"}, lanes: $channel[1].value,
    identity: {measured: "TRUTH(material_property_is_identity(\(.symbol)))"}, stated: {measured: "TRUTH(material_property_is_stated(\(.symbol)))"},
    color: ($notes.colored != null), transform: ($notes.transform[0].symbol // "none" | ltrimstr("material_transform_")), sources: [$notes.sources // [] | .[] | .symbol | ltrimstr("material_property_")], inputs: $inputs, exchange: ($inputs[0] // .name), meaning: ($notes | meaning)
} + ($notes | limits($book.codes; "float32") | {unit, code, least, most} | present)
  + {unformed: [range($channel[1].value) | lane("float"; "unformed"; $channel[0].value + .)]}];

def colors($book): [$book.constants | to_entries[] | .key as $type | (if $book.scalars[$type] == null then $book.records[$type].fields[0]? // {} | {type, place: ".\(.name)"} else {type: $type, place: ""} end) as $first
    | ($book.scalars[$first.type // ""] // {}) as $scalar | select($scalar.scalar == "float32" and $scalar.lanes == 3) | .value | keys[] | {key: ., value: [range(3) as $lane | lane($scalar.lane; "\(.)\($first.place)"; $lane)]}] | from_entries;

def deviations($book): [$book.constants | to_entries[] | .key as $type | first($book.records[$type].fields[]? | select(.name == "deviation")) as $field
    | ($book.scalars[$field.type] // {}) as $scalar | select($scalar.scalar == "float32" and $scalar.lanes == 3) | .value | keys[] | {key: ., value: [range(3) as $lane | lane($scalar.lane; "\(.).deviation"; $lane)]}] | from_entries;

def deliveries($book): $book.claims.deliveries[0].value // {} | . as $deliveries
    | ([.[].properties | keys_unsorted[]] | unique - [$book.enumerations.material_property.cases[]?.name]) as $strangers
    | ([.[].properties[][] | .conversion | strings] | unique - $book.operations) as $unknown
    | if $strangers != [] then refused("deliveries"; "name \($strangers | join(", ")), no material_property") elif $unknown != [] then refused("deliveries"; "convert by \($unknown | join(", ")), no function of a header") else $deliveries end;

def weights($book): $book.claims.weights[0].value // {} | . as $weights
    | ([(keys_unsorted[] | split(".")[0]), .[][][]] | unique - [$book.enumerations.material_property.cases[]?.name]) as $strangers
    | if $strangers != [] then refused("weights"; "name \($strangers | join(", ")), no material_property") else $weights end;

def pictures($book): ["profiles", "file_names", "packed_letters"] | map(. as $key | {$key: ($book.claims[$key][0].value // {})}) | add | . as $pictures
    | ([$book.enumerations.material_property.cases[]? | .notes.channel[1].value as $lanes | (.name, (.notes.exchange[0]? | strings)) | {key: ., value: $lanes}] | from_entries) as $lanes
    | ([(.profiles[][], .file_names[] | .channels[], .assumed[]?), .packed_letters[]] | unique | map(select(capture("^-?(?<name>\\w+)(\\.(?<lane>\\d+))?$") | ($lanes[.name] // 0) <= (.lane // "0" | tonumber)))) as $strangers
    | ([.file_names[] | .names[], .final_letters[]?] | group_by(.) | map(select(length > 1)[0])) as $twice
    | if $strangers != [] then refused("profiles"; "and the file names beside them hold \($strangers | join(", ")), no lane of a material_property") elif $twice != [] then refused("file_names"; "give \($twice | join(", ")) to two kinds of texture file") else $pictures end;

def chains($book): ([$book.claims.chains[]?.value] | add) as $laid
    | def steps($above): .name as $name | $laid[$name] | (arrays[], objects.stages[]) | if .chain? then .chain as $next
            | if $laid[$next] == null then refused("chains.\($name)"; "lays the chain \($next), which no document states") elif IN($next; $above[]) then refused("chains.\($name)"; "lays itself") else {name: $next} | steps($above + [$next]) end
        else .stage? | strings | {$name, stage: .} end;
    [$book.claims.chains[]? | .path as $path | .value | to_entries[] | .key as $name | try (.value |= (
        [{$name} | steps([$name]) | $book.records[.stage].notes.role // refused("chains.\(.name)"; "lays \(.stage), no stage of a header") | {role: (.[0].symbol | ltrimstr("material_role_")), width: .[1].value}] as $roles
        | ([$roles[] | select(.role == "substance")]) as $formed
        | {title: ($name | titled), family: ($path | family($book)), role: (if $formed == [] then $roles[-1].role else "substance" end), width: ($formed + $roles | map(.width) | max)} + (if type == "array" then {stages: .} else . end) | present
    )) catch {refused: located($book; "chains.\($name)")}]
    | {chains: (map(select(.refused == null)) | from_entries), faults: map(.refused | values)};

def extended($book): [[chains($book)], (select($book.enumerations.material_property != null) | [{state: "const material_texel unformed = material_texel_unformed();", channels: channels($book), colors: colors($book), deviations: deviations($book)}],
        attempted($book; null; {deliveries: deliveries($book), weights: weights($book), models: ($book.claims.models[0].value // {})}), attempted($book; null; pictures($book)))]
    | ([.[] | arrays[]] | add) + {faults: [.[] | arrays[].faults, objects.refused | values | arrays[], objects]};
