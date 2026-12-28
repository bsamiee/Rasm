include "declarations";
include "presets";
include "listing";

# --- [OPERATIONS] -----------------------------------------------------------------------

# --- [RECORDS]

def stated_cases: map({name, value, title: (.notes.title[0] // (.name | titled)), meaning: (.notes | meaning)} | present);

def listed($record): .key as $path | .value | (.cases | values) |= stated_cases
    | .path = $path | .offset = ("offsetof(\($record), \($path))" | measure) | .stride = (if .count == null then null else "sizeof(\(.type))" | measure end) | present;

def described($book; $name): $book.records[$name].notes as $notes | {
        $name, title: ($notes.title[0] // ($name | sub("^[a-z]+_"; "") | sub("_parameters$"; "") | titled)), meaning: $notes.meaning[0], subject: ($notes | subject), synonyms: $book.synonyms[$name],
        header: ($book.homes[$name].path | relative), family: ($book.homes[$name].path | family($book)), size: ("sizeof(\($name))" | measure)
    } + ($book.records[$name] | stated($book; $name)) + {
        parameters: [$book.fields[$name] | to_entries[] | listed($name)], presets: [($book.constants[$name] // {} | to_entries[] | (.key | short($name)) as $look
            | {name: $look, title: ($look | titled), source: .value.source, values: ([constant_lanes($book; $name; .key; "")] | from_entries)} | present), ($book.looks[] | select(.record == $name) | .preset)]
    } | present;

def facts($read): ($read | .digest = $ARGS.named.interface) as $told | [looks($told; true)] as $looks | ($told | .looks = [$looks[] | select(.preset)]) as $book
    | [$book.fields | keys_unsorted[] as $name | attempted($book; null; described($book; $name))] as $records | attempted($book; null; extended($book)) as $extended
    | accepted($book.own; $book.faults[], ($looks[], $records[], $extended | objects | .refused | values), ($extended | arrays[].faults | values[]))
    | ($ARGS.named.exports | split(" ")) as $exports | {digest: $ARGS.named.digest, records: [$records[] | arrays[]], enumerations: ([($book.fields[][] | .enumeration // empty), ($book.enumerations | keys[] | select($book.homes[.].path | owned($book.own)))] | unique | map(. as $name | $book.enumerations[$name] | {
        $name, title: ($name | sub("^[a-z]+_"; "") | titled), meaning: .notes.meaning[0], header: ($book.homes[$name].path | relative), family: ($book.homes[$name].path | family($book)),
        scalar: $book.scalars[.underlying].scalar, flags: (if .flags then true else null end), cases: (.cases | stated_cases)} | present))}
        + ($extended | arrays[] | del(.faults)) + interface($book; if $exports == [] then exported.functions else $exports end; exported.records);

# --- [LOOKS_AS_CODE]

def steps: [scan("\\w+|\\[\\d+\\]") | if startswith("[") then .[1:-1] | tonumber else . end];

def shipped(made): (.symbolic = true) as $book | [looks($book; .record as $record | .name | IN($book.chosen[$record][]?))] | accepted($book.own; $book.faults[], (.[].refused | values)) | .[] | select(.preset) | .record as $record
    | "\($record | ascii_downcase)_\(.name)" as $symbol | .preset | if [.. | objects | .follows?, .responses?, .pictures?, .measured? | values] == [] and all($book.fields[$record][]; .pointer | not) then . + {$book, $record, $symbol} | made
        else "\($symbol) follows a field, or holds a picture, a pointer or a path, so no constant states it\n" | stderr | empty end;

def assigned($book; $record; literal): def reached: reduce (.[] | strings) as $step ({part: $record}; $book.fields[.part][$step]);
    (.values | to_entries[] | (.key | steps) as $path | ($path | reached) as $member | .value
        | if type == "array" then {$path, held: .} elif .counted then .counted as $lanes | range(0; $lanes | length; $member.lanes) | {path: ($path + [. / $member.lanes]), held: $lanes[.:. + $member.lanes]} else {$path, text: .constant} end
        | if .text == null then .text = ({$member, held} | literal) else . end),
    (.rows // {} | to_entries[] | (.key | steps) as $path | {$path, name: ($path | map(tostring) | join("_")), part: ($path | reached.part), looks: .value});

# --- [C]

def real: tojson | if test("[.eE]") then "\(.)F" else "\(.).0F" end;

def literal: .member as $member | .held | if $member.kind == "choice" then .[0] as $value | first($member.cases[] | select(.value == $value) | .symbol) // "STATIC_CAST(\($member.type), \($value))"
    else map(if $member.scalar == "float32" then real elif $member.scalar == "float16" then "STATIC_CAST(PARAMETER_HALF, \(real))" else tojson end) | if $member.lanes == 1 then .[0] else "{\(join(", "))}" end end;

def braced: if type == "string" then . elif . == null then "{}" elif type == "array" then "{\(map(braced) | join(", "))}" else "{\(to_entries | map(".\(.key) = \(.value | braced)") | join(", "))}" end;

def in_order($book; $record): if type != "object" then . else . as $held | [$book.fields[$record] | to_entries[] | select($held[.key] != null) | .value.part as $part
    | {key, value: ($held[.key] | if type == "array" then map(in_order($book; $part)) else in_order($book; $part) end)}] | from_entries end;

def declared($book; $record; $symbol): reduce assigned($book; $record; literal) as $part ({lists: [], held: null};
        if $part.looks == null then .held |= setpath($part.path; $part.text)
        else "\($symbol)_\($part.name)" as $name | [$part.looks | to_entries[] | "\($name)_\(.key)" as $entry | .value | declared($book; $part.part; $entry)] as $entries
            | if $entries == [] then .held |= setpath($part.path; "{}") else .lists += [$entries[].lists[], "static const \($part.part) \($name)[] = {\($entries | map(.text) | join(", "))};"] | .held |= setpath($part.path; "{.first = \($name), .count = \($entries | length)}") end end)
    | {lists, text: (.held | in_order($book; $record) | braced)};

def headers(first): . as $book | first, (.included[] | select(owned($book.own)) | "#include \"\(relative)\"");

def constants: . as $book | headers("#pragma once"),
    ([shipped(declared(.book; .record; .symbol) + {record, symbol, name, title, source})]
        | (.[] | "PARAMETER_CONSTANT \(.record) \(.symbol) LOOK(\(.name)) = \(.text);" as $constant | if .lists == [] then $constant else "#ifndef __METAL_VERSION__", .lists[], $constant, "#endif" end),
          "#define \($book.own | map(relative) | join(" ") | gsub("\\W+"; "_") | ascii_upcase)_PRESETS(APPLY) \(map("\\\n    APPLY(\(.record), \(.name), \(.title | tojson), \(.source | if . == null then "nullptr" else tojson end), \(.symbol))") | join(" "))");

# --- [LIMITS]

def specialized($called; $row; rows): "\ntemplate <>", "auto \($called)() -> std::span<const \($row)> {", ([rows] | if . == [] then "    return {};" else "    static constexpr std::array rows{", .[], "    };", "    return rows;" end), "}";

def field_members($record): . as $book | any($book.records[$record].fields[]; .notes.supplied and $book.records[.type].notes.slot[0] == "rows") as $made
    | def kind($part): if .notes.field then "field" elif .notes.surface then "surface" elif .type == "field_basis" then "basis"
          elif $part.notes.slot[0] == "picture" then "picture" elif $part.notes.slot[0] == "rows" then (if .notes.supplied then "made" elif $made then "authored" else "rows" end)
          elif .notes.per_piece or .notes.per_surface then "laid" else null end;
      def reached($within; $at): $book.records[$within].fields[]? | $book.records[.type] as $part | "\($at)\(.name)" as $place | kind($part) as $kind
          | if $kind != null then "        field_member{.kind = field_member_kind_\($kind), .offset = offsetof(\($record), \($place)), .size = \(if $part.notes.slot[0] == "rows" then "sizeof(\(first($part.fields[] | select(.pointer == 1) | .type)))" else "sizeof(static_cast<\($record)*>(nullptr)->\($place))" end)},"
            elif $part == null or $part.notes.slot or .pointer != 0 or .count then empty else reached(.type; "\($place).") end;
      reached($record; "");

def ranged: . as $book | ([$book.kinds[] | keys[] | select($book.homes[.].path | owned($book.own))] | unique) as $followed
    | def apart($fields): .name as $name | .pointer != 0 or .either == true or $book.records[.type].notes.slot[0] == "rows" or any($fields[]; .notes.counts[0] == $name);
      def limited($table; $named; $at): .type as $type | $book.records[$type] as $part | ($book.scalars[$type] // if $type | IN("double", "size_t", "uint64_t") then {lane: $type, lanes: 1} else null end) as $scalar
          | if $scalar != null then .count as $count | .notes | select(.parameter | arrays) | limits($book.codes; $scalar.scalar) | (.least, .most) |= (if . == null then . elif $scalar.scalar // "" | startswith("float") then real else tojson end)
                | "        limit<\($scalar.lane | if endswith("_t") then "std::\(.)" else . end)>(\($named | tojson), \(if $at == "" then "0U" else "offsetof(\($table), \($at))" end), \($scalar.lanes * ($count // 1))U, \(.least // "-unlimited"), \(.most // "unlimited")),"
            elif $part == null or $part.notes.slot != null then empty
            else (if .count == null then "" else range(.count) | "[\(.)]" end) as $index | $part.fields as $fields | $fields[] | select(apart($fields) | not)
                | limited($table; "\($named)\($index).\(.name)" | ltrimstr("."); "\($at)\($index).\(.name)" | ltrimstr(".")) end;
      def table($called; rows): [rows] | select(. != []) | specialized($called; "Limit"; .[]);
      headers("#include <array>\n#include <cstddef>\n#include <span>\n\n#include \"graphics/shading/limits.hxx\"", (if $followed == [] then empty else "#include \"graphics/shading/fields/members.hxx\"" end)), ($followed[] as $record | specialized("field_members<\($record)>"; "field_member"; $book | field_members($record))),
      "\nnamespace graphics::shading {",
      ($book.records | to_entries[] | select(.value != null and ($book.homes[.key].path | owned($book.own))) | .key as $record | .value.fields as $fields
          | table("limits_of<\($record)>"; {type: $record, notes: {}} | limited($record; ""; "")),
            ($fields[] | select(apart($fields)) | .name as $name | (if $book.records[.type].notes.slot[0] == "rows" then first($book.records[.type].fields[] | select(.pointer == 1)).type else .type end) as $entry
                | table("limits_in<&\($record)::\($name)>"; {type: $entry, notes} | limited($entry; $name; "")))),
      "\n}";

# --- [SWIFT]

def swift_literal($book): .member as $member | .held | if $member.kind == "choice" then "chosen(\(.[0]) as \($member.scalar | sub("^(?<first>ui|i)"; .first | ascii_upcase)))"
    elif $member.lanes == 1 then .[0] | tojson
    else ([$book.records[$member.type].fields[]?.name]) as $names | "\($member.type)(\([to_entries[] | (if $names == [] then "" else "\($names[.key]): " end) + (.value | tojson)] | join(", ")))" end;

def marked($book): def pointing: . as $type | any($book.records[$type].fields[]?; .pointer > 0 or (.type | pointing)); if pointing then "unsafe " else "" end;

def swift_lines($book; $record; $at): ($record | marked($book)) as $mark | assigned($book; $record; swift_literal($book)) | "\($at).\(.path | join("."))" as $place
    | if .looks == null then "\($mark)\($place) = \(.text)"
      else .part as $part | .looks as $looks | ($place | gsub("\\W+"; "_")) as $rows | [$looks | to_entries[] | .key as $entry | .value | swift_lines($book; $part; "\($rows)[\($entry)]")] as $lines
          | "\(if $lines == [] then "let" else "var" end) \($rows) = \($part | marked($book))[\($part)](repeating: \($part)(), count: \($looks | length))", $lines[], "unsafe \($place) = .init(first: kept(\($rows)), count: \($looks | length), offset: 0)" end;

def modules: $ARGS.named.modules | paths | map(capture("^(?<folder>.*)/module\\.modulemap: *(?<kind>module|exclude header) \"?(?<name>[^ \"]+)"));

def conforming($protocol; $also): if $protocol == null then "" else ": \([$protocol, ($also[] | "@retroactive \(.)")] | join(", "))" end;

def controls: . as $book | ($ARGS.named.protocols | split(" ")) as [$stored, $listed, $chosen] | [modules[] | select(.kind != "module") | "\(.folder)/\(.name)"] as $hidden
    | def shown: map(select($book.homes[.].path as $home | ($home | owned($book.own)) and ($home | IN($hidden[]) | not)))[];
      def referred: any(.[]; .type as $type | if .pointer > 0 then ($book.records | has($type)) and $book.records[$type] == null else ($book.records[$type].fields // [] | referred) end);
      def text: "    public static var listing: String { ##\"\(tojson)\"## }";
      ($book.records | keys | shown as $record | $book.records[$record].fields as $fields | select(any($fields[]?; .notes != {}))
          | ($record | marked($book)) as $mark | (if $fields | referred then null else $listed end) as $listing
          | "\nextension \($record)\(if $mark == "" then conforming($stored; ["Decodable", "Encodable", "Equatable"]) else conforming($listing | if . == null then . else "@unsafe \(.)" end; []) end) {",
            (select($listing != null) | "    public static var storage: RecordStorage<Self> { \($mark).init() }"),
            ([$fields[] | {path: .name} + (try member($book; $fields; false) catch empty) | del(.refused, .counts) | (.cases | values) |= stated_cases] | text), "}"),
      ($book.enumerations | keys | shown as $enum | "\nextension \($enum)\(conforming($chosen; ["Decodable", "Encodable"])) {", ($book.enumerations[$enum].cases | stated_cases | text),
          (if $chosen == null then empty else "    public init(from decoder: any Decoder) throws(any Error) { self = try .read(from: decoder) }", "    public func encode(to encoder: any Encoder) throws(any Error) { try write(to: encoder) }" end), "}");

def swift: . as $book | (modules[] | select(.kind == "module") | "public import \(.name)"), $ARGS.named.imports,
    "\nprivate func chosen<Raw, Choice>(_ raw: Raw) -> Choice { unsafe unsafeBitCast(raw, to: Choice.self) }",
    "\nprivate func kept<Row>(_ rows: [Row]) -> UnsafePointer<Row> {\n    let held = UnsafeMutablePointer<Row>.allocate(capacity: rows.count)\n    unsafe held.initialize(from: rows, count: rows.count)\n    return unsafe UnsafePointer(held)\n}",
    controls,
    (.constants |= with_entries(.key as $type | (.value[].symbol | select(startswith("\($type)_"))) |= "\($type).\(short($type))")
     | [shipped((.name | gsub("_(?<letter>[a-z])"; .letter | ascii_upcase)) as $name
         | {record, title, source, $name, property: (if any(.book.records[.record].fields[]; .name == $name) then $name + "Preset" else $name end), mark: (.book as $book | .record | marked($book)), lines: [swift_lines(.book; .record; "value")]})] | group_by(.record)[]
        | .[0].record as $record | .[0].mark as $mark | (if $mark == "" or any($book.records[$record].fields[]; .either) then "public" else "public nonisolated(unsafe)" end) as $access
        | "\nextension \($record) {", "    private enum Looks {", (.[] | "        static func `\(.name)`() -> \($record) {", "            \(if .lines == [] then "let" else "var" end) value = \($mark)\($record)()", "            \(.lines[])", "            return \($mark)value", "        }"), "    }", (.[] | "    \($access) static let `\(.property)`: \($record) = \($mark)Looks.`\(.name)`()"),
          "    \($access) static let presets: [(name: String, title: String, source: String?, value: \($record))] = \($mark)[\n        \(map("(\(.name | tojson), \(.title | tojson), \(.source | tojson | if . == "null" then "nil" else . end), `\(.property)`)") | join(",\n        "))\n    ]", "}");

# --- [MEASURED]

def filled: if type == "object" and (.measured | type) == "string" then .scalar as $scalar | input | if $scalar == null then . elif type == "array" then (.. | numbers | select(floor != .)) |= shortest($scalar) else shortest($scalar) end elif type == "object" or type == "array" then .[] |= filled else . end;

def dense: .values |= with_entries(if .value | type == "object" then .value |= .counted[:.count * .lanes] else select(any(.value[]; . != 0)) end) | (.rows | values) |= map_values(map(dense)) | (.follows | values) |= map_values(.field |= dense);

# --- [ENTRY_POINTS] ----------------------------------------------------------------------

$ARGS.named as $given | {h: true, swift: true, cpp: true}[$given.output] as $code | if $given.output == "measured" then filled | del(.state) | .records[].presets[] |= dense
    else book($given; $code == null and (joined or (.name as $name | any(.kinds[]; has($name)))); claimed) | if $code == null then facts(.) elif $given.output == "h" then constants elif $given.output == "cpp" then ranged else swift end end
