include "declarations";
include "presets";
include "listing";

# --- [OPERATIONS] -----------------------------------------------------------------------

# --- [RECORDS]

def titles: {title: (.notes.title[0] // (.name | titled)), meaning: .notes.meaning[0]};

def stated_cases: map({name, value} + titles | present);

def listed($record): .key as $path | .value | (.scalar // "float32") as $scalar
    | (.least, .most, .usual_least, .usual_most) |= measured($scalar) | (.input | values | .least, .most) |= measured("float32") | (.cases | values) |= stated_cases
    | .path = $path | .offset = ("offsetof(\($record), \($path))" | measure) | .stride = (if .count == null then null else "sizeof(\(.type))" | measure end) | present;

def required($book; made): try made catch (located($book; "") as $fault | accepted([$fault.path]; $fault));

def facts($read): ($read | .digest = $ARGS.named.interface) as $book
    | (reduce looks($book; true; {record, preset: preset}) as $look ({}; .[$look.record] += [$look.preset])) as $presets
    | {
        digest: $ARGS.named.digest,
        records: [$book.fields | to_entries[] | .key as $name | $book.records[$name].notes as $notes | {
            $name, title: ($notes.title[0] // ($name | sub("^[a-z]+_"; "") | sub("_parameters$"; "") | titled)), meaning: $notes.meaning[0], subject: ($notes | subject), synonyms: $book.synonyms[$name], family: ($book.homes[$name] | family($book)), size: ("sizeof(\($name))" | measure)
        } + required($book; $book.records[$name] | stated($book; $name)) + {
            parameters: [.value | to_entries[] | listed($name)],
            presets: ([$book.constants[$name] // {} | to_entries[] | (.key | short($name)) as $look | {name: $look, title: ($look | titled), source: .value.source, values: ([constant_lanes($book; $name; .key; "")] | from_entries)} | present] + ($presets[$name] // []))
        } | present],
        enumerations: ([$book.fields[][] | .enumeration // empty] | unique | map(. as $name | $book.enumerations[$name] | {
            $name, title: ($name | sub("^[a-z]+_"; "") | titled), meaning: .notes.meaning[0], family: ($book.homes[$name] | family($book)), flags: (if .flags then true else null end), cases: (.cases | stated_cases)} | present))
    } + (($ARGS.named.exports | split(" ")) as $exports | if $exports == [] then {} else interface($book; $exports; []; ["field_kind"]) end) + required($book; extended($book));

# --- [SCHEMA]

def reference: {"$ref": "#/$defs/\(.)"};

def number($member): {type: (if $member.scalar // "float32" == "float32" then "number" else "integer" end), minimum: $member.least, maximum: $member.most} | present;

def lanes($member): number($member) as $number | if $member.lanes == 1 and $member.count == null then $number
    else {type: "array", items: (if $member.count == null or $member.lanes == 1 then $number else {anyOf: [$number, lanes($member | .count = null)]} end), minItems: (if $member.count == null then $member.lanes else 0 end), maxItems: ($member.lanes * ($member.count // 1))} end;

def answers($member): {type: "array", items: {type: "array", prefixItems: [{type: "number"}, lanes($member)], minItems: 2, maxItems: 2}};

def followed($member): {type: "object", properties: {
    field: {anyOf: [{type: "string", description: "Name of a field the look states under fields"}, {type: "object", properties: {stage: {type: "string"}}}]},
    lane: {enum: ["x", "y", "z", "w", "each", "luminance"]}, knots: answers($member), value: lanes($member), blend: {type: "string"}, measure: {type: "string"}, reach: {type: "string"}, follows: {type: "boolean"}, extent: {type: "array", items: {type: "number"}, minItems: 2, maxItems: 2}}, additionalProperties: false};

def allowed($book): . as $member
    | if .kind == "part" and .count == null or (.pointer and .count == 1) then .part | reference
      elif .kind | IN("rows", "part") then [$book.fields[.part][]] as $only
          | (.part | reference | if $only | length != 1 then . else {anyOf: [., (if $only[0].kind | IN("entry", "surface") then {type: "string", description: "A row of names of one character each"} else empty end), {type: "number", description: $only[0].title}]} end) as $entry
          | {anyOf: [{type: "array", items: $entry, maxItems: .count} | present, {type: "object", additionalProperties: {anyOf: [$entry, {type: "null"}]}}]}
      elif .kind == "field" then followed({lanes: 1}).properties.field
      elif .kind == "picture" then {anyOf: [{type: "string", description: "Path of the picture"}, (select($book.records[$member.type].notes.slot != null) | followed({lanes: 4}))]}
      elif .kind == "choice" then {enum: (.cases | map(.name))} | if $member.flags then {anyOf: [., {type: "array", items: .}]} else . end
      elif .kind == "response" then {anyOf: [lanes($member), answers($member), {type: "object", properties: {knots: answers($member), blend: {type: "string"}, measure: {type: "string"}}, additionalProperties: false}]}
      elif .kind | IN("entry", "surface", "word") then {anyOf: [lanes($member), {type: "string", description: {entry: "Name of an entry of \($member.part)", surface: "Name of a surface", word: "A word other lists join it by"}[.kind]}]}
      else {anyOf: [lanes($member), (($book.constants[.type] // {} | keys) | if . == [] then empty else {enum: .} end), followed($member), {type: "object", patternProperties: {"^\\[[0-9]+\\]$": true}, additionalProperties: false},
          (select($member.lanes > 1 and $member.count == null) | {type: "array", items: {anyOf: [number($member), followed($member | .lanes = 1)]}, minItems: $member.lanes, maxItems: $member.lanes})]} end
    | . + ($member | {title, description: .meaning} | present);

def schema: . as $book
    | ($book.fields | keys_unsorted) as $records
    | {
        "$schema": "https://json-schema.org/draft/2020-12/schema",
        type: "object",
        properties: ({"$schema": {type: "string"}, synonyms: {type: "object", additionalProperties: {type: "array", items: {type: "string"}}}} + (claimed | map({key: ., value: {type: "object"}}) | from_entries)
            + ($records | map({key: ., value: {type: "object", additionalProperties: reference}}) | from_entries)),
        additionalProperties: false,
        "$defs": ($records | map(. as $record | {enum: (($book.documents[.] // {} | keys_unsorted) + ($book.constants[.] // {} | keys))} as $names | {key: ., value: {
            anyOf: [$names, {
                type: "object",
                properties: ({base: $names, fields: {type: "object", additionalProperties: {type: "object"}}, name: {type: "string"}, title: {type: "string"}, family: {type: "string"}, synonyms: {type: "array", items: {type: "string"}}, source: {type: "string", description: "Where a measured value comes from"}}
                    + ($book.fields[$record] | with_entries(select((.value.supplied | not) and .key != "name")) | map_values(allowed($book)))),
                additionalProperties: false
            }]
        }}) | from_entries)
    };

# --- [LOOKS_AS_CODE]

def steps: [scan("\\w+|\\[\\d+\\]") | if startswith("[") then .[1:-1] | tonumber else . end];

def shipped(made): (.symbolic = true) as $book | looks($book; .record as $record | .name | IN($book.chosen[$record][]?);
    .record as $record | "\($record | ascii_downcase)_\(.name)" as $symbol | preset | if [.. | objects | .follows?, .responses?, .pictures? | values] == [] and all($book.fields[$record][]; .pointer | not) then . + {$book, $record, $symbol} | made
        else "\($symbol) follows a field, or holds a picture or a pointer, so no constant states it\n" | stderr | empty end);

def assigned($book; $record; literal): def reached: reduce (.[] | strings) as $step ({part: $record}; $book.fields[.part][$step]);
    (.values | to_entries[] | (.key | steps) as $path | ($path | reached) as $member | .value
        | if type == "array" then {$path, held: .} elif .counted then .counted as $lanes | range(0; $lanes | length; $member.lanes) | {path: ($path + [. / $member.lanes]), held: $lanes[.:. + $member.lanes]} else {$path, text: .constant} end
        | if .text == null then .text = ({$member, held} | literal) else . end),
    (.rows // {} | to_entries[] | (.key | steps) as $path | {$path, name: ($path | map(tostring) | join("_")), part: ($path | reached.part), looks: .value});

# --- [CONSTANTS]

def literal: .member as $member | .held | if $member.kind == "choice" then .[0] as $value | first($member.cases[] | select(.value == $value) | .symbol) // "static_cast<\($member.type)>(\($value))"
    else map(tojson | if $member.scalar != "float32" then . elif test("[.eE]") then "\(.)F" else "\(.).0F" end) | if $member.lanes == 1 then .[0] else "{\(join(", "))}" end end;

def braced: if type == "string" then . elif . == null then "{}" elif type == "array" then "{\(map(braced) | join(", "))}" else "{\(to_entries | map(".\(.key) = \(.value | braced)") | join(", "))}" end;

def in_order($book; $record): if type != "object" then . else . as $held | [$book.fields[$record] | to_entries[] | select($held[.key] != null) | .value.part as $part
    | {key, value: ($held[.key] | if type == "array" then map(in_order($book; $part)) else in_order($book; $part) end)}] | from_entries end;

def declared($book; $record; $symbol): reduce assigned($book; $record; literal) as $part ({lists: [], held: null};
        if $part.looks == null then .held |= setpath($part.path; $part.text)
        else "\($symbol)_\($part.name)" as $name | [$part.looks | to_entries[] | "\($name)_\(.key)" as $entry | .value | declared($book; $part.part; $entry)] as $entries
            | .lists += [$entries[].lists[], "PRESET \($part.part) \($name)[] = {\($entries | map(.text) | join(", "))};"] | .held |= setpath($part.path; "{\($name), \($entries | length)}") end)
    | {lists, text: (.held | in_order($book; $record) | braced)};

def headers($first): . as $book | $first, ($ARGS.named.headers | split("\n")[] | select(ltrimstr("#include \"") | rtrimstr("\"") | owned($book.own)) | split($ARGS.named.include) | join(""));

def constants: . as $book | headers("#pragma once"),
    ([shipped(declared(.book; .record; .symbol) + {record, symbol, name, title, source, stands: (.book.constants[.record][.symbol] != null)})]
        | (.[] | select(.stands | not) | "PRESET \(.record) \(.symbol) = \(.text);" as $constant | if .lists == [] then $constant else "#ifndef __METAL_VERSION__", .lists[], $constant, "#endif" end),
          "#define \($book.own | map(ltrimstr($ARGS.named.include)) | join(" ") | gsub("\\W+"; "_") | ascii_upcase)_PRESETS(APPLY) \(map("\\\n    APPLY(\(.record), \(.name), \(.title | tojson), \(.source | if . == null then "nullptr" else tojson end), \(.symbol))") | join(" "))");

# --- [LIMITS]

def limits: . as $book
    | def apart($fields): .name as $name | .pointer != 0 or .either == true or $book.records[.type].notes.slot[0] == "rows" or any($fields[]; .notes.counts[0] == $name);
      def limited($table; $named; $at): .type as $type | $book.records[$type] as $part | ($book.scalars[$type] // if $type | IN("double", "size_t", "uint64_t") then {lane: $type, lanes: 1} else null end) as $scalar
          | if $scalar != null then .count as $count | .notes.parameter | arrays | [.[1:3][].value | if . == null then . elif $scalar.lane != "float" then tojson else tojson | if test("[.eE]") then "\(.)F" else "\(.).0F" end end] as [$least, $most]
                | "        limit<\($scalar.lane | if endswith("_t") then "std::\(.)" else . end)>(\($named | tojson), \(if $at == "" then "0U" else "offsetof(\($table), \($at))" end), \($scalar.lanes * ($count // 1))U, \($least // "-unlimited"), \($most // "unlimited")),"
            elif $part == null or $part.notes.slot != null then empty
            else (if .count == null then "" else range(.count) | "[\(.)]" end) as $index | $part.fields as $fields | $fields[] | select(apart($fields) | not)
                | limited($table; "\($named)\($index).\(.name)" | ltrimstr("."); "\($at)\($index).\(.name)" | ltrimstr(".")) end;
      def table($called; rows): [rows] | select(. != []) | "\ntemplate <>", "auto \($called)() -> std::span<const Limit> {", "    static constexpr std::array rows{", .[], "    };", "    return rows;", "}";
      headers("#include \"graphics/scheduling/limits.hpp\""), "\nnamespace graphics::scheduling {",
      ($book.records | to_entries[] | select(.value != null and ($book.homes[.key] | owned($book.own))) | .key as $record | .value.fields as $fields
          | table("limits_of<\($record)>"; {type: $record, notes: {}} | limited($record; ""; "")),
            ($fields[] | select(apart($fields)) | .name as $name | (if $book.records[.type].notes.slot[0] == "rows" then first($book.records[.type].fields[] | select(.pointer == 1)).type else .type end) as $entry
                | table("limits_in<&\($record)::\($name)>"; {type: $entry, notes} | limited($entry; $name; "")))),
      "\n}";

# --- [SWIFT]

def swift_literal($book): .member as $member | .held | if $member.kind == "choice" then "chosen(\(.[0]) as \({uint32: "UInt32", int32: "Int32", uint16: "UInt16", uint8: "UInt8"}[$member.scalar]))"
    elif $member.lanes == 1 then .[0] | tojson
    else ([$book.records[$member.type].fields[]?.name]) as $names | "\($member.type)(\([to_entries[] | (if $names == [] then "" else "\($names[.key]): " end) + (.value | tojson)] | join(", ")))" end;

def marked($book): def pointing: . as $type | any($book.records[$type].fields[]?; .pointer > 0 or (.type | pointing)); if pointing then "unsafe " else "" end;

def filling: if . == [] then "let" else "var" end;

def swift_lines($book; $record; $at): ($record | marked($book)) as $mark | assigned($book; $record; swift_literal($book)) | "\($at).\(.path | join("."))" as $place
    | if .looks == null then "\($mark)\($place) = \(.text)"
      else .part as $part | .looks as $looks | ($place | gsub("\\W+"; "_")) as $rows | [$looks | to_entries[] | .key as $entry | .value | swift_lines($book; $part; "\($rows)[\($entry)]")] as $lines
          | "\($lines | filling) \($rows) = \($part | marked($book))[\($part)](repeating: \($part)(), count: \($looks | length))", $lines[], "unsafe \($place) = .init(first: kept(\($rows)), count: \($looks | length), offset: 0)" end;

def controls: . as $book | ($ARGS.named.protocols | split(" ")) as [$stored, $listed] | $book.records | keys[] as $record | $record | select($listed != null and ($book.homes[.] | owned($book.own) and (IN($ARGS.named.hidden | paths[]) | not))) | $book.records[.].fields as $fields
    | select(any($fields[]?; .notes != {})) | [$fields[] | {path: .name} + (try member($book; $fields; false) catch empty) | del(.refused, .counts) | (.cases | values) |= stated_cases]
    | "\nextension \($record): \(if $record | marked($book) == "" then "\($stored), @retroactive Decodable, @retroactive Encodable, @retroactive Equatable" else $listed end) { public static var listing: String { ##\"\(tojson)\"## } }";

def swift: $ARGS.named.imports,
    "\nprivate func chosen<Raw, Choice>(_ raw: Raw) -> Choice { unsafe unsafeBitCast(raw, to: Choice.self) }",
    "\nprivate func kept<Row>(_ rows: [Row]) -> UnsafePointer<Row> {\n    let held = UnsafeMutablePointer<Row>.allocate(capacity: rows.count)\n    unsafe held.initialize(from: rows, count: rows.count)\n    return unsafe UnsafePointer(held)\n}",
    controls,
    ([shipped((.name | gsub("_(?<letter>[a-z])"; .letter | ascii_upcase)) as $name | {record, title, source, $name, mark: (.book as $book | .record | marked($book)), lines: [swift_lines(.book; .record; "value")]})] | group_by(.record)[]
        | .[0].record as $record | .[0].mark as $mark | (if $mark == "" then "public" else "public nonisolated(unsafe)" end) as $access
        | "\nextension \($record) {", "    private enum Looks {", (.[] | "        static func `\(.name)`() -> \($record) {", "            \(.lines | filling) value = \($mark)\($record)()", "            \(.lines[])", "            return \($mark)value", "        }"), "    }", (.[] | "    \($access) static let `\(.name)`: \($record) = \($mark)Looks.`\(.name)`()"),
          "    \($access) static let presets: [(name: String, title: String, source: String?, value: \($record))] = \($mark)[\n        \(map("(\(.name | tojson), \(.title | tojson), \(.source | tojson | if . == "null" then "nil" else . end), `\(.name)`)") | join(",\n        "))\n    ]", "}");

# --- [MEASURED]

def filled: if type == "object" and (.measured | type) == "string" then input | if type == "number" then . + 0 else . end elif type == "object" or type == "array" then .[] |= filled else . end;

def dense: .values |= with_entries(if .value | type == "object" then .value |= .counted[:.count * .lanes] else select(any(.value[]; . != 0)) end) | (.rows | values) |= map_values(map(dense)) | (.follows | values) |= map_values(.field |= dense);

# --- [ENTRY_POINTS] ----------------------------------------------------------------------

$ARGS.named.output as $output | if $output == "measured" then filled | del(.state) | .records[].presets[] |= dense else book($ARGS.named; IN($output; "facts", "schema") and joined; claimed) as $book
    | if $output == "schema" then $book | schema elif $output == "constants" then $book | constants elif $output == "limits" then $book | limits elif $output == "swift" then $book | swift else facts($book) end end
