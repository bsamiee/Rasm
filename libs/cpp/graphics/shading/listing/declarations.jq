# --- [OPERATIONS] -----------------------------------------------------------------------

# --- [TEXT]

def octal: explode | reduce .[] as $digit (0; . * 8 + $digit - 48);

def decoded: gsub("\\\\(?<a>3[45]\\d)\\\\(?<b>2\\d\\d)\\\\(?<c>2\\d\\d)"; [((.a | octal) - 224) * 4096 + ((.b | octal) - 128) * 64 + (.c | octal) - 128] | implode)
    | gsub("\\\\(?<a>3[0-3]\\d)\\\\(?<b>2\\d\\d)"; [((.a | octal) - 192) * 64 + (.b | octal) - 128] | implode)
    | fromjson;

def titled: gsub("_"; " ") | (.[:1] | ascii_upcase) + .[1:];

# --- [ANNOTATIONS]

def constant: if .kind == "ConstantExpr" and (.inner[0] | (.kind | IN("FloatingLiteral", "UnaryOperator", "ParenExpr")) or (.kind == "BinaryOperator" and .type.qualType == "float")) then .inner[0] | constant
    elif .kind == "BinaryOperator" and (.type.qualType == "float") then .opcode as $opcode | (.inner | map(constant)) as [$left, $right]
        | if $left == null or $right == null then null elif $opcode == "*" then $left * $right elif $opcode == "/" then $left / $right elif $opcode == "+" then $left + $right else $left - $right end
    elif has("value") then .value | if test("inf"; "i") then null else tonumber end
    elif .opcode? == "-" then .inner[0] | constant | if . == null then null else -. end
    elif .inner then .inner[0] | constant
    else null end;

def argument: first(.. | objects | select(.kind == "StringLiteral") | .value | decoded)
    // (constant as $value | first(.. | objects | .referencedDecl? // empty | select(.kind == "EnumConstantDecl") | {symbol: .name, value: $value}) // {value: $value});

def annotations: [.inner[]? | select(.kind == "AnnotateAttr") | .inner | map(argument) | {key: .[0], value: .[1:]}] | from_entries;

# --- [DECLARATIONS]

def held: .type | ((.desugaredQualType | strings | select(startswith("struct ") or startswith("enum "))) // .qualType)
    | capture("^(?:const )?(?:enum |struct )?(?<type>[^*\\[(]+)(?<suffix>[^\\[(]*)(?:\\[(?<count>\\d+)\\])?")
    | {type: (.type | rtrim), pointer: (.suffix | indices("*") | length)} + ((.count | strings | {count: tonumber}) // {});

def declared($kind): [.inner[] | select(.kind == $kind and .name != null)];

def records: declared("RecordDecl") | INDEX(.name) | map_values(
    if .completeDefinition then {notes: annotations, fields: [.inner[]? | if .kind == "RecordDecl" and .tagUsed == "union" and .name == null then .inner[] | {either: true} + select(.kind == "FieldDecl") else . end | select(.kind == "FieldDecl" and .name != null) | {name, either, notes: annotations} + held]} else null end);

def enumerations: declared("EnumDecl") | INDEX(.name) | map_values(.name as $type | {
    underlying: .fixedUnderlyingType.qualType,
    flags: any(.inner[]?; .kind == "FlagEnumAttr"),
    cases: (reduce (.inner[]? | select(.kind == "EnumConstantDecl")) as $case ([]; . + [($case | annotations) as $notes | {
        name: ($case.name | ltrimstr("\($type)_")),
        symbol: $case.name,
        value: (first($case.inner[]? | select(.kind == "ConstantExpr") | .value | tonumber) // ((last.value // -1) + 1)),
        notes: $notes
    }]))
});

def functions($prefixes): INDEX(declared("FunctionDecl")[] | select(.storageClass != "static" and (.name as $name | any($prefixes[]; . as $prefix | $name | startswith($prefix)))); .name)
    | map_values({result: held, parameters: [.inner[]? | select(.kind == "ParmVarDecl") | {name} + held]});

def constants: declared("VarDecl") | map((.type.qualType | sub("^const "; "")) as $type | {type: $type, symbol: .name, name: (.name | ltrimstr("\($type)_")), source: annotations.source[0]})
    | group_by(.type) | map({key: .[0].type, value: (map({key: .symbol, value: {symbol, source}}) | from_entries)}) | from_entries;

def family($book): . as $path | first($book.packages[] | select(. as $package | $path | strings | startswith("\($package)/"))) // null | if . == null then null else . as $package
    | $path | ltrimstr("\($package)/") | split("/")[:-1] | join("/") | if . == "" then null else . end end;

# --- [MEMBERS]

def scalars($records; $enumerations):
    ($enumerations.parameter_scalar.cases | map({key: .notes.scalar[0], value: {scalar: .name, lane: .notes.scalar[0], lanes: 1}}) | from_entries) as $types
    | $types + (declared("TypedefDecl") | map(.name as $name | (.type | .desugaredQualType // .qualType) | capture("^(?<lane>.*) __attribute__\\(\\((?:__)?ext_vector_type(?:__)?\\((?<lanes>\\d+)\\)\\)\\)$")
            | $types[{"unsigned int": "uint32_t", int: "int32_t", "unsigned short": "uint16_t", "unsigned char": "uint8_t"}[.lane] // .lane] as $lane | select($lane != null) | {key: $name, value: ($lane + {lanes: (.lanes | tonumber)})}) | from_entries)
        + ($records | with_entries(select(.key | test("^(packed|simd)_")) | .value.fields[0].type as $lane
        | select($lane != null and $types[$lane] != null and all(.value.fields[]; .type == $lane and .pointer == 0 and .count == null))
        | .value |= ($types[$lane] + {lanes: (.fields | length)})));

def whole($scalar): if $scalar == null then {} else {
    uint8: {least: 0, most: 255}, uint16: {least: 0, most: 65535}, uint32: {least: 0, most: 4294967295}, int32: {least: -2147483648, most: 2147483647}
}[$scalar] // {} end;

def meaning: .meaning[0] // .parameter[3] // .color[3] // .share[0] // .seed[0] // .entry[1] // .surface[0] // .word[0] // .supplied[0] // .field[0] // "";

def subject: .subject[0].symbol // null | if . == null then null else ltrimstr("parameter_subject_") end;

def limits($scalar): if .share != null then {least: 0, most: null} else (.parameter // .color) as $limits
    | if $limits == null then whole($scalar) else {unit: $limits[0].value, least: $limits[1].value, most: $limits[2].value} end
        + (if .usual == null then {} else {usual_least: .usual[0].value, usual_most: .usual[1].value} end) end;

def member($records; $enumerations; $scalars; $fields): .name as $name | .notes as $notes | .type as $type | $records[$type] as $record | $enumerations[$type] as $enum | $scalars[$type] as $scalar
    | (if .either then first($fields[] | .name as $choice | $enumerations[.type].cases[]? | select(.name == $name) | {path: $choice, case: $name}) // error("shares its memory, and no choice of the record names it") else null end) as $when
    | {title: ($notes.title[0] // (.name | titled)), meaning: ($notes | meaning), subject: ($notes | subject), count, type, when: $when} + (
        if $record.notes.slot != null then ($notes | limits(null)) + {
            kind: $record.notes.slot[0], input: ($notes.follows | if . == null then null else {unit: .[0].value, least: .[1].value, most: .[2].value} end), lanes: (if $record.notes.slot[0] | IN("guide", "response") then if $notes.color != null then 3 else 1 end else null end),
            part: (if $record.notes.slot[0] == "rows" then first($record.fields[] | select(.pointer == 1) | .type) else null end)}
        elif $enum != null then ($scalars[$enum.underlying // ""] // error("\($type) states no underlying type")) + {kind: "choice", enumeration: $type, flags: (if $enum.flags then true else null end), cases: $enum.cases}
        elif $scalar != null then $scalar + ($notes | limits($scalar.scalar)) + {
            kind: (if $notes.color != null then "color" elif $notes.field != null then "field" else "number" end), lane_names: $notes.lanes, share: ($notes.share | if . then true else null end), seed: ($notes.seed | if . then true else null end),
            per_piece: ($notes.per_piece | if . then true else null end), names: (if $notes.surface != null then "surface" elif $notes.word != null then "word" else $notes.entry[0] end)}
            | if .scalar == "float32" and .least == null and .most == null and ($notes | .parameter // .color // .share // .supplied) == null then error("states no limits") else . end
        elif $record != null then {kind: "part", part: $type}
        else error("holds a \($type), which has no complete declaration") end)
    + (if $notes.supplied != null then {supplied: true} else {} end);

def homes($homes): $homes / "\n" | map(capture("^(?<value>.*):\\} (?<key>\\w+);$")) | from_entries;

def book($documents; $homes; $packages; $calls): ($packages / "\n" | map(select(. != ""))) as $packages | records as $records | enumerations as $enumerations | scalars($records; $enumerations) as $scalars | {
    records: $records,
    enumerations: $enumerations,
    scalars: $scalars,
    constants: constants,
    operations: [declared("FunctionDecl")[].name],
    codes: [$enumerations.parameter_unit.cases[].notes.ucum[0]],
    homes: homes($homes),
    package: $packages[0],
    packages: $packages,
    calls: ($calls / "\n" | map(select(. != "") | capture("\\((?<key>\\w+), ?(?<value>.*)\\)$") | .value |= [scan("::(\\w+)")[]]) | from_entries),
    synonyms: ($documents | map(.content.synonyms // {}) | add // {}),
    documents: (reduce $documents[].content as $document ({}; . * $document) | with_entries(select($records[.key] != null)))
} | .fields = (reduce ([.documents | keys_unsorted[]] | unique[]) as $name ({}; def reached($name): if has($name) then . else ($records[$name] // error("\($name) has no complete declaration")) as $record
        | ([$record.fields[] | select(.name != "reserved") | . as $field | select(.pointer == 0)
            | {key: .name, value: (try member($records; $enumerations; $scalars; $record.fields) catch error("\($name).\($field.name) \(.)"))}] | from_entries) as $members
        | .[$name] = $members | reduce ($members[] | .part // empty) as $part (.; reached($part)) end; reached($name)));
