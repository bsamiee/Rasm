include "declarations";
include "presets";
include "listing";

# --- [OPERATIONS] -----------------------------------------------------------------------

# --- [RECORDS]

def present: with_entries(select(.value != null));

def measured($type): if . == null then null elif $type == "float32" then {measured: "FLOAT(\(.))"} else . end;

def stated_cases: map({name, title: (.notes.title[0] // (.name | titled)), value, meaning: .notes.meaning[0]} | present);

def member($book; $record): .key as $name | .value as $member | $member.scalar as $scalar | ($scalar // "float32") as $lane | {
        path: $name, type: $member.type, title: $member.title, kind: ($member.names | if . == null then $member.kind elif IN("surface", "word") then . else "entry" end), offset: {measured: "NUMBER(offsetof(\($record), \($name)))"},
        count: $member.count, stride: (if $member.count == null then null else {measured: "NUMBER(sizeof(\($member.type)))"} end),
        part: ($member.part // ($member.names | if IN("surface", "word") then null else . end)), scalar: $scalar, lanes: $member.lanes, lane_names: $member.lane_names,
        unit: $member.unit, code: (if $member.unit == null then null else $book.codes[$member.unit] end),
        least: ($member.least | measured($lane)), most: ($member.most | measured($lane)),
        usual_least: ($member.usual_least | measured($lane)), usual_most: ($member.usual_most | measured($lane)),
        input: ($member.input | if . == null then null else {unit, code: $book.codes[.unit], least: (.least | measured("float32")), most: (.most | measured("float32"))} | present end),
        when: $member.when, enumeration: $member.enumeration, flags: $member.flags, cases: ($member.cases | if . == null then null else stated_cases end),
        counts: $member.counts, share: $member.share, seed: $member.seed, per_piece: $member.per_piece, supplied: $member.supplied,
        subject: $member.subject, meaning: (if $member.meaning == "" then null else $member.meaning end)
    } | present;

def facts($read): ($read | .digest = $ARGS.named.interface | .claims = (reduce ($ARGS.named.documents[] | .path as $path | .content | to_entries[] | select(.key | IN(claimed[])) | {key, path: $path, value}) as $claim ({}; .[$claim.key] += [$claim]))) as $book
    | accepted($book.chosen | keys[] | select(IN("$schema", "synonyms", claimed[]) or $book.records[.] != null | not) | "\($book.stated[.]): error: \(.) names no record of the headers beside it") as $_
    | (reduce looks($book; true; {record, preset: preset}) as $look ({}; .[$look.record] += [$look.preset])) as $presets
    | {
        digest: $ARGS.named.digest,
        records: [$book.fields | to_entries[] | .key as $name | $book.records[$name].notes as $notes | {
            name: $name, title: ($notes.title[0] // ($name | sub("^[a-z]+_"; "") | sub("_parameters$"; "") | titled)), meaning: $notes.meaning[0], subject: ($notes | subject), synonyms: $book.synonyms[$name], family: ($book.homes[$name] | family($book)), size: {measured: "NUMBER(sizeof(\($name)))"}
        } + ($book.records[$name] | stated($book; $name)) + {
            parameters: [.value | to_entries[] | member($book; $name)],
            presets: ([$book.constants[$name] // {} | to_entries[] | (.key | short($name)) as $look | {name: $look, title: ($look | titled), source: .value.source, values: ([constant_lanes($book; $name; .key; "")] | from_entries)} | present] + ($presets[$name] // []))
        } | present],
        enumerations: ([$book.fields | to_entries[] | .value[] | .enumeration // empty] | unique | map(. as $name | $book.enumerations[$name] | {
            name: $name, title: ($name | sub("^[a-z]+_"; "") | titled), meaning: .notes.meaning[0], family: ($book.homes[$name] | family($book)), flags: (if .flags then true else null end),
            cases: (.cases | stated_cases)} | present))
    } + (($ARGS.named.exports | split(" ")) as $exports | if $exports == [] then {} else interface($book; $exports; []; []) end) + extended($book);

# --- [SCHEMA]

def reference: {"$ref": "#/$defs/\(.)"};

def number($member): {type: (if $member.scalar // "float32" == "float32" then "number" else "integer" end), minimum: $member.least, maximum: $member.most} | with_entries(select(.value != null));

def lanes($member): number($member) as $number | if $member.lanes == 1 and $member.count == null then $number
    else {type: "array", items: (if $member.count == null or $member.lanes == 1 then $number else {anyOf: [$number, lanes($member | .count = null)]} end), minItems: (if $member.count == null then $member.lanes else 0 end), maxItems: ($member.lanes * ($member.count // 1))} end;

def answers($member): {type: "array", items: {type: "array", prefixItems: [{type: "number"}, lanes($member)], minItems: 2, maxItems: 2}};

def list($member; $drawn): ($member.part | reference | if $drawn then {anyOf: [., {type: "string", description: "A row of names of one character each"}]} else . end) as $entry | {anyOf: [{type: "array", items: $entry} + (if $member.count == null then {} else {maxItems: $member.count} end), {type: "object", additionalProperties: {anyOf: [$entry, {type: "null"}]}}]};

def indexed: {type: "object", patternProperties: {"^\\[[0-9]+\\]$": true}, additionalProperties: false};

def followed($member): {type: "object", properties: {
    field: {type: "object", properties: {stage: {type: "string"}}},
    lane: {enum: ["x", "y", "z", "w", "each", "luminance"]}, knots: answers($member), value: lanes($member), blend: {type: "string"}, measure: {type: "string"}, reach: {type: "string"}, follows: {type: "boolean"}, extent: {type: "array", items: {type: "number"}, minItems: 2, maxItems: 2}}, additionalProperties: false};

def stated($book): . as $member
    | if .kind == "rows" or (.kind == "part" and .count != null) then list($member; ($book.fields[$member.part] | to_entries | length == 1 and .[0].value.names != null and .[0].value.names != "word"))
      elif .kind == "part" then .part | reference
      elif .kind == "field" then {type: "object", properties: {stage: {type: "string"}}}
      elif .kind == "picture" then {anyOf: [{type: "string", description: "Path of the picture"}, (select($book.records[$member.type].notes.slot != null) | followed({lanes: 4}))]}
      elif .kind == "choice" then {enum: (.cases | map(.name))} | if $member.flags then {anyOf: [., {type: "array", items: .}]} else . end
      elif .kind == "response" then {anyOf: [lanes($member), answers($member), {type: "object", properties: {knots: answers($member), blend: {type: "string"}, measure: {type: "string"}}, additionalProperties: false}]}
      elif .names != null then {anyOf: [lanes($member), {type: "string", description: (if .names == "word" then "A word other lists join it by" elif .names == "surface" then "Name of a surface" else "Name of an entry of \($member.names)" end)}]}
      else {anyOf: [lanes($member), (($book.constants[.type] // {} | keys) | if . == [] then empty else {enum: .} end), followed($member), indexed]} end
    | . + ({title: $member.title, description: (if $member.meaning == "" then null else $member.meaning end)} | with_entries(select(.value != null)));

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
                properties: ({base: $names, name: {type: "string"}, title: {type: "string"}, family: {type: "string"}, synonyms: {type: "array", items: {type: "string"}}, source: {type: "string", description: "Where a measured value comes from"}}
                    + ($book.fields[$record] | with_entries(select((.value.supplied | not) and .key != "name")) | map_values(stated($book)))),
                additionalProperties: false
            }]
        }}) | from_entries)
    };

# --- [CONSTANTS]

def literal($member): if $member.kind == "choice" then .[0] as $value | first($member.cases[] | select(.value == $value) | .symbol) // "(\($member.type))\($value)"
    elif $member.scalar == "float32" then map(tojson | if test("[.e]") then "\(.)F" else "\(.).0F" end) else map(tojson) end
    | if type == "string" then . elif $member.lanes == 1 then .[0] else "{\(join(", "))}" end;

def braced: if type == "string" then . elif . == null then "{}" elif type == "array" then "{\(map(braced) | join(", "))}" else "{\(to_entries | map(".\(.key) = \(.value | braced)") | join(", "))}" end;

def steps: [scan("\\w+|\\[\\d+\\]") | if startswith("[") then .[1:-1] | tonumber else . end];

def reached($book; $record): reduce (.[] | strings) as $step ({part: $record}; $book.fields[.part][$step]);

def entries($member): [.counted | range(0; length; $member.lanes) as $first | .[$first:$first + $member.lanes]];

def in_order($book; $record): if type != "object" then . else . as $held | [$book.fields[$record] | to_entries[] | select($held[.key] != null) | .value.part as $part
    | {key, value: ($held[.key] | if type == "array" then map(in_order($book; $part)) else in_order($book; $part) end)}] | from_entries end;

def declared($book; $record; $symbol): [.rows // {} | to_entries[] | (.key | steps) as $path | "\($symbol)_\(.key | gsub("\\W+"; "_"))" as $name | ($path | reached($book; $record).part) as $part
        | [.value | to_entries[] | .key as $index | .value | declared($book; $part; "\($name)_\($index)")]
        | {$path, text: "{\($name), \(length)}", before: [.[].before[], "PRESET \($part) \($name)[] = {\(map(.text) | join(", "))};"]}] as $lists
    | {before: [$lists[].before[]], text: (reduce (.values | to_entries[]) as $value (null; ($value.key | steps) as $path | ($path | reached($book; $record)) as $member
        | setpath($path; $value.value | if type == "array" then literal($member) elif .counted then [entries($member)[] | literal($member)] else .constant end))
        | reduce $lists[] as $list (.; setpath($list.path; $list.text)) | in_order($book; $record) | braced)};

def shipped(made): (.symbolic = true) as $book | looks($book; .record as $record | .name | IN($book.chosen[$record][]?);
    .record as $record | "\($record | ascii_downcase)_\(.name)" as $symbol | preset | if [.. | objects | .follows?, .responses?, .pictures? | select(. != null)] == [] then . + {$book, $record, $symbol} | made
        else "\($symbol) follows a field or holds a picture, so no constant states it\n" | stderr | empty end);

def constants: [shipped(.symbol as $symbol | declared(.book; .record; $symbol) + {record, symbol, name, title, source})]
    | (.[] | "PRESET \(.record) \(.symbol) = \(.text);" as $constant | if .before == [] then $constant else "#ifndef __METAL_VERSION__", .before[], $constant, "#endif" end),
      "#define \($ARGS.named.package | gsub("\\W+"; "_") | ascii_upcase)_PRESETS(APPLY) \(map("\\\n    APPLY(\(.record), \(.name), \(.title | tojson), \(.source | if . == null then "nullptr" else tojson end), \(.symbol))") | join(" "))";

# --- [SWIFT]

def swift_literal($book; $member): if $member.kind == "choice" then "chosen(\(.[0]) as \({uint32: "UInt32", int32: "Int32", uint16: "UInt16", uint8: "UInt8"}[$member.scalar]))"
    elif $member.lanes == 1 then .[0] | tojson
    else ([$book.records[$member.type].fields[]?.name]) as $names | "\($member.type)(\([to_entries[] | (if $names == [] then "" else "\($names[.key]): " end) + (.value | tojson)] | join(", ")))" end;

def swift_value($book; $record): "{\n    var value = \($record)()\n    \([
        (.values | to_entries[] | (.key | steps) as $path | ($path | reached($book; $record)) as $member | (["value"] + $path | join(".")) as $at
            | if .value | type == "array" then "\($at) = \(.value | swift_literal($book; $member))"
              elif .value.counted then .value | entries($member) | to_entries[] | "\($at).\(.key) = \(.value | swift_literal($book; $member))"
              else "\($at) = \(.value.constant)" end),
        (.rows // {} | to_entries[] | (.key | steps) as $path | ($path | reached($book; $record).part) as $part
            | "\(["value"] + $path | join(".")) = unsafe .init(first: kept([\(.value | map(swift_value($book; $part)) | join(", "))]), count: \(.value | length), offset: 0)")
    ] | join("\n    "))\n    return value\n}()";

def swift: ($ARGS.named.modules | split(" ")[] | "public import \(.)"),
    "\nprivate func chosen<Raw, Choice>(_ raw: Raw) -> Choice { unsafe unsafeBitCast(raw, to: Choice.self) }",
    "\nprivate func kept<Row>(_ rows: [Row]) -> UnsafePointer<Row> {\n    let held = UnsafeMutablePointer<Row>.allocate(capacity: rows.count)\n    unsafe held.initialize(from: rows, count: rows.count)\n    return unsafe UnsafePointer(held)\n}",
    ([shipped({record, title, source, name: (.name | gsub("_(?<letter>[a-z])"; .letter | ascii_upcase)), value: swift_value(.book; .record)})] | group_by(.record)[] | "\nextension \(.[0].record) {",
        (.[] | "    public nonisolated(unsafe) static let `\(.name)`: \(.record) = \(.value | gsub("\n"; "\n    "))"),
        "    public nonisolated(unsafe) static let presets: [(name: String, title: String, source: String?, value: \(.[0].record))] = [\n        \(map("(\(.name | tojson), \(.title | tojson), \(.source | tojson | if . == "null" then "nil" else . end), `\(.name)`)") | join(",\n        "))\n    ]", "}");

# --- [MEASURED]

def filled: if type == "object" and has("measured") then input | if type == "number" then . + 0 else . end elif type == "object" or type == "array" then .[] |= filled else . end;

def dense: .values |= with_entries(if .value | type == "object" then .value |= .counted[:.count * .lanes] else select(any(.value[]; . != 0)) end) | if .rows then .rows |= map_values(map(dense)) else . end
    | if .follows then .follows |= map_values(.field |= dense) else . end;

def flat: (.records | INDEX(.name)) as $records
    | def known: (.supplied | not) and (.kind | IN("number", "color", "choice", "entry", "surface", "word"));
      def control: {scalar, lanes, path, offset, color: (.kind == "color"), meaning: (.meaning // ""), unit: (.unit // 0), code: (.code // "1")}
          + (if .kind == "choice" then {least: (.cases | map(.value) | min), most: (.cases | map(.value) | max), enumeration, cases: (.cases | map({name, value}))} else {least, most, usual_least, usual_most} | with_entries(select(.value != null)) end);
      def stated: .name as $name | [walk($records; $name; ""; 0)] as $rows | {
          name, size, parameters: [$rows[] | select(known) | control], parts: [$rows[] | select(.kind == "part") | {path, offset, part}],
          presets: [.presets // [] | .[] | {name, source, names, values: (.values | with_entries(select(.key as $path | any($rows[]; .path == $path and known))))} | with_entries(select(.value != null))]
      } + (if .role then {role, width, surfaces} else {} end);
      . + {stages: [.records[] | select(.role) | stated], parts: [.records[] | select(.role | not) | stated]};

def measured: filled | del(.state) | .records[].presets[] |= dense | if .channels then flat else . end;

# --- [ENTRY_POINTS] ----------------------------------------------------------------------

$ARGS.named.output as $output | if $output == "measured" then measured else book($ARGS.named; IN($output; "facts", "schema") and joined) as $book
    | if $output == "schema" then $book | schema elif $output == "constants" then $book | constants elif $output == "swift" then $book | swift else facts($book) end end
