# --- [OPERATIONS] -----------------------------------------------------------------------

def present: with_entries(select(.value != null));

# --- [TEXT]

def decoded:
    def hex: . as $digit | "0123456789ABCDEF"[$digit:$digit + 1];
    ltrimstr("u8") | gsub("(?<escape>%|\\\\(?:[\\\\av]|[0-7]{3}))"; .escape
        | {"%":"%25", "\\\\":"%5C", "\\a":"%07", "\\v":"%0B"}[.] //
            (reduce (.[1:] | explode[]) as $digit (0; . * 8 + $digit - 48) | "%\(. / 16 | floor | hex)\(. % 16 | hex)"))
    | fromjson | @urid;

def short($type): ltrimstr("\($type | ascii_downcase)_");
def titled: gsub("_"; " ") | (.[:1] | ascii_upcase) + .[1:];
def paths: split("\n") - [""];
def steps: [scan("[^.\\[\\]]+|\\[\\d+\\]") | if startswith("[") then .[1:-1] | tonumber else . end];

# --- [NUMBERS]

def stored($scalar): {float32: [24, -125], float16: [11, -13]}[$scalar] as [$digits, $least]
    | if . == 0 or isinfinite then . else pow(2; ([frexp[1], $least] | max) - $digits) as $step | (. / $step | nearbyint) * $step end;

def shortest($scalar): if type != "number" or ($scalar | IN("float16", "float32") | not) then . else stored($scalar) as $held
    | if $held == 0 or ($held | isinfinite) then $held + 0 else ($held | fabs | log10 | floor) as $power
        | first(range(9) as $digits | ($power - $digits) as $place | "\($held * pow(10; -$place) | nearbyint)e\($place)" | tonumber + 0 | select(stored($scalar) == $held)) // $held end end;

def whole: capture("^(?<sign>u?)int(?<bits>\\d+)$") | select((.bits | tonumber) <= 53) | pow(2; .bits | tonumber) as $span | if .sign == "u" then {least: 0, most: ($span - 1)} else {least: (-$span / 2), most: ($span / 2 - 1)} end;

# --- [ANNOTATIONS]

def integer: if type == "string" and test("^-?[0-9]{16,}$") then . elif . == "true" or . == true then 1 elif . == "false" or . == false then 0 else tonumber end;

def constant: if .kind == "ConstantExpr" and .value != null and (.type.qualType | IN("float", "double", "_Float16") | not) then .value | integer
    elif .kind == "ConstantExpr" and (.inner[0] | (.kind | IN("FloatingLiteral", "UnaryOperator", "ParenExpr")) or (.kind == "BinaryOperator" and .type.qualType == "float")) then .inner[0] | constant
    elif .kind == "BinaryOperator" and .type.qualType == "float" then .opcode as $opcode | (.inner | map(constant)) as [$left, $right]
        | if $left == null or $right == null then null elif $opcode == "*" then $left * $right elif $opcode == "/" then $left / $right elif $opcode == "+" then $left + $right else $left - $right end
    elif has("value") then .value | if tostring | test("inf"; "i") then null else integer end
    elif .opcode? == "-" then .inner[0] | constant | if . == null then null elif type == "string" then "-\(.)" else -. end
    elif .inner then .inner[0] | constant
    else null end;

def argument: first(.. | objects | select(.kind == "StringLiteral") | .value | decoded)
    // (constant as $value
        | (first(.. | objects | .referencedDecl? // empty | select(.kind == "EnumConstantDecl") | {symbol: .name}) // {})
          + {value: (if $value != null and .type.qualType == "float" then $value | stored("float32") else $value end)});

def annotations: [.inner[]? | select(.kind == "AnnotateAttr") | .inner | map(argument) | {key: .[0], value: .[1:]}] | from_entries;

# --- [SOURCE_LOCATIONS]

def sources: reduce inputs as $line ({}; (input_filename | gsub("\\\\"; "/")) as $file | (.[$file] | .[length]) = $line);

def inclusions($physical):
    reduce ($ARGS.named.trace | paths[] | capture("^(?<depth>\\.+) (?<file>.+)$")) as $line ({stack: [], edges: {}};
        ($line.depth | length) as $level | .stack[$level - 1] as $parent | $physical[$line.file] as $child
        | .stack[$level] = $child | (select($parent and $child) | .edges[$parent] | .[length]) = $child)
    | .edges;

def positions($files):
    def place: (.file // "" | gsub("\\\\"; "/")) as $file | {path: ($files[$file] // $file), line, col};
    def coordinates: {file, line, col} | present;
    [foreach (.. | objects | select((has("offset") and has("col")) or
        (.id and (.loc or .range.begin) and (.kind | IN("RecordDecl", "FieldDecl", "EnumDecl", "EnumConstantDecl", "TypedefDecl", "VarDecl", "FunctionDecl", "SwiftNameAttr", "SwiftAttrAttr"))))) as $point
        ({}; if $point.offset != null then . + ($point | coordinates) else . end;
            select($point.id != null) | ($point.loc // $point.range.begin) as $location
            | (. + ($location.spellingLoc // $location | coordinates)) as $spelling
            | {key: $point.id, value: (($spelling + ($location.expansionLoc | coordinates) | place)
                + (if $location.spellingLoc then {spelling: ($spelling | place)} else {} end))})] | from_entries;

def spelling($places): first(.inner[]? | select(.kind == "SwiftNameAttr") | $places[.id] + ({name} | present)) // null;
def attributes($places): [.inner[]? | select(.kind == "SwiftAttrAttr") | $places[.id]];

# --- [DECLARATIONS]

def declared($kind): [.inner[] | select(.kind == $kind and .name != null)];

def declarator:
    gsub("\\b(const|volatile|restrict|__restrict__?|_Nonnull|_Nullable|_Null_unspecified|_Nullable_result)\\b"; "")
    | gsub("\\s+"; " ") | ltrim | . as $text
    | (capture("\\(\\s*(?<indirection>(?:[*^]\\s*)+)(?<array>(?:\\[[0-9]+\\]\\s*)*)\\)\\s*(?<next>[\\[(])") // null) as $group
    | ($group.next == "(" or test("^(?:__)?typeof(?:__)?\\s*\\(\\s*&")) as $callback
    | (split("(")[0] | sub("^(struct|enum|union) "; "")) as $head
    | {type: ($head | sub("[*\\[].*$"; "") | rtrim),
        pointer: (if $group then $group.indirection | gsub("\\s"; "") | length elif $callback then 1 else $head | indices("*") | length end),
        dimensions: ([$group.array // $text | scan("\\[([0-9]+)\\]") | .[0] | tonumber]), $callback};

def types($places):
    [declared("TypedefDecl")[] | select(.type.qualType != null)
        | .name as $name | (.type.desugaredQualType // .type.qualType) as $clang | ($clang | declarator) as $held
        | (first(select($held.pointer == 0 and $held.dimensions == [] and ($clang | contains("(") | not))
            | .inner[]? | .. | objects | select(.kind | IN("RecordType", "EnumType")) | .decl | objects) // null) as $tag
        | $held + {$name, $clang, $tag, base: .type.qualType, swift: spelling($places), attributes: attributes($places),
            callback: ($held.callback or any(.inner[]?; .kind == "FunctionProtoType")), aligned: any(.inner[]?; .kind == "AlignedAttr")}] as $entries
    | (reduce ($entries[] | select(.tag)) as $entry ({}; .[$entry.tag.id] //= $entry.name
        | if ($entry.tag.name // "") == "" then . else .[$entry.tag.name] //= $entry.name end)) as $tags
    | {$tags, byName: INDEX($entries[] | .target = $tags[.tag.id // ""] | del(.tag) | present; .name)};

def held($types):
    def underlying: $types.byName[.type] as $alias
        | if .callback then .type = "void"
          elif $alias.pointer > 0 or $alias.dimensions[0] != null or $alias.callback then
              .dimensions += (if .pointer > 0 then [] else $alias.dimensions end) | .pointer += $alias.pointer
              | if $alias.callback then .callback = true
                elif .type == $alias.type or ($alias.base | test("\\b(?:struct|enum|union)\\b")) then .type = ($types.tags[$alias.type] // $alias.type)
                else .type = $alias.type | underlying end
          else .type = ($alias.target // $types.tags[.type] // .type) end;
    .type.qualType as $spelling | (.type.desugaredQualType // $spelling) as $clang
    | ($clang | declarator) as $actual | $spelling | declarator | underlying
    | {type, pointer: ([.pointer, $actual.pointer] | max), written: $spelling, $clang,
        callback: ((.callback or $actual.callback) // null), count: .dimensions[0], dimensions: ((.dimensions | select(length > 0)) // null)} | present;

def definitions($kind; $types; $places):
    [.inner[] | select(.kind == $kind) | ($types.tags[.id] // $types.tags[.name // ""] // .name) as $name | select(($name // "") != "")
        | {node: ., $name, home: $places[.id], complete: (if $kind == "RecordDecl" then .completeDefinition == true else any(.inner[]?; .kind == "EnumConstantDecl") end)}]
    | group_by(.name) | map((map(select(.complete)) | unique_by(.home)) as $complete
        | ($complete[0] // .[0]) + {conflicts: ($complete[1:] | map(.home))});

def records($types; $places):
    definitions("RecordDecl"; $types; $places) | map(. as $definition | {key: .name, value: (if .complete then .node | {
        home: $definition.home, conflicts: $definition.conflicts, notes: annotations, swift: (spelling($places) // $types.byName[$definition.name].swift),
        attributes: (attributes($places) + $types.byName[$definition.name].attributes),
        fields: [.inner[]? | if .kind == "RecordDecl" and .tagUsed == "union" and (.name // "") == "" then
                [.inner[] | select(.kind == "FieldDecl" and .name != null)] as $arms | $arms[] + {either: true, alternatives: ($arms | map(.name))}
            else . end | select(.kind == "FieldDecl" and .name != null)
            | {name, either, alternatives, notes: annotations, swift: spelling($places)} + $places[.id] + held($types) | present]} | present else null end)}) | from_entries;

def numbered($places): reduce (.inner[]? | select(.kind == "EnumConstantDecl")) as $case ([];
    . + [$case | [.inner[]? | select(.kind | endswith("Attr") | not) | .. | objects] as $stated | {
        symbol: .name, notes: annotations, value: first($stated[] | select(.kind == "ConstantExpr") | .value | integer) // null,
        after: first($stated[] | .referencedDecl?.name | values) // null, swift: spelling($places)} + $places[.id] | present]
    | .[-1].value //= (if length == 1 then 0 elif .[-2].value | type == "number" then .[-2].value + 1
        else {measured: "FLAGS(typeof(\($case.name)), \($case.name))"} end));

def enumerations($types; $places): definitions("EnumDecl"; $types; $places) | map(select(.complete) | . as $definition | .name as $type | .node
    | {key: $type, value: {home: $definition.home, conflicts: $definition.conflicts, swift: (spelling($places) // $types.byName[$type].swift),
        underlying: (.fixedUnderlyingType.qualType // "uint32_t"), notes: annotations, flags: any(.inner[]?; .kind == "FlagEnumAttr"),
        scoped: any(.inner[]?; .kind == "EnumExtensibilityAttr"),
        cases: (numbered($places) | map({name: (.symbol | short($type))} + .))} | present}) | from_entries;

def kinds($enumerations; $places): ($enumerations | to_entries | map(.key as $enum | .value.cases[] | {key: .symbol, value: $enum}) | from_entries) as $owner
    | reduce (.inner[] | select(.kind == "EnumDecl" and .name == null) | numbered($places)[] | select(.notes.record != null and $owner[.after // ""] != null)) as $case
        ($enumerations | map_values([.cases[] | select(.notes.record != null) | {key: .notes.record[0], value}] | from_entries); .[$owner[$case.after]][$case.notes.record[0]] = $case.value)
    | with_entries(select(.value != {}));

def functions($types):
    def signature: held($types) | {type: (if .callback then "void" else .type end), pointer, count} | present;
    INDEX(declared("FunctionDecl")[] | select(.storageClass != "static"); .name)
    | map_values({result: (.type = {qualType: (.type.qualType | split("(")[0])} | signature),
        parameters: [.inner[]? | select(.kind == "ParmVarDecl") | {name} + signature], roles: annotations.record[0]} | present);

def constants($places): declared("VarDecl") | map(select(annotations.look == null) | (.type.qualType | sub("^const "; "")) as $type
    | {type: $type, symbol: .name, source: annotations.source[0], home: $places[.id], swift: spelling($places)})
    | group_by(.type) | map({key: .[0].type, value: (map({key: .symbol, value: (del(.type) | present)}) | from_entries)}) | from_entries;

def scalars($records; $enumerations; $aliases): ($enumerations.parameter_scalar.cases | map({key: .notes.scalar[0], value: {scalar: .name, lane: .notes.scalar[0], lanes: 1}}) | from_entries) as $types
    | ($types + ([$aliases[] | select($types[.name] != null) | {key: .clang, value: $types[.name]}] | from_entries)) as $spelled
    | $spelled + ([$aliases[] | select(.pointer == 0 and .dimensions == [] and $spelled[.clang]) | {key: .name, value: $spelled[.clang]}] | from_entries)
      + ([$aliases[] | .name as $name | .clang | capture("^(?<lane>.*) __attribute__\\(\\((?:__)?ext_vector_type(?:__)?\\((?<lanes>\\d+)\\)\\)\\)$")
        | {key: $name, value: (($spelled[.lane] // {lane}) + {lanes: (.lanes | tonumber)})}] | from_entries)
      + ($records | with_entries(select(.key | test("^(packed|simd)_")) | .value.fields[0].type as $lane
            | select($types[$lane // ""] != null and all(.value.fields[]; .type == $lane and .pointer == 0 and .count == null)) | .value |= ($types[$lane] + {lanes: (.fields | length)})));

def declarations: $ARGS.named as $given | ($given.names | paths) as $names | ($given.files | paths) as $files
    | ([$names | to_entries[] | {key: .value, value: $files[.key]}] | from_entries) as $physical
    | [($given.roots, $given.packages) | paths[]] as $roots
    | (INDEX($files[]; .) + $physical | with_entries(.key as $path
        | select(any($roots[]; . as $root | $path == $root or ($path | startswith("\($root)/")))))) as $headers
    | INDEX($headers[]; .) as $local
    | positions($physical) as $places | types($places) as $types | records($types; $places) as $records
    | def stated: (.stated_by as [$record, $member] | first($records[$record // ""].fields[]? | select(.name == $member).notes) // {}) + .;
    (enumerations($types; $places) | map_values(.cases[].notes |= stated)) as $enumerations
    | {included: ($given.included | paths), files: ($local | keys), links: ($headers | with_entries(select(.key != .value))), inclusions: inclusions($physical),
        homes: (($records + $enumerations) | map_values(.home | select($local[.path // ""]))),
        $records, $enumerations, kinds: kinds($enumerations; $places), scalars: scalars($records; $enumerations; $types.byName),
        aliases: $types.byName, constants: constants($places), functions: functions($types), operations: [declared("FunctionDecl")[].name]};

# --- [MEASUREMENTS]

def expressions: .. | objects | select(.measured | strings);

def measurements: .state as $state | ($ARGS.named.source | sub("@STATE@"; $state // "") | split("@MEASUREMENTS@")) as [$head, $tail]
    | $head, (select(.projection) | [expressions.measured] | to_entries[] | "listing_value_\(.key) = (__int128)(\(.value)),"),
      (select(.projection | not) | expressions.measured), $tail;

# --- [DOCUMENTS]

def documents: reduce inputs as $event ([]; (input_filename | gsub("\\\\"; "/")) as $path | input_line_number as $line | $event[0] as $at
    | if .[-1].path != $path then . + [{$path, content: {}, lines: {}, closed: {}, twice: [], faults: []}] else . end
    | .[-1] |= (
        if .faults != [] then .
        elif $at | type == "string" then .faults += [{$path, $line, what: $at}]
        elif ($at[0] | type) == "number" then .content = []
        elif ($event | length) == 2 then
            if $at != [] and (.lines | try getpath($at) catch true) != null then .twice += [$line]
            else .content |= setpath($at; $event[1]) | .lines |= setpath($at; $line) end
        else ($at[:-1] | tojson) as $closed | if .closed[$closed] then .twice += [$line] else .closed[$closed] = true end end))
    | map(del(.closed) | if .faults != [] or (.content | type) != "object" then .content = {} else . end);

# --- [PLACES]

def relative: . as $path | if . == null then null else first($ARGS.named.roots | paths | sort_by(-length)[] | select(. as $root | $path | startswith("\($root)/")) | $path[length + 1:]) // $path end;
def owned($own): . as $path | any($own[]; . as $package | $path | strings | . == $package or sub("\\.json$"; ".h") == $package or startswith("\($package)/"));

def family($book): . as $path | first($book.packages[] | select(. as $package | $path | strings | startswith("\($package)/"))) // null | if . == null then null else . as $package
    | $path | ltrimstr("\($package)/") | split("/")[:-1] | join("/") | if . == "" then null else . end end;

# --- [FAULTS]

def refused($place; $why): error({at: $place, what: "\($place) \($why)"});

def located($book; $place):
    def line($steps): reduce $steps[] as $step (.;
        if type == "object" and ($step | type) == "number" then .["[\($step)]"] else .[$step]? end) | first(.. | numbers);
    (objects // {at: (scan("^\\S+")), what: .}) as {$at, $what} | first(($at, $place // empty) | steps as $steps
        | (select($steps[1] == null) | $book.homes[$steps[0]] | values),
          (range($steps | length; 0; -1) as $size | $book.stated[] | .path as $path | .lines | line($steps[:$size]) | {$path, line: .})) // {} | . + {$what};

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
def slot($record): .notes.slot[0] // $record.notes.slot[0];
def row_type: first(.fields[]? | select(.name == "first" and .pointer == 1) | .type);

def reached(next):
    unique | {all: ., new: .} | until(.new == [];
        .new = ([.new[] | next] - .all | unique) | .all += .new) | .all | sort;

def contained($book):
    reached($book.records[.] as $record | $record.fields[]?
        | select(.pointer == 0 or ($record.notes.slot[0] == "rows" and .name == "first"))
        | (.type, (select(.notes.slot[0] == "rows") | $book.records[.type] | row_type))
        | select($book.records[.] != null and $book.scalars[.] == null));

def alternative($book; $fields): if .notes.when then .notes.when as [$tag, $choice]
    | first($fields[] | select(.name == $tag) | $book.enumerations[.type].cases[]?
        | select(.symbol == $choice.symbol) | {path: $tag, case: .name}) // error("names no matching choice of \($tag)")
    elif .either then . as $member
    | [$fields[] | .name as $tag | .type as $enum | $book.enumerations[$enum] | select(. != null and ($member.alternatives - (.cases | map(.name))) == [])
        | .cases[] | select(.name == $member.name) | {path: $tag, case: .name}]
    | if length == 1 then .[0] else error("shares its memory and needs one choice naming every alternative") end
    else null end;

def member($book; $fields; $held): ($held and ($fields | bare)) as $operands | .name as $name | .notes as $notes | .type as $type | $book.records[$type] as $record | $book.enumerations[$type] as $enum | $book.scalars[$enum.underlying? // $type] as $scalar
    | (($scalar.scalar // "") | startswith("float")) as $real
    | {title: ($notes.title[0] // (.name | titled)), meaning: ($notes | meaning), subject: ($notes | subject), count, type, counts: $notes.counts[0],
        when: (if .either then alternative($book; $fields) else null end)}
    + ($notes | {supplied, share, seed, per_piece, per_surface, own_name, color_spread} | map_values(values | true)) + (if .pointer == 1 or ($enum != null and $notes.parameter == null) then {} else $notes | limits($book.codes; $scalar.scalar) end) + (
        if .pointer == 1 then {kind: "rows", part: $type, count: (if .listed then null else 1 end), pointer: true}
        elif slot($record) != null then slot($record) as $slot | {
            kind: $slot, input: ($notes.follows | if . == null then null else {unit: .[0].value, code: $book.codes[.[0].value], least: (.[1].value | shortest("float32")), most: (.[2].value | shortest("float32"))} | present end),
            lanes: (if $slot | IN("guide", "response") then if $notes.color != null then 3 else 1 end else null end), part: (if $slot == "rows" then ($record | row_type) // error("has no first row pointer") else null end)}
        elif ($record.fields // [] | map(.notes.slot[0])) == ["gpu"] then {kind: "picture"}
        elif $enum != null then $scalar + {kind: "choice", enumeration: $type, flags: (if $enum.flags then true else null end), cases: $enum.cases}
        elif $scalar.scalar != null then $scalar + {part: $notes.entry[0], lane_names: $notes.lanes, kind: (first("color", "field", "surface", "word", "entry" | select($notes[.] != null)) // "number")}
        elif $record != null then {kind: "part", part: $type}
        else error("holds a \($type), neither a scalar of parameter.h nor a record declared in full") end)
    | if .counts then .counts as $list
        | (first($fields[] | select(.name == $list)) // error("counts no member named \($list)")) as $target
        | if $target.pointer > 0 then .
          elif $target.dimensions[0] then .least = ([0, .least | values] | max) | .most = ([$target.dimensions[0], .most | values] | min)
          else error("counts \($list), which is neither an array nor a pointer") end
      else . end
    | .subject //= (if .kind == "color" then "color" elif .seed then "variation" else null end) | del(.lane)
    | .refused = (if ($book.projection | not) and $name == "base" and ($operands or .supplied | not) then "has the name by which a look says what it stands on, so no look could state it"
        elif ($notes.parameter[0] | type) == "string" then "names its unit by text, and takes a parameter_unit"
        elif ($book.projection | not) and $real and ([$notes[("parameter", "color", "share", "supplied")] | values] == []) and ($operands | not) then "states no limits"
        elif ($book.projection | not) and .kind == "part" and $notes == {} and ($operands | not) and ($record.fields | bare and any(.[]; $book.scalars[.type].scalar // "" | startswith("float"))) then "holds bare numbers and states no meaning"
        else null end) | present;

def codes: reduce .enumerations.parameter_unit.cases[] as $unit ([]; .[$unit.value] = $unit.notes.ucum[0]);

def book($given; joined; claimed): . as $read | ($given.own | paths) as $own | .records as $records | ($read.homes | map({key: .path, value: true}) | from_entries) as $headers
| ($given.documents[0] | map(select($headers[.path | sub("\\.json$"; ".h")] or any(.content | keys[]; $records[.] != null or IN(claimed[]))))) as $documents | ($documents | map(select(.path | owned($own)))) as $authored
| $read + {
    $own, codes: codes, packages: ($given.packages | paths), stated: ($documents | map({path, lines})),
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
                | if .refused then .refused = ({line: 1} + ($book.homes[$name] // {}) + ($field | {path, line} | present) + {what: "\($name).\($field.name) \(.refused)"}) else . end)}] | from_entries;
    def reached($name; $supplied): if has($name) then . else members($name; $supplied) as $members
        | .[$name] = $members | reduce (($members[] | select(.kind != "entry" and ($supplied or (.supplied | not))) | .part // empty), ($book.documents[$name] // {} | .. | objects | .stage? | strings | select($records[.] != null))) as $part (.; reached($part; $supplied)) end;
    (reduce ($records | to_entries[] | select(.value != null and ($book.chosen[.key] != null or ({name: .key, notes: .value.notes, kinds: $book.kinds} | joined))) | .key) as $name ({}; reached($name; false)))
    | reduce ([.[][] | select(.supplied) | .part // empty] | unique[]) as $part (.; reached($part; true)))
    | .faults = [$given.documents[0][].faults[], (.fields[][] | .refused // empty), ($documents[] | {path, line: .twice[], what: "states a name twice, and the first would be lost"}), ($authored[] | .path as $path | .lines as $lines | .content | to_entries[] | select($records[.key] != null and (.value | type != "object")) | {$path, line: ($lines[.key] | first(.. | numbers)), what: "\(.key) is \(.value | tojson), no looks by their names"}),
        ($book.chosen | keys[] | select(IN("synonyms", claimed[]) or $records[.] != null | not) | {at: ., what: "\(.) names no record of the headers beside it"} | located($book; null))]
    | .fields[] |= with_entries(select(.value.kind != null) | del(.value.refused));

# --- [LAYOUTS]

def measure: {measured: "NUMBER(\(.))"};
def layout(fields): {size: ("sizeof(\(.))" | measure), alignment: ("alignof(\(.))" | measure), fields: [fields]};

def lanes($book): $book.scalars[.] as $scalar | layout(range($scalar.lanes) | {name: (["x", "y", "z", "w"][.] // "s\(.)"),
    offset: ("\(.) * sizeof(\($scalar.lane))" | measure), kind: "field", type: $scalar.lane, pointer: 0, count: 1});

def record($book; describe): . as $record | layout($book.records[$record].fields[] | .offset = ("offsetof(\($record), \(.name))" | measure) | describe);

# --- [INTERFACE]

def interface($book; $prefixes; $roots): ($book.functions | with_entries(select(.key as $name | any($prefixes[]; . as $prefix | $name | startswith($prefix))))) as $functions | $book.kinds as $kinds | [$prefixes[] | "\(.)interface"] as $tables
    | def vector: ($book.scalars[.].lanes // 1) > 1 and $book.records[.] == null;
      def reached: [.[] | select(IN($tables[]) | not) | $book.records[.]?.fields[]? | (if .callback then "void" else .type end), (.notes.record[0]? | values | ., ($kinds[.] // {} | keys[]))];
      def entry($table): .notes.record[0]? as $states
          | {name, offset} + (if $table != null then {kind: "function"} + ($functions["\($table)\(.name)"] // error("no declaration for \($table)\(.name)"))
              else ({kind: "field", type: (if .callback then "void" else .type end), pointer, count: (.count // 1), counts: .notes.counts[0]} | present)
                  + (if $states == null then {} elif $kinds[$states] != null then {kinds: $states} else {record: $states} end) end);
      def definition: . as $name | (first($prefixes[] | select("\(.)interface" == $name)) // null) as $table
          | if $book.records[$name] == null then {} else record($book; entry($table)) end;
      ([$functions[] | (.result, .parameters[]) | .type] + $roots + [$kinds[] | keys[]] | unique | until(reached - . == []; . + reached | unique)) as $reached
    | if $prefixes == [] then {} else {interface: {
        digest: $book.digest,
        functions: ($functions | with_entries(.key as $name | "\($name | rtrimstr("_plan"))_role" as $role | if ($name | endswith("_plan")) and .value.roles == null then .value.roles = (if $book.enumerations[$role] != null then $role else error("\($name) has no \($role), and names no other enumeration by RECORD") end) else . end)),
        records: ($reached | map(select(vector) | {key: ., value: lanes($book)}) + map(select(in($book.records)) | {key: ., value: definition}) | from_entries),
        scalars: (($reached | map(select(vector | not))) + ($reached | map(select(vector) | $book.scalars[.].lane)) | unique - ($book.records | keys) - ["void", "char", "bool", "size_t"] | map({key: ., value: {measured: "SCALAR_TYPE(\(.))"}}) | from_entries),
        $kinds,
        cases: ($book.enumerations | with_entries(select(.key | $book.homes[.] != null or $kinds[.] != null or IN($reached[])) | .value |= (.cases | map({key: (.notes.ucum[0] // .name), value}) | from_entries)))
    }} end;
