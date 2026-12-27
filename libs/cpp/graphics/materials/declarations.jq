def octal: explode | reduce .[] as $digit (0; . * 8 + $digit - 48);

def decoded: gsub("\\\\(?<a>3[45]\\d)\\\\(?<b>2\\d\\d)\\\\(?<c>2\\d\\d)"; [((.a | octal) - 224) * 4096 + ((.b | octal) - 128) * 64 + (.c | octal) - 128] | implode)
    | gsub("\\\\(?<a>3[0-3]\\d)\\\\(?<b>2\\d\\d)"; [((.a | octal) - 192) * 64 + (.b | octal) - 128] | implode)
    | fromjson;

def literal: first(.. | objects | select(.kind == "StringLiteral") | .value | decoded);

def constant: if .kind == "ConstantExpr" and (.inner[0].kind | IN("FloatingLiteral", "UnaryOperator", "ParenExpr")) then .inner[0] | constant
    elif has("value") then .value | if test("inf"; "i") then null else tonumber end
    elif .opcode? == "-" then .inner[0] | constant | if . == null then null else -. end
    elif .inner then .inner[0] | constant
    else null end;

def annotations($count): [.inner[]? | select(.kind == "AnnotateAttr") | .inner | select(length == $count)] | first;

def held: .type | ((.desugaredQualType | strings | select(startswith("struct ") or startswith("enum "))) // .qualType)
    | capture("^(?:const )?(?:enum |struct )?(?<type>[^*\\[(]+)(?<suffix>[^\\[(]*)(?:\\[(?<count>\\d+)\\])?")
    | {type: (.type | rtrim), pointer: (.suffix | indices("*") | length)} + ((.count | strings | {count: tonumber}) // {});

def declared($kind): [.inner[] | select(.kind == $kind and .name != null)];

def records: declared("RecordDecl") | INDEX(.name) | map_values(
    if .completeDefinition then [.inner[]? | select(.kind == "FieldDecl") | {name, inner} + held] else null end);

def roles($enumerations): ($enumerations.material_role.cases // [] | INDEX(.symbol)) as $names
    | declared("RecordDecl") | map(select(.completeDefinition) | annotations(2) as $role | select($role != null)
        | first($role[0] | .. | objects | .referencedDecl | select(.kind == "EnumConstantDecl") | .name) as $symbol
        | {key: .name, value: {role: $names[$symbol].name, width: ($role[1] | constant)}}) | from_entries;

def member($type): .symbol = .name | .name |= ltrimstr("\($type)_");

def enumerations: declared("EnumDecl") | INDEX(.name) | map_values(.name as $type | {
    underlying: .fixedUnderlyingType.qualType,
    flags: any(.inner[]?; .kind == "FlagEnumAttr"),
    extensible: any(.inner[]?; .kind == "EnumExtensibilityAttr"),
    cases: [.inner[]? | select(.kind == "EnumConstantDecl") | {name, inner} | member($type)]
});

def scalars($records; $enumerations):
    ($enumerations.material_scalar.cases | map((annotations(1) | .[0] | literal) as $lane
        | {key: $lane, value: {scalar: .name, lane: $lane, lanes: 1}}) | from_entries) as $types
    | $types + ($records | with_entries(select(.key | test("^(packed|simd)_")) | .value[0].type as $lane
        | select($lane != null and $types[$lane] != null and all(.value[]; .type == $lane and .pointer == 0 and .count == null))
        | .value |= ($types[$lane] + {lanes: length, components: map(.name)})));

def presets: declared("VarDecl") | map({name, type: (.type.qualType | sub("^const "; ""))} + (annotations(1) | if . == null then {} else {source: (.[0] | literal)} end) | member(.type));

def functions: INDEX(declared("FunctionDecl")[] | select(.storageClass != "static" and (.name | startswith("material_"))); .name | ltrimstr("material_"))
    | map_values({result: held, parameters: [.inner[]? | select(.kind == "ParmVarDecl") | {name} + held]});

def interface($records; $functions):
    def members: [.[] | select(. != "material_interface") | $records[.][]? | .type];
    [$functions[] | (.result, .parameters[]) | .type] | unique | until((members - .) == []; . + members | unique);

def meaning: (annotations(5) // annotations(4) // annotations(1)) as $words | if $words == null then "" else $words | map(select(.. | objects | .kind == "StringLiteral")) | last | literal end;

def fields($enumerations; $scalars): map_values(arrays | map(select(.name != null and .name != "reserved")
    | (annotations(5) // annotations(4)) as $limits | $scalars[.type] as $scalar | {key: .name, value: (
        {type, meaning: meaning, count}
        + if $scalar != null then {scalar: $scalar.scalar, lanes: ($scalar.lanes * (.count // 1)), least: ($limits | if . == null then null else .[1] | constant end), most: ($limits | if . == null then null else .[2] | constant end)}
          elif $enumerations[.type] != null then {cases: ($enumerations[.type].cases | INDEX(.name) | map_values(.symbol))}
          else {} end)}) | from_entries);

def book($records; $enumerations): scalars($records; $enumerations) as $scalars | {
    scalars: $scalars,
    fields: ($records | fields($enumerations; $scalars)),
    constants: (presets | group_by(.type) | map({key: .[0].type, value: INDEX(.symbol)}) | from_entries),
    documents: (reduce inputs as $document ({}; . * $document) | with_entries(select($records[.key] != null)))
};
