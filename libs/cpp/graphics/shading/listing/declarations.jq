# --- [OPERATIONS] -----------------------------------------------------------------------

# --- [TEXT]

def octal: explode | reduce .[] as $digit (0; . * 8 + $digit - 48);

def decoded: gsub("\\\\(?<a>3[45]\\d)\\\\(?<b>2\\d\\d)\\\\(?<c>2\\d\\d)"; [((.a | octal) - 224) * 4096 + ((.b | octal) - 128) * 64 + (.c | octal) - 128] | implode)
    | gsub("\\\\(?<a>3[0-3]\\d)\\\\(?<b>2\\d\\d)"; [((.a | octal) - 192) * 64 + (.b | octal) - 128] | implode)
    | fromjson;

def short($type): ltrimstr("\($type | ascii_downcase)_");

def titled: gsub("_"; " ") | (.[:1] | ascii_upcase) + .[1:];

def present: with_entries(select(.value != null));

def measure: {measured: "NUMBER(\(.))"};

def measured($type): if . == null then null elif $type == "float32" then {measured: "FLOAT(\(.))"} else . end;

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

def held: .type | if .desugaredQualType // .qualType | test("\\([*^]") then {type: "void", pointer: 1} else ((.desugaredQualType | strings | select(startswith("struct ") or startswith("enum "))) // .qualType)
    | capture("^(?:const )?(?:enum |struct )?(?<type>[^*\\[(]+)(?<suffix>[^\\[(]*)(?:\\[(?<count>\\d+)\\])?")
    | {type: (.type | rtrim), pointer: (.suffix | indices("*") | length)} + ((.count | strings | {count: tonumber}) // {}) end;

def declared($kind): [.inner[] | select(.kind == $kind and .name != null)];

def records: declared("RecordDecl") | INDEX(.name) | map_values(
    if .completeDefinition then {notes: annotations, fields: [.inner[]? | if .kind == "RecordDecl" and .tagUsed == "union" and .name == null then .inner[] | {either: true} + select(.kind == "FieldDecl") else . end | select(.kind == "FieldDecl" and .name != null) | {name, either, line: (.loc | .line // .expansionLoc.line), notes: annotations} + held]} else null end);

def enumerations: declared("EnumDecl") | INDEX(.name) | map_values(.name as $type | {
    underlying: (.fixedUnderlyingType.qualType // "uint32_t"),
    notes: annotations,
    flags: any(.inner[]?; .kind == "FlagEnumAttr"),
    cases: (reduce (.inner[]? | select(.kind == "EnumConstantDecl")) as $case ([]; . + [($case | annotations) as $notes | {
        name: ($case.name | short($type)),
        symbol: $case.name,
        value: (first($case.inner[]? | select(.kind == "ConstantExpr") | .value | tonumber) // ((last.value // -1) + 1)),
        notes: $notes
    }]))
});

def kinds($book): [.inner[] | select(.kind == "EnumDecl" and .name == null) | .inner[]? | select(.kind == "EnumConstantDecl") | {value: (first(.inner[]? | select(.kind == "ConstantExpr") | .value | tonumber) // null), notes: annotations}] as $added
    | $book.enumerations | .field_kind.cases += $added | map_values([.cases[]? | select(.notes.record != null) | {key: .notes.record[0], value}] | from_entries | select(. != {}));

def functions($prefixes): INDEX(declared("FunctionDecl")[] | select(.storageClass != "static" and (.name as $name | any($prefixes[]; . as $prefix | $name | startswith($prefix)))); .name)
    | map_values({result: held, parameters: [.inner[]? | select(.kind == "ParmVarDecl") | {name} + held]});

def constants: declared("VarDecl") | map((.type.qualType | sub("^const "; "")) as $type | {type: $type, symbol: .name, source: annotations.source[0]})
    | group_by(.type) | map({key: .[0].type, value: (map({key: .symbol, value: {symbol, source}}) | from_entries)}) | from_entries;

def owned($own): . as $path | any($own[]; . as $package | $path | strings | . == $package or sub("\\.json$"; ".h") == $package or startswith("\($package)/"));

def family($book): . as $path | first($book.packages[] | select(. as $package | $path | strings | startswith("\($package)/"))) // null | if . == null then null else . as $package
    | $path | ltrimstr("\($package)/") | split("/")[:-1] | join("/") | if . == "" then null else . end end;

# --- [FAULTS]

def refused($place; $why): error("\($place) \($why)");

def located($book; $place): . as $what | first((capture("^(?<place>\\w+(\\.[^ .]+)?)").place, $place) as $at | $book.stated[$at, ($at | split(".")[0])] | values) // {} | {path, line, $what};

def accepted($own; faults): ([faults] | unique | map(.severity = if .path == null or (.path | owned($own)) then "error" else "warning" end)
    | (map("\(.path // "listing.jq"):\(.line // 1): \(.severity): \(.what)\n") | add // "") as $told | if any(.[]; .severity == "error") then $told | halt_error else $told | stderr | empty end), .;

# --- [MEMBERS]

def scalars($records; $enumerations):
    ($enumerations.parameter_scalar.cases | map({key: .notes.scalar[0], value: {scalar: .name, lane: .notes.scalar[0], lanes: 1}}) | from_entries) as $types
    | $types + (declared("TypedefDecl") | map(.name as $name | (.type | .desugaredQualType // .qualType) | capture("^(?<lane>.*) __attribute__\\(\\((?:__)?ext_vector_type(?:__)?\\((?<lanes>\\d+)\\)\\)\\)$")
            | .lanes as $count | $types[{"unsigned int": "uint32_t", int: "int32_t", "unsigned short": "uint16_t", "unsigned char": "uint8_t"}[.lane] // .lane] // {lane} | {key: $name, value: (. + {lanes: ($count | tonumber)})}) | from_entries)
        + ($records | with_entries(select(.key | test("^(packed|simd)_")) | .value.fields[0].type as $lane
        | select($lane != null and $types[$lane] != null and all(.value.fields[]; .type == $lane and .pointer == 0 and .count == null))
        | .value |= ($types[$lane] + {lanes: (.fields | length)})));

def whole: {uint8: {least: 0, most: 255}, uint16: {least: 0, most: 65535}, uint32: {least: 0, most: 4294967295}, int32: {least: -2147483648, most: 2147483647}};

def meaning: .meaning[0] // .parameter[3] // .color[3] // .share[0] // .seed[0] // .entry[1] // .surface[0] // .word[0] // .supplied[0] // .field[0] // null | if . == "" then null else . end;

def subject: .subject[0].symbol // null | if . == null then null else ltrimstr("parameter_subject_") end;

def limits($codes; $scalar): (.parameter // .color) as $limits
    | if .share != null then {least: 0} elif $limits == null then whole[$scalar // ""] // {} else ($limits[0] | objects | {unit: .value, code: $codes[.value]}) // {} | .least = $limits[1].value | .most = $limits[2].value end
        + (.usual | if . == null then {} else {usual_least: .[0].value, usual_most: .[1].value} end);

def bare: all(.[]; .notes == {});

def member($book; $fields; $held): ($held and ($fields | bare)) as $operands | .name as $name | .notes as $notes | .type as $type | $book.records[$type] as $record | $book.enumerations[$type] as $enum | $book.scalars[$enum.underlying? // $type] as $scalar
    | {title: ($notes.title[0] // (.name | titled)), meaning: ($notes | meaning), subject: ($notes | subject), count, type, counts: $notes.counts[0],
        when: (if .either then first($fields[] | .name as $choice | $book.enumerations[.type].cases[]? | select(.name == $name) | {path: $choice, case: $name}) // error("shares its memory, and no choice of the record names it") else null end)}
    + ($notes | {supplied, share, seed, per_piece, per_surface} | map_values(values | true)) + (if .pointer == 1 or $enum != null then {} else $notes | limits($book.codes; $scalar.scalar) end) + (
        if .pointer == 1 then {kind: "rows", part: $type, count: (if .listed then null else 1 end), pointer: true}
        elif $record.notes.slot != null then $record.notes.slot[0] as $slot | {
            kind: $slot, input: ($notes.follows | if . == null then null else {unit: .[0].value, code: $book.codes[.[0].value], least: .[1].value, most: .[2].value} | present end), lanes: (if $slot | IN("guide", "response") then if $notes.color != null then 3 else 1 end else null end),
            part: (if $slot == "rows" then first($record.fields[] | select(.pointer == 1) | .type) else null end)}
        elif ($record.fields // [] | map(.type)) == ["uint64_t"] then {kind: "picture"}
        elif $enum != null then $scalar + {kind: "choice", enumeration: $type, flags: (if $enum.flags then true else null end), cases: $enum.cases}
        elif $scalar.scalar != null then $scalar + {part: $notes.entry[0], lane_names: $notes.lanes, kind: (first("color", "field", "surface", "word", "entry" | select($notes[.] != null)) // "number")}
        elif $record != null then {kind: "part", part: $type}
        else error("holds a \($type), neither a scalar of parameter.h nor a record declared in full") end)
    | .subject //= (if .kind == "color" then "color" elif .seed then "variation" else null end) | del(.lane)
    | .refused = (if $name == "base" and ($operands or .supplied | not) then "has the name by which a look says what it stands on, so no look could state it"
        elif ($notes.parameter[0] | type) == "string" then "names its unit by text, and takes a parameter_unit"
        elif .scalar == "float32" and ([$notes[("parameter", "color", "share", "supplied")] | values] == []) and ($operands | not) then "states no limits"
        elif .kind == "part" and $notes == {} and ($operands | not) and ($record.fields | bare and any(.[]; $book.scalars[.type].scalar == "float32")) then "holds bare numbers and states no meaning"
        else null end) | present;

def paths: split("\n") - [""];

def places($places): reduce ($places / "\n" | .[] | capture("^(?<path>.*?):(?<line>\\d+):(?:.*\\} (?<type>\\w+);|(?<indent> +)\"(?<key>[^\"]+)\".*)$")) as $place ({homes: {}, lines: {}};
    if $place.type != null then .homes[$place.type] = $place.path
    else (if $place.indent | length == 4 then .key = $place.key else . end) | .lines[$place.path][if $place.indent | length == 4 then .key else "\(.key).\($place.key)" end] = $place.line end);

def stated_at($documents; $lines): reduce ($documents[] | .path as $path | .content | to_entries[] | .key as $record | ($record, (.value | objects | keys[] | "\($record).\(.)")) | {key: ., $path, line: ($lines[$path][.] // $lines[$path][$record] // 1)}) as $stated ({}; .[$stated.key] = ($stated | {path, line}));

def book($given; joined; claimed): ($given.own | paths) as $own | records as $records | enumerations as $enumerations | places($given.places) as $places
| ($places.homes | map({key: ., value: true}) | from_entries) as $headers
| ($given.documents | map(select($headers[.path | sub("\\.json$"; ".h")] or any(.content | keys[]; $records[.] != null or IN(claimed[]))))) as $documents | {
    $own, $records, $enumerations, scalars: scalars($records; $enumerations), constants: constants, codes: [$enumerations.parameter_unit.cases[].notes.ucum[0]],
    operations: [declared("FunctionDecl")[].name],
    homes: $places.homes,
    stated: stated_at($documents; $places.lines),
    chosen: (reduce ($documents[] | select(.path | owned($own)) | .content | to_entries[]) as $stated ({}; .[$stated.key] += ($stated.value | keys? // []))),
    packages: ($given.packages | paths),
    calls: ($given.calls | paths | map(capture("\\((?<key>\\w+), ?(?<value>.*)\\)$") | .value |= [scan("::(\\w+)")[]]) | from_entries),
    synonyms: ($documents | map(.content.synonyms // {}) | add // {}),
    claims: (reduce ($documents[] | .path as $path | .content | to_entries[] | select(.key | IN(claimed[])) | {key, $path, value}) as $claim ({}; .[$claim.key] += [$claim])),
    documents: (reduce $documents[].content as $document ({}; . * $document) | with_entries(select($records[.key] != null)))
} | . as $book | .fields = (
    def members($name; $supplied): ($records[$name] // error("\($name) has no complete declaration")) as $record
        | [$record.fields[] | . as $field | [$book.documents[$name] // {} | .[] | objects | .[$field.name] | values] as $stated | .listed = any($stated[]; type == "array")
            | select(.name != "reserved" and (.type | IN("uint64_t", "size_t", "double") | not) and (.pointer == 0 or (.pointer == 1 and $records[.type] != null and $stated != []))) | (if $supplied then .notes.supplied //= [""] else . end)
            | {key: .name, value: (try member($book; $record.fields; $book.documents[$name] == null) catch {refused: .} | if .refused then .refused = {path: $book.homes[$name], line: $field.line, what: "\($name).\($field.name) \(.refused)"} else . end)}] | from_entries;
    def reached($name; $supplied): if has($name) then . else members($name; $supplied) as $members
        | .[$name] = $members | reduce (($members[] | select(.kind != "entry" and ($supplied or (.supplied | not))) | .part // empty), ($book.documents[$name] // {} | .. | objects | .stage? | strings | select($records[.] != null))) as $part (.; reached($part; $supplied)) end;
    (reduce ($records | to_entries[] | select(.value != null and ($book.chosen[.key] != null or ({name: .key, notes: .value.notes, $enumerations} | joined))) | .key) as $name ({}; reached($name; false)))
    | reduce ([.[][] | select(.supplied) | .part // empty] | unique[]) as $part (.; reached($part; true)))
    | .faults = [(.fields[][] | .refused // empty), ($book.chosen | keys[] | select(IN("$schema", "synonyms", claimed[]) or $records[.] != null | not) | $book.stated[.] + {what: "\(.) names no record of the headers beside it"})]
    | .fields[] |= with_entries(select(.value.kind != null) | del(.value.refused));

# --- [INTERFACE]

def interface($book; $prefixes; $roots; $named): functions($prefixes) as $functions | kinds($book) as $kinds | [$prefixes[] | "\(.)interface"] as $tables
    | def vector: ($book.scalars[.].lanes // 1) > 1 and $book.records[.] == null;
      def members: .[] | select(IN($tables[]) | not) | $book.records[.]?.fields[]?;
      def held: [members | .type, .notes.record[0], ($kinds[.notes.kinds[0]? // ""]? // {} | keys[]) | values];
      def lanes: . as $record | $book.scalars[$record] as $scalar | {size: ("sizeof(\($record))" | measure), alignment: ("alignof(\($record))" | measure),
          fields: [range($scalar.lanes) | {name: (["x", "y", "z", "w"][.] // "s\(.)"), offset: ("\(.) * sizeof(\($scalar.lane))" | measure), kind: "field", type: $scalar.lane, pointer: 0, count: 1}]};
      def layout: . as $record | (first($prefixes[] | select("\(.)interface" == $record)) // null) as $table | if $book.records[$record] == null then {} else {
          size: ("sizeof(\($record))" | measure), alignment: ("alignof(\($record))" | measure),
          fields: [$book.records[$record].fields | to_entries[] | .key as $index | .value
              | {name, offset: ((if $book.scalars[$record] != null then "\($index) * sizeof(\(.type))" else "offsetof(\($record), \(.name))" end) | measure)}
                + (if $table != null then {kind: "function"} + ($functions["\($table)\(.name)"] // error("no declaration for \($table)\(.name)"))
                   else {kind: "field", type, pointer, count: (.count // 1), record: .notes.record[0], kinds: .notes.kinds[0]} | present end)]
      } end;
      ([$functions[] | (.result, .parameters[]) | .type] + ([$roots[], ($kinds[$named[]] // {} | keys[])] | map(select($book.records[.] != null))) | unique | until(held - . == []; . + held | unique)) as $reached
    | ($named + [$reached | members | .notes.kinds[0] | values] | unique) as $enumerated
    | if $reached == [] then {} else {interface: {
        digest: $book.digest,
        functions: ($functions | with_entries(.key as $name | .value += ("\($name | rtrimstr("_plan"))_role" as $role | if ($name | endswith("_plan")) and $book.enumerations[$role] != null then {roles: $role} else {} end))),
        records: ($reached | map(select(vector) | {key: ., value: lanes}) + map(select(in($book.records)) | {key: ., value: layout}) | from_entries),
        scalars: (($reached | map(select(vector | not))) + ($reached | map(select(vector) | $book.scalars[.].lane)) | unique - ($book.records | keys) - ["void", "char", "bool", "size_t"] | map({key: ., value: {measured: "SCALAR_TYPE(\(.))"}}) | from_entries),
        kinds: ($kinds | with_entries(select(IN(.key; $enumerated[])))),
        cases: ($reached + $enumerated + [$functions | keys[] | "\(rtrimstr("_plan"))_role"] | unique | map(select(in($book.enumerations)) | . as $enum | {
            key: $enum, value: ($book.enumerations[$enum].cases | map({key: (.notes.ucum[0] // .name), value}) | from_entries)}) | from_entries)
    }} end;
