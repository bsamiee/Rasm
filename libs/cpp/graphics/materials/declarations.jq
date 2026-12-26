def words: split("_") | map(select(. != ""));

def pascal: words | map((.[:1] | ascii_upcase) + .[1:]) | add;

def camel: pascal | (.[:1] | ascii_downcase) + .[1:];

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

def scalars: {
    char: ["char", 1], void: ["void", 1], size_t: ["size", 1], float: ["float32", 1], double: ["float64", 1], uint64_t: ["uint64", 1],
    uint32_t: ["uint32", 1], int32_t: ["int32", 1], uint16_t: ["uint16", 1], uint8_t: ["uint8", 1],
    packed_float2: ["float32", 2], packed_float3: ["float32", 3], packed_float4: ["float32", 4], metal_packed_quaternion: ["float32", 4], simd_float2: ["float32", 2], simd_float4: ["float32", 4]
};

def held: .type.qualType | if test("\\(\\s*\\*") then {name: "void", pointer: "*"}
    else capture("^(?:const )?(?:enum |struct )?(?<name>\\w+)\\s*(?<pointer>\\*)?[^\\[]*(?:\\[(?<count>\\d+)\\])?$") end;

def declared($kind): [.inner[] | select(.kind == $kind and .name != null)];

def records: declared("RecordDecl") | map(select(.completeDefinition) | {key: .name, value: [.inner[]? | select(.kind == "FieldDecl")]}) | from_entries;

def roles: declared("RecordDecl") | map(select(.completeDefinition) | {key: .name, value: annotations(2)} | select(.value != null)) | from_entries;

def enumerations: declared("EnumDecl") | map({key: .name, value: [.inner[]? | select(.kind == "EnumConstantDecl")]}) | from_entries;

def presets: declared("VarDecl") | map({name, type: (.type.qualType | sub("^const "; ""))} + (annotations(1) | if . == null then {} else {source: (.[0] | literal)} end));

def interface($records): [declared("FunctionDecl")[] | select(.storageClass != "static" and (.name | startswith("material_"))) | (., (.inner[]? | select(.kind == "ParmVarDecl"))) | held.name] | unique
    | until(. as $names | ([.[] | $records[.] // [] | .[] | held.name] - $names) == []; . + [.[] | $records[.] // [] | .[] | held.name] | unique);

def meaning: (annotations(5) // annotations(4) // annotations(1)) as $words | if $words == null then "" else $words | map(select(.. | objects | .kind == "StringLiteral")) | last | literal end;

def range_of: {uint32: 4294967295, uint16: 65535, uint8: 255, int32: 2147483647}[. // ""] as $most | if $most == null then {} else {least: (if . == "int32" then -1 - $most else 0 end), most: $most} end;

def fields: records as $records | enumerations as $enumerations | scalars as $scalars | $records | map_values(map(select(.name != null and .name != "reserved")
    | held as $held | (annotations(5) // annotations(4)) as $limits | $scalars[$held.name] as $scalar | {key: .name, value: (
        {type: $held.name, meaning: meaning, count: ($held.count | if . == null then null else tonumber end)}
        + if $scalar != null then {scalar: $scalar[0], lanes: ($scalar[1] * ($held.count // "1" | tonumber)), least: ($limits | if . == null then null else .[1] | constant end), most: ($limits | if . == null then null else .[2] | constant end)}
          elif $enumerations[$held.name] != null then {cases: ($enumerations[$held.name] | map(.name | ltrimstr("\($held.name)_")))}
          else {} end)}) | from_entries);

def book($documents): {fields: fields, constants: (presets | group_by(.type) | map({key: .[0].type, value: (map({key: .name, value: {source}}) | from_entries)}) | from_entries), documents: (reduce $documents[] as $document ({}; . * $document))};
