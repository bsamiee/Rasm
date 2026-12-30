# --- [OPERATIONS] -----------------------------------------------------------------------

# --- [TEXT]

def octal: explode | reduce .[] as $digit (0; . * 8 + $digit - 48);

def decoded: gsub("\\\\(?<a>3[45]\\d)\\\\(?<b>2\\d\\d)\\\\(?<c>2\\d\\d)"; [((.a | octal) - 224) * 4096 + ((.b | octal) - 128) * 64 + (.c | octal) - 128] | implode)
    | gsub("\\\\(?<a>3[0-3]\\d)\\\\(?<b>2\\d\\d)"; [((.a | octal) - 192) * 64 + (.b | octal) - 128] | implode)
    | fromjson;

def short($type): ltrimstr("\($type | ascii_downcase)_");

def titled: gsub("_"; " ") | (.[:1] | ascii_upcase) + .[1:];

def paths: split("\n") - [""];

def present: with_entries(select(.value != null));

# --- [NUMBERS]

def measure: {measured: "NUMBER(\(.))"};

def stored($scalar): {float32: [24, -125], float16: [11, -13]}[$scalar] as [$digits, $least]
    | if . == 0 or isinfinite then . else pow(2; ([frexp[1], $least] | max) - $digits) as $step | (. / $step | nearbyint) * $step end;

def shortest($scalar): if type != "number" or ($scalar | startswith("float") | not) then . else stored($scalar) as $held
    | if $held == 0 or ($held | isinfinite) then $held + 0 else ($held | fabs | log10 | floor) as $power
        | first(range(9) as $digits | ($power - $digits) as $place | "\($held * pow(10; -$place) | nearbyint)e\($place)" | tonumber + 0 | select(stored($scalar) == $held)) // $held end end;

def whole: capture("^(?<sign>u?)int(?<bits>\\d+)$") | pow(2; .bits | tonumber) as $span | if .sign == "u" then {least: 0, most: ($span - 1)} else {least: (-$span / 2), most: ($span / 2 - 1)} end;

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

def numbered: reduce (.inner[]? | select(.kind == "EnumConstantDecl")) as $case ([]; . + [$case | [.inner[]? | select(.kind | endswith("Attr") | not) | .. | objects] as $stated | {
        symbol: .name, notes: annotations, value: first($stated[] | select(.kind == "ConstantExpr") | .value | tonumber) // null, after: first($stated[] | .referencedDecl?.name | values) // null}]
    | .[-1].value //= (.[-2].value // -1) + 1);

def enumerations: declared("EnumDecl") | INDEX(.name) | map_values(.name as $type
    | {underlying: (.fixedUnderlyingType.qualType // "uint32_t"), notes: annotations, flags: any(.inner[]?; .kind == "FlagEnumAttr"), cases: (numbered | map({name: (.symbol | short($type))} + .))});

def kinds($enumerations): ($enumerations | to_entries | map(.key as $enum | .value.cases[] | {key: .symbol, value: $enum}) | from_entries) as $owner
    | reduce (.inner[] | select(.kind == "EnumDecl" and .name == null) | numbered[] | select(.notes.record != null and $owner[.after // ""] != null)) as $case
        ($enumerations | map_values([.cases[] | select(.notes.record != null) | {key: .notes.record[0], value}] | from_entries); .[$owner[$case.after]][$case.notes.record[0]] = $case.value)
    | with_entries(select(.value != {}));

def functions: INDEX(declared("FunctionDecl")[] | select(.storageClass != "static"); .name) | map_values({result: held, parameters: [.inner[]? | select(.kind == "ParmVarDecl") | {name} + held], roles: annotations.record[0]} | present);

def constants: declared("VarDecl") | map(select(annotations.look == null) | (.type.qualType | sub("^const "; "")) as $type | {type: $type, symbol: .name, source: annotations.source[0]})
    | group_by(.type) | map({key: .[0].type, value: (map({key: .symbol, value: {symbol, source}}) | from_entries)}) | from_entries;

def scalars($records; $enumerations): ($enumerations.parameter_scalar.cases | map({key: .notes.scalar[0], value: {scalar: .name, lane: .notes.scalar[0], lanes: 1}}) | from_entries) as $types
    | (declared("TypedefDecl") | map({name, spelled: (.type | .desugaredQualType // .qualType)})) as $names
    | ($types + ($names | map(select($types[.name] != null) | {key: .spelled, value: $types[.name]}) | from_entries)) as $spelled
    | $types + ($names | map(.name as $name | .spelled | capture("^(?<lane>.*) __attribute__\\(\\((?:__)?ext_vector_type(?:__)?\\((?<lanes>\\d+)\\)\\)\\)$") | {key: $name, value: (($spelled[.lane] // {lane}) + {lanes: (.lanes | tonumber)})}) | from_entries)
        + ($records | with_entries(select(.key | test("^(packed|simd)_")) | .value.fields[0].type as $lane
        | select($types[$lane // ""] != null and all(.value.fields[]; .type == $lane and .pointer == 0 and .count == null)) | .value |= ($types[$lane] + {lanes: (.fields | length)})));

def declarations($included; $files; $homes): records as $records
    | def stated: (.stated_by as [$record, $member] | first($records[$record // ""].fields[]? | select(.name == $member).notes) // {}) + .;
    (enumerations | map_values(.cases[].notes |= stated)) as $enumerations | {
    included: ($included | paths), files: ($files | paths), homes: ($homes | paths | map(capture("^(?<path>.*?):(?<line>\\d+):.*\\} ?(?<type>\\w+)") | {key: .type, value: {path, line: (.line | tonumber)}}) | from_entries),
    $records, $enumerations, kinds: kinds($enumerations), scalars: scalars($records; $enumerations), constants: constants, functions: functions, operations: [declared("FunctionDecl")[].name]
};

# --- [DOCUMENTS]

def documents: reduce inputs as $event ([]; input_filename as $path | input_line_number as $line | $event[0] as $at
    | (if .[-1].path == $path then . else . + [{$path, content: {}, lines: {}, closed: {}, twice: []}] end) | (length - 1) as $own
    | if $event | length == 2 then (if getpath([$own, "lines"] + $at) == null then . else .[$own].twice += [$line] end) | setpath([$own, "content"] + $at; $event[1]) | setpath([$own, "lines"] + $at; $line)
      else ($at[:-1] | tojson) as $closed | if .[$own].closed[$closed] then .[$own].twice += [$line] else setpath([$own, "closed", $closed]; true) end end)
    | map(del(.closed) | .path |= gsub("\\\\"; "/"));

def unread: reduce inputs as $line ({}; .[input_filename] += [$line]) | to_entries[] | .key as $path | .value | join("\n")
    | try (fromjson | empty) catch ((capture("^(?<what>.*?) at line (?<line>\\d+)") // {what: ., line: 1}) | "\($path):\(.line): error: \(.what)");

# --- [PLACES]

def relative: . as $path | if . == null then null else first($ARGS.named.roots | paths | sort_by(-length)[] | select(. as $root | $path | startswith("\($root)/")) | $path[length + 1:]) // $path end;

def owned($own): . as $path | any($own[]; . as $package | $path | strings | . == $package or sub("\\.json$"; ".h") == $package or startswith("\($package)/"));

def family($book): . as $path | first($book.packages[] | select(. as $package | $path | strings | startswith("\($package)/"))) // null | if . == null then null else . as $package
    | $path | ltrimstr("\($package)/") | split("/")[:-1] | join("/") | if . == "" then null else . end end;

# --- [FAULTS]

def refused($place; $why): error({at: $place, what: "\($place) \($why)"});

def steps: [scan("[^.\\[\\]]+|\\[\\d+\\]") | if startswith("[") then .[1:-1] | tonumber else . end];

def located($book; $place): (objects // {at: (scan("^\\S+")), what: .}) as {$at, $what} | first(($at, $place // empty) | steps as $steps
        | (select($steps[1] == null) | $book.homes[$steps[0]] | values), (range($steps | length; 0; -1) as $size | $book.stated[] | .path as $path | .lines | getpath($steps[:$size])? | values | first(.. | numbers) | {$path, line: .})) // {} | . + {$what};

def attempted($book; $place; made): try [made] catch {refused: located($book; $place)};

def diagnostic($own): (.path == null or (.path | owned($own))) as $stops
    | {$stops, text: "\(.path // $own[0]):\(.line // 1): \(if $stops then "error" else "warning" end): \(.what)"};

def accepted($own; faults): ([faults] | unique | map(diagnostic($own))
    | (map(.text + "\n") | add // "") as $told | if any(.[]; .stops) then $told | halt_error else $told | stderr | empty end), .;

# --- [MEMBERS]

def meaning: .meaning[0] // .parameter[3] // .color[3] // .share[0] // .seed[0] // .entry[1] // .surface[0] // .word[0] // .supplied[0] // .field[0] // null | if . == "" then null else . end;

def subject: .subject[0].symbol // null | if . == null then null else ltrimstr("parameter_subject_") end;

def limits($codes; $scalar): (.parameter // .color) as $limits
    | if .share != null then {least: 0} elif $limits == null then ($scalar | strings | whole) // {} else ($limits[0] | objects | {unit: .value, code: $codes[.value]}) // {} | .least = $limits[1].value | .most = $limits[2].value end
        + (.usual | if . == null then {} else {usual_least: .[0].value, usual_most: .[1].value} end) | (.least, .most, .usual_least, .usual_most | values) |= shortest($scalar // "float32");

def bare: all(.[]; .notes == {});

def member($book; $fields; $held): ($held and ($fields | bare)) as $operands | .name as $name | .notes as $notes | .type as $type | $book.records[$type] as $record | $book.enumerations[$type] as $enum | $book.scalars[$enum.underlying? // $type] as $scalar
    | (($scalar.scalar // "") | startswith("float")) as $real
    | {title: ($notes.title[0] // (.name | titled)), meaning: ($notes | meaning), subject: ($notes | subject), count, type, counts: $notes.counts[0],
        when: (if .either then first($fields[] | .name as $choice | $book.enumerations[.type].cases[]? | select(.name == $name) | {path: $choice, case: $name}) // error("shares its memory, and no choice of the record names it") else null end)}
    + ($notes | {supplied, share, seed, per_piece, per_surface, own_name, color_spread} | map_values(values | true)) + (if .pointer == 1 or $enum != null then {} else $notes | limits($book.codes; $scalar.scalar) end) + (
        if .pointer == 1 then {kind: "rows", part: $type, count: (if .listed then null else 1 end), pointer: true}
        elif $record.notes.slot != null then $record.notes.slot[0] as $slot | {
            kind: $slot, input: ($notes.follows | if . == null then null else {unit: .[0].value, code: $book.codes[.[0].value], least: (.[1].value | shortest("float32")), most: (.[2].value | shortest("float32"))} | present end),
            lanes: (if $slot | IN("guide", "response") then if $notes.color != null then 3 else 1 end else null end), part: (if $slot == "rows" then first($record.fields[] | select(.pointer == 1) | .type) else null end)}
        elif ($record.fields // [] | map(.type)) == ["uint64_t"] then {kind: "picture"}
        elif $enum != null then $scalar + {kind: "choice", enumeration: $type, flags: (if $enum.flags then true else null end), cases: $enum.cases}
        elif $scalar.scalar != null then $scalar + {part: $notes.entry[0], lane_names: $notes.lanes, kind: (first("color", "field", "surface", "word", "entry" | select($notes[.] != null)) // "number")}
        elif $record != null then {kind: "part", part: $type}
        else error("holds a \($type), neither a scalar of parameter.h nor a record declared in full") end)
    | .subject //= (if .kind == "color" then "color" elif .seed then "variation" else null end) | del(.lane)
    | .refused = (if $name == "base" and ($operands or .supplied | not) then "has the name by which a look says what it stands on, so no look could state it"
        elif ($notes.parameter[0] | type) == "string" then "names its unit by text, and takes a parameter_unit"
        elif $real and ([$notes[("parameter", "color", "share", "supplied")] | values] == []) and ($operands | not) then "states no limits"
        elif .kind == "part" and $notes == {} and ($operands | not) and ($record.fields | bare and any(.[]; $book.scalars[.type].scalar // "" | startswith("float"))) then "holds bare numbers and states no meaning"
        else null end) | present;

def book($given; joined; claimed): . as $read | ($given.own | paths) as $own | .records as $records | ($read.homes | map({key: .path, value: true}) | from_entries) as $headers
| ($given.documents[0] | map(select($headers[.path | sub("\\.json$"; ".h")] or any(.content | keys[]; $records[.] != null or IN(claimed[]))))) as $documents | ($documents | map(select(.path | owned($own)))) as $authored
| $read + {
    $own, codes: (reduce .enumerations.parameter_unit.cases[] as $unit ([]; .[$unit.value] = $unit.notes.ucum[0])), packages: ($given.packages | paths), stated: ($documents | map({path, lines})),
    chosen: (reduce ($authored[].content | to_entries[]) as $stated ({}; .[$stated.key] += ($stated.value | keys? // []))),
    calls: ($given.calls | paths | map(capture("\\((?<key>\\w+), ?(?<value>.*)\\)$") | .value |= [scan("&(\\w+)::(\\w+)")]) | from_entries),
    synonyms: ($documents | map(.content.synonyms // {}) | add // {}),
    claims: (reduce ($documents[] | .path as $path | .content | to_entries[] | select(.key | IN(claimed[])) | {key, $path, value}) as $claim ({}; .[$claim.key] += [$claim])),
    documents: (reduce $documents[].content as $document ({}; . * $document) | with_entries(select($records[.key] != null and (.value | type == "object"))))
} | . as $book | .fields = (
    def members($name; $supplied): ($records[$name] // error("\($name) has no complete declaration")) as $record
        | [$record.fields[] | . as $field | [$book.documents[$name] // {} | .[] | objects | .[$field.name] | values] as $stated | .listed = any($stated[]; type == "array")
            | select(.name != "reserved" and (.type | IN("uint64_t", "size_t", "double") | not) and (.pointer == 0 or (.pointer == 1 and $records[.type] != null and $stated != []))) | (if $supplied then .notes.supplied //= [""] else . end)
            | {key: .name, value: (try member($book; $record.fields; $book.documents[$name] == null) catch {refused: .}
                | if .refused then .refused = ({line: 1} + ($book.homes[$name] // {}) + ($field | {line} | present) + {what: "\($name).\($field.name) \(.refused)"}) else . end)}] | from_entries;
    def reached($name; $supplied): if has($name) then . else members($name; $supplied) as $members
        | .[$name] = $members | reduce (($members[] | select(.kind != "entry" and ($supplied or (.supplied | not))) | .part // empty), ($book.documents[$name] // {} | .. | objects | .stage? | strings | select($records[.] != null))) as $part (.; reached($part; $supplied)) end;
    (reduce ($records | to_entries[] | select(.value != null and ($book.chosen[.key] != null or ({name: .key, notes: .value.notes, kinds: $book.kinds} | joined))) | .key) as $name ({}; reached($name; false)))
    | reduce ([.[][] | select(.supplied) | .part // empty] | unique[]) as $part (.; reached($part; true)))
    | .faults = [(.fields[][] | .refused // empty), ($documents[] | {path, line: .twice[], what: "states a name twice, and the first would be lost"}), ($authored[] | .path as $path | .lines as $lines | .content | to_entries[] | select($records[.key] != null and (.value | type != "object")) | {$path, line: ($lines[.key] | first(.. | numbers)), what: "\(.key) is \(.value | tojson), no looks by their names"}),
        ($book.chosen | keys[] | select(IN("synonyms", claimed[]) or $records[.] != null | not) | {at: ., what: "\(.) names no record of the headers beside it"} | located($book; null))]
    | .fields[] |= with_entries(select(.value.kind != null) | del(.value.refused));

# --- [INTERFACE]

def interface($book; $prefixes; $roots): ($book.functions | with_entries(select(.key as $name | any($prefixes[]; . as $prefix | $name | startswith($prefix))))) as $functions | $book.kinds as $kinds | [$prefixes[] | "\(.)interface"] as $tables
    | def vector: ($book.scalars[.].lanes // 1) > 1 and $book.records[.] == null;
      def reached: [.[] | select(IN($tables[]) | not) | $book.records[.]?.fields[]? | .type, (.notes.record[0]? | values | ., ($kinds[.] // {} | keys[]))];
      def layout(fields): {size: ("sizeof(\(.))" | measure), alignment: ("alignof(\(.))" | measure), fields: [fields]};
      def lanes: $book.scalars[.] as $scalar | layout(range($scalar.lanes) | {name: (["x", "y", "z", "w"][.] // "s\(.)"), offset: ("\(.) * sizeof(\($scalar.lane))" | measure), kind: "field", type: $scalar.lane, pointer: 0, count: 1});
      def record: . as $record | (first($prefixes[] | select("\(.)interface" == $record)) // null) as $table | if $book.records[$record] == null then {} else
          layout($book.records[$record].fields | to_entries[] | .key as $index | .value | .notes.record[0]? as $states
              | {name, offset: ((if $book.scalars[$record] != null then "\($index) * sizeof(\(.type))" else "offsetof(\($record), \(.name))" end) | measure)}
                + (if $table != null then {kind: "function"} + ($functions["\($table)\(.name)"] // error("no declaration for \($table)\(.name)"))
                   else ({kind: "field", type, pointer, count: (.count // 1), counts: .notes.counts[0]} | present) + (if $states == null then {} elif $kinds[$states] != null then {kinds: $states} else {record: $states} end) end)) end;
      ([$functions[] | (.result, .parameters[]) | .type] + $roots + [$kinds[] | keys[]] | unique | until(reached - . == []; . + reached | unique)) as $reached
    | if $prefixes == [] then {} else {interface: {
        digest: $book.digest,
        functions: ($functions | with_entries(.key as $name | "\($name | rtrimstr("_plan"))_role" as $role | if ($name | endswith("_plan")) and .value.roles == null then .value.roles = (if $book.enumerations[$role] != null then $role else error("\($name) has no \($role), and names no other enumeration by RECORD") end) else . end)),
        records: ($reached | map(select(vector) | {key: ., value: lanes}) + map(select(in($book.records)) | {key: ., value: record}) | from_entries),
        scalars: (($reached | map(select(vector | not))) + ($reached | map(select(vector) | $book.scalars[.].lane)) | unique - ($book.records | keys) - ["void", "char", "bool", "size_t"] | map({key: ., value: {measured: "SCALAR_TYPE(\(.))"}}) | from_entries),
        $kinds,
        cases: ($book.enumerations | with_entries(select(.key | $book.homes[.] != null or $kinds[.] != null or IN($reached[])) | .value |= (.cases | map({key: (.notes.ucum[0] // .name), value}) | from_entries)))
    }} end;
