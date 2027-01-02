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

def member_at($book; $record): reduce (.[] | strings) as $step ({part: $record}; .part as $owner | $book.fields[$owner][$step] + {$owner});

def shipped(eligible; made): (.symbolic = true) as $book
    | def fixed($record): .follows == null and .responses == null and .pictures == null
          and all(.rows // {} | to_entries[]; (.key | steps) as $path | ($path | member_at($book; $record)) as $member
              | ($member.pointer != true or ($member.count == 1 and any($book.records[$member.owner].fields[]; .name == $path[-1] and (.clang | startswith("const ")))))
              and (.value | type == "array" and all(.[]; fixed($member.part))));
      [looks($book; .record as $record | eligible and (.name | IN($book.chosen[$record][]?)))]
    | accepted($book.own; $book.faults[], (.[].refused | values)) | .[] | select(.preset) | .record as $record
    | "\($record | ascii_downcase)_\(.name)" as $symbol | .preset | if fixed($record) then . + {$book, $record, $symbol} | made
        else "\($symbol) follows a field or holds a response, picture, dynamic pointer or path, so no constant states it\n" | stderr | empty end;

def assigned($book; $record; literal):
    (.values | to_entries[] | (.key | steps) as $path | ($path | member_at($book; $record)) as $member | .value
        | if type == "array" then {$path, held: .} elif .choice then {$path, held: .choice} elif .counted then .counted as $lanes | range(0; $lanes | length; $member.lanes) | {path: ($path + [. / $member.lanes]), held: $lanes[.:. + $member.lanes]} else {$path, text: .constant} end
        | if .text == null then .text = ({$member, held} | literal) else . end),
    (.rows // {} | to_entries[] | (.key | steps) as $path | {$path, name: ($path | map(tostring) | join("_")), looks: .value} + ($path | member_at($book; $record) | {part, pointer}));

# --- [C]

def real: tojson | if test("[.eE]") then "\(.)F" else "\(.).0F" end;

def literal: .member as $member | .held | if $member.kind == "choice" then
        if length == 1 then .[0].symbol else "STATIC_CAST(\($member.type), \(map(.symbol) | join(" | ") | select(. != "") // "0"))" end
    else map(if $member.scalar == "float32" then real elif $member.scalar == "float16" then "STATIC_CAST(PARAMETER_HALF, \(real))" else tojson end) | if $member.lanes == 1 then .[0] else "{\(join(", "))}" end end;

def braced: if type == "string" then . elif . == null then "{}" elif type == "array" then "{\(map(braced) | join(", "))}" else "{\(to_entries | map(".\(.key) = \(.value | braced)") | join(", "))}" end;

def in_order($book; $record): if type != "object" then . else . as $held | [$book.fields[$record] | to_entries[] | select($held[.key] != null) | .value.part as $part
    | {key, value: ($held[.key] | if type == "array" then map(in_order($book; $part)) else in_order($book; $part) end)}] | from_entries end;

def declared($book; $record; $symbol): reduce assigned($book; $record; literal) as $part ({lists: [], held: null};
        if $part.looks == null then .held |= setpath($part.path; $part.text)
        else "\($symbol)_\($part.name)" as $name | [$part.looks | to_entries[] | "\($name)_\(.key)" as $entry | .value | declared($book; $part.part; $entry)] as $entries
            | if $entries == [] then .held |= setpath($part.path; "{}") else .lists += [$entries[].lists[], "static const \($part.part) \($name)[] = {\($entries | map(.text) | join(", "))};"]
              | .held |= setpath($part.path; if $part.pointer then $name else "{.first = \($name), .count = \($entries | length)}" end) end end)
    | {lists, text: (.held | in_order($book; $record) | braced)};

def headers(first): . as $book | first, (.included[] | select(owned($book.own)) | "#include \"\(relative)\"");

def constants: . as $book | headers("#pragma once"),
    ([shipped(true; declared(.book; .record; .symbol) + {record, symbol, name, title, source})]
        | (.[] | "PARAMETER_CONSTANT \(.record) \(.symbol) LOOK(\(.name)) = \(.text);" as $constant | if .lists == [] then $constant else "#ifndef __METAL_VERSION__", .lists[], $constant, "#endif" end),
          "#define \($book.own | map(relative) | join(" ") | gsub("\\W+"; "_") | ascii_upcase)_PRESETS(APPLY) \(map("\\\n    APPLY(\(.record), \(.name), \(.title | tojson), \(.source | if . == null then "nullptr" else tojson end), \(.symbol))") | join(" "))");

# --- [LIMITS]

def indices_of: reduce .[] as $dimension ([""]; [.[] as $prefix | range($dimension) | "\($prefix)[\(.)]"]);

def specialized($called; $row; rows): "\ntemplate <>", "auto \($called)() -> std::span<const \($row)> {", ([rows] | if . == [] then "    return {};" else "    static constexpr std::array rows{", .[], "    };", "    return rows;" end), "}";

def field_members($record): . as $book | any($book.records[$record].fields[]; .notes.supplied and slot($book.records[.type]) == "rows") as $made
    | def kind($part): if .notes.field then "field" elif .notes.surface then "surface" elif .type == "field_basis" then "basis"
          elif slot($part) == "picture" then "picture" elif slot($part) == "rows" then (if .notes.supplied then "made" elif $made then "authored" else "rows" end)
          elif .notes.per_piece or .notes.per_surface then "laid" else null end;
      def reached($within; $at): $book.records[$within].fields[]? | $book.records[.type] as $part | "\($at)\(.name)" as $place | kind($part) as $kind
          | if $kind != null then "        field_member{.kind = field_member_kind_\($kind), .offset = offsetof(\($record), \($place)), .size = \(if slot($part) == "rows" then "sizeof(\($part | row_type))" else "sizeof(static_cast<\($record)*>(nullptr)->\($place))" end)},"
            elif $part == null or slot($part) or .pointer != 0 or .count then empty else reached(.type; "\($place).") end;
      reached($record; "");

def ranged: . as $book | ([$book.kinds[] | keys[] | select($book.homes[.].path | owned($book.own))] | unique) as $followed
    | def apart($fields): .name as $name | .pointer != 0 or .either == true or slot($book.records[.type]) == "rows" or any($fields[]; .notes.counts[0] == $name);
      def number: ($book.enumerations[.].underlying // .) as $lane | $book.scalars[$lane] //
          ($lane | select(test("^(?:bool|double|size_t|u?int(?:8|16|32|64)_t)$")) | {$lane, lanes: 1, scalar: (if . == "double" then "float64" else rtrimstr("_t") end)}) // null;
      def limited($table; $named; $at): .type as $type | $book.records[$type] as $part | ($type | number) as $scalar
          | if $scalar != null then (.dimensions // []) as $dimensions
                | (if $scalar.lanes == 3 and $book.records[$type] == null then ($dimensions | indices_of[]) else "" end) as $index
                | (if $index == "" then reduce $dimensions[] as $extent (1; . * $extent) else 1 end) as $count
                | .notes | select(.parameter | arrays) | limits($book.codes; $scalar.scalar)
                | (.least, .most | values) |= (if type == "string" then . + ".0" elif $scalar.scalar | IN("float32", "float16") then real else tostring end)
                | "        limit<\($scalar.lane | if endswith("_t") then "std::\(.)" else . end)>(\($named + $index | tojson), \(if $at == "" then "0U" else "offsetof(\($table), \($at)\($index))" end), \($scalar.lanes * $count)U, \(.least // "-unlimited"), \(.most // "unlimited")),"
            elif $part == null or $part.notes.slot != null then empty
            else (.dimensions // [] | indices_of[]) as $index | $part.fields as $fields | $fields[] | select(apart($fields) | not)
                | limited($table; "\($named)\($index).\(.name)" | ltrimstr("."); "\($at)\($index).\(.name)" | ltrimstr(".")) end;
      def table($called; rows): [rows] | select(. != []) | specialized($called; "Limit"; .[]);
      headers("#include <array>\n#include <cstddef>\n#include <span>\n\n#include \"graphics/shading/limits.hxx\"", (if $followed == [] then empty else "#include \"graphics/shading/fields/members.hxx\"" end)), ($followed[] as $record | specialized("field_members<\($record)>"; "field_member"; $book | field_members($record))),
      "\nnamespace graphics::shading {",
      ($book.records | to_entries[] | select(.value != null and ($book.homes[.key].path | owned($book.own))) | .key as $record | .value.fields as $fields
          | table("limits_of<\($record)>"; {type: $record, notes: {}} | limited($record; ""; "")),
            ($fields[] | select(apart($fields)) | .name as $name | (if slot($book.records[.type]) == "rows" then $book.records[.type] | row_type else .type end) as $entry
                | table("limits_in<&\($record)::\($name)>"; {type: $entry, notes} | limited($entry; $name; "")))),
      "\n}";

# --- [SWIFT_MODULES]

def declared_module($folder):
    def path_in: (if startswith("/") then . else "\($folder)/\(.)" end)
        | reduce (split("/")[] | select(. != ".")) as $part ([]; if $part == ".." then .[:-1] else . + [$part] end) | join("/");
    join("\n") | gsub("(?<quoted>\"(?:[^\"\\\\]|\\\\.)*\")|//[^\\n]*|/\\*(?m:.*?)\\*/"; .quoted // " ")
    | {name: (gsub("\"(?:[^\"\\\\]|\\\\.)*\""; " ") | capture("\\bmodule\\s+(?<name>\\w+)").name
            // ("\($folder)/module.modulemap:1: error: missing module declaration\n" | halt_error)), $folder,
        headers: [scan("\\b(?:(exclude|private|umbrella)\\s+)?(?:textual\\s+)?(header|umbrella)\\s+(\"(?:[^\"\\\\]|\\\\.)*\")")
            | {path: (.[2] | fromjson | path_in), directory: (.[1] == "umbrella"), hidden: (.[0] | IN("exclude", "private"))}]};

def modules($given; $imports): . as $book | $given.sources[0] as $sources
    | def physical: $book.links[.] // .;
      def under($directory): ($book.files[], ($book.links | keys[])) | select(startswith("\($directory)/")) | physical;
      [$sources | keys[] | select(endswith("/module.modulemap")) | . as $file | $sources[$file] | declared_module($file | rtrimstr("/module.modulemap"))] as $maps
    | [$imports[] | select(.folder and (.folder | IN($maps[].folder) | not)) | . as {$name, $folder}
        | (first(("\($folder)/\($name).h", "\($folder)/\($name)/\($name).h") | physical | select(in($sources))) // $folder) as $entry
        | {$name, $folder, headers: [{path: $entry, directory: ($entry == $folder)}]}] as $generated
    | [($maps + $generated | sort_by(.folder | length)[]) as $module
        | ($module.headers | map(select(.hidden).path | physical)) as $hidden
        | INDEX(under($module.folder) | select(IN($hidden[]) | not); .) as $local
        | ([$module.headers[] | select(.hidden | not) | if .directory then under(.path) else .path | physical end] - $hidden
            | reached($book.inclusions[.][]? | select(in($local))))[]
        | {key: ., value: ($module | {name, folder})}] | from_entries;

def source($given): (., .spelling?) | objects | select(.path and .line and .col) | (.col - 1) as $bytes
    | $given.sources[0][.path][.line - 1:] | arrays | select(length > 0) | .[0] as $line
    | ($bytes | until(. == 0 or ($line[:.] | utf8bytelength) <= $bytes; . - 1)) as $start
    | .[0] = $line[$start:] | join("\n");

def swift_name($given): .swift | objects | .name // first(source($given)
    | capture("^(?:(?:clang::)?(?:__)?swift_name(?:__)?\\s*\\(\\s*\"(?<name>[\\w.]+)\"|(?:NS|CF)_SWIFT_NAME\\s*\\(\\s*(?<sdk>[\\w.]+)|(?:MEMBER|PRESETS?)\\s*\\(\\s*(?<type>\\w+)\\s*,\\s*(?<member>\\w+))")
    | .name // .sdk // "\(.type).\(.member)")
    // (select($given.sources[0][.path // ""]) | "\(.path):\(.line): error: cannot resolve Swift name at column \(.col)\n" | halt_error);

def imported($given): .own as $own | .own += [.links | to_entries[] | select(.key | owned($own)) | .value] | . as $book
    | [$given.imports | paths[] | capture("^(?<access>\\w+) import (?<name>\\w+)(?:\\t(?<folder>.+))?$")] as $imports
    | modules($given; $imports) as $modules
    | def declarations: with_entries(.key as $name | select($book.homes[$name] != null)
        | .value += {imported: (.value | swift_name($given) // $name)});
      def choice: .imported as $name | . as $choice
        | .cases |= map((swift_name($given) // null) as $spelling
            | .imported = (if $spelling != null and ($spelling | contains(".")) then $spelling
                elif $choice.scoped or $choice.flags then "\($name).\($spelling // .name)" else $spelling // .symbol end));
      def visible: with_entries($book.homes[.key].path as $home
          | select(($home | owned($book.own)) and $modules[$home] != null
              and ($imports == [] or $modules[$home].folder == $imports[0].folder)));
      def data: .fields != [] and any(.fields[]; .callback != true);
      .modules = $modules | .candidates = $imports
      | .records += (.records | declarations | map_values(
            .equatable = any(.attributes[]? | source($given); test("^EQUATABLE\\b|^(?:clang::)?(?:__)?swift_attr(?:__)?\\s*\\(\\s*\"conforms_to:Swift\\.Equatable\""))
            | .fields[] |= (.imported = (swift_name($given) // .name | split(".")[-1]))))
      | .enumerations |= (declarations | map_values(choice))
      | .symbols = INDEX(.constants | to_entries[] | .key as $type | .value[] | {symbol, home, $type, imported: (swift_name($given) // .symbol)}; .symbol)
      | . as $named | .selection = ({records: (.records | visible | map_values(select(data))), enumerations: (.enumerations | visible)} | selection($named));

# --- [SWIFT_PRESETS]

def marked($book):
    def pointing: any($book.records[.].fields[]?; .pointer > 0 or (.type | pointing));
    if pointing then "unsafe " else "" end;

def swift_literal($book): .member as $member | .held
    | if $member.kind == "choice" then $book.enumerations[$member.type] as $enum
        | map(.symbol as $symbol | first($enum.cases[] | select(.symbol == $symbol))) as $cases
        | if $enum.flags and (length != 1 or .[0].value == 0) then
            "\($enum.imported)(rawValue: \($cases | map(select(.value != 0) | "\(.imported).rawValue") | join(" | ") | select(. != "") // "0"))"
          else $cases[0].imported end
      elif $member.lanes == 1 then .[0] | tostring
      else ([$book.records[$member.type].fields[]? | .imported // .name]) as $names
        | ".init(\([to_entries[] | (if $names == [] then "" else "\($names[.key]): " end) + (.value | tostring)] | join(", ")))" end;

def swift_lines($book; $record; $at): ($record | marked($book)) as $mark
    | assigned($book; $record; swift_literal($book))
    | (reduce .path[] as $step ({place: $at, type: $record};
        if $step | type == "number" then .place += (if .dimensions[0] == 1 then "" else ".\($step)" end) | .dimensions |= .[1:]
        else first($book.records[.type].fields[] | select(.name == $step)) as $field
            | {place: "\(.place).\($field.imported // $step)", type: $field.type, dimensions: $field.dimensions} end)) as $address
    | $address.place as $place
    | if .looks != null then .part as $part | .looks as $looks | ($place | gsub("\\W+"; "_")) as $rows
        | if $looks == [] then {text: "unsafe \($place) = \(if .pointer then "nil" else ".init(first: nil, count: 0, offset: 0)" end)"}
          else [$looks | to_entries[] | .key as $entry | .value | swift_lines($book; $part; "\($rows)[\($entry)]")] as $lines
            | ($book.records[$part].imported // $part) as $element
            | {use: $book.homes[$part], text: "\(if $lines == [] then "let" else "var" end) \($rows) = \($part | marked($book))[\($element)](repeating: \($element)(), count: \($looks | length))"},
              $lines[], {backing: true, text: "unsafe \($place) = \(if .pointer then "kept(\($rows))" else ".init(first: kept(\($rows)), count: \($looks | length), offset: 0)" end)"} end
      elif has("held") then {use: (if $book.enumerations[$address.type] != null then $book.homes[$address.type] else null end), text: "\($mark)\($place) = \(.text)"}
      else (.text | split(".")) as $parts | $book.symbols[$parts[0]] as $constant
        | (reduce $parts[1:][] as $name ($constant; . as $base | first($book.records[.type].fields[] | select(.name == $name))
            | .imported = "\($base.imported).\(.imported // $name)")) as $value
        | {constant: $parts[0], use: $constant.home, text: "\($mark)\($place) = \($value.imported)"} end;

def swift_looks: . as $book
    | [shipped(.record | IN($book.selection.looks[]);
        (.name | gsub("_(?<letter>[a-z])"; .letter | ascii_upcase) | (.[:1] | ascii_downcase) + .[1:]) as $name | .record as $record
        | {record, type: $book.records[$record].imported, title, source, $name, at: ({at: "\($record).\(.name)"} | located($book; null)),
            property: (if any($book.records[$record].fields[]; .imported == $name) then $name + "Preset" else $name end),
            mark: ($record | marked($book)), lines: [swift_lines($book; $record; "value")]})];

def presets:
    (select(any(.[].lines[]; .backing)) |
        "\nprivate func kept<Row>(_ rows: [Row]) -> UnsafePointer<Row> {\n    let held = UnsafeMutablePointer<Row>.allocate(capacity: rows.count)\n    unsafe held.initialize(from: rows, count: rows.count)\n    return unsafe UnsafePointer(held)\n}"),
    (group_by(.record)[] | .[0].type as $record | .[0].mark as $mark | (if $mark == "" then "public" else "public nonisolated(unsafe)" end) as $access
        | "\nextension \($record) {", "    private enum Looks {",
          (.[] | "        static func `\(.property)`() -> \($record) {", "            \(if .lines == [] then "let" else "var" end) value = \($mark)\($record)()",
              "            \(.lines[].text)", "            return \($mark)value", "        }"), "    }",
          (.[] | "    \($access) static let `\(.property)`: \($record) = \($mark)Looks.`\(.property)`()"),
          "    \($access) static let presets: [(name: String, title: String, source: String?, value: \($record))] = \($mark)[\n        \(map("(\(.name | tojson), \(.title | tojson), \(.source | tojson | if . == "null" then "nil" else . end), `\(.property)`)") | join(",\n        "))\n    ]", "}");

# --- [SWIFT_DECLARATIONS]

def roots($given; $protocols): . as $book | .selection as $selection
    | (if $given.package == "1" and $protocols != [] then ($selection.package - $selection.listed) + ($given.extra | paths) else [] end) as $package
    | [($selection.listed + $package) | unique[] | . as $name
        | ($book.records[$name] // error("\($name) has no complete declaration for its storage")) as $record
        | ([$name] | contained($book)) as $definitions
        | [$definitions[] | $book.records[.].fields[] | select(.pointer > 0)] as $pointers
        | ($protocols != [] and all($pointers[]; .type as $type | ($book.records | has($type) | not) or $book.records[$type] != null)) as $storage
        | IN($selection.listed[]) as $listed | select($listed or $storage)
        | {$name, type: $record.imported, home: $record.home, $listed, $storage, $definitions, borrowed: ($pointers != []), equatable: $record.equatable}];

def imports($roots; $choices; $looks; $protocols): . as $book | .candidates as $candidates | {"internal": 0, "package": 1, "public": 2} as $rank
    | def used($home; $access): $book.modules[$home.path] as {$name, $folder}
        | if $name == null then "\($home.path):\($home.line): error: no Swift module declares this header\n" | halt_error
          elif $candidates != [] and ($folder | IN($candidates[].folder) | not) then "\($home.path):\($home.line): error: missing direct dependency on \($name)\n" | halt_error
          else {$name, $access} end;
      [($roots[] | used(.home; if .listed then "public" else "package" end)), ($choices[] | used($book.homes[.]; "public")),
          ($looks[] | used($book.homes[.record]; "public"), (.lines[].use | objects | used(.; "internal"))),
          (select($protocols != []) | $candidates[] | select(.folder == null and .access == "public")
              | {name, access: (if any($roots[]; .listed and .storage) or $choices != [] then "public" elif any($roots[]; .storage) then "package" else empty end)})]
      | group_by(.name) | map(max_by($rank[.access]) | "\(.access) import \(.name)");

# --- [TARGET_MEASUREMENTS]

def at($place): . + ($place | {path, line});
def measured($place): measure | at($place);

def geometry($book): . as $name | $book.records[.] as $definition
    | record($book; . as $field | $book.records[.type] as $child | $book.scalars[.type] as $vector
        | "((\($name) *)0)->\(.name)" as $place
        | {name, notes, path, line, type: (if .callback and .type == "void" then .written else .type end),
            offset: (.offset | at($field)), size: ("sizeof(\($place))" | measured($field)), alignment: ("alignof(typeof(\($place)))" | measured($field)),
            dimensions, strides: (if .dimensions then [range(1; (.dimensions | length) + 1) | "sizeof(\($place)\("[0]" * .))" | measured($field)] else null end),
            pointer, counts: .notes.counts[0], role: ((slot(if .pointer == 0 then $child else null end) | select(IN("gpu", "rows", "picture"))) // null),
            reserved: (if .name == "reserved" or .notes.reserved then true else null end),
            unused: (if .notes.unused or (.pointer == 0 and $child.notes.unused) then true else null end),
            lane: (if .pointer == 0 and ($child == null or $vector != null) then $vector.lane // .type else null end), lanes: $vector.lanes,
            when: (try alternative($book; $definition.fields) catch {fault: ($field | {path, line}) + {what: "\($name).\($field.name) \(.)"}})} | present)
    | (.size, .alignment) |= at($definition.home) | .notes = $definition.notes;

def representation: .lane as $lane | "CHAR_BIT * sizeof(\($lane))" as $width | "((\($lane))-1 < (\($lane))1)" as $signed | . as $field
    | {bits: ($width | measured($field)),
        kind: ("_Generic((\($lane))0, bool: 0, _Float16: 1, float: 1, double: 1, default: \($signed) ? 2 : 3)" | measured($field)),
        least: ("\($signed) ? -((__int128)1 << (\($width) - 1)) : 0" | measured($field)),
        most: ("((__int128)1 << (\($width) - \($signed))) - 1" | measured($field))};

def naming_faults($roots; $choices; $looks): . as $book
    | [($roots[].name, $choices[], $looks[].record)] | unique | map($book.records[.] // $book.enumerations[.]) as $types
    | ($types[] | select(.conflicts != []) | . as $type | (.home, .conflicts[]) + {what: "\($type.imported) has competing definitions"}),
      ([($types[] | .imported as $type
          | {name: $type, at: .home},
            (.fields[]? | {name: "\($type).\(.imported)", at: {path, line}}),
            (.cases[]? | {name: .imported, at: {path, line}})),
        ($looks[] | {name: "\(.type).\(.property)", at}),
        ($looks | unique_by(.type)[] | {name: "\(.type).presets", at}),
        ($roots[] | (if .storage | not then "listing" elif .listed then "storage" else "measuredStorage", "measuredLayout" end) as $member
            | {name: "\(.type).\($member)", at: .home}),
        ($choices[] | $book.enumerations[.] | {name: "\(.imported).listing", at: .home}),
        ($book.symbols[] | select(.imported | contains(".")) | select(.type | IN($looks[].record)) | {name: .imported, at: .home})]
        | group_by(.name)[] | select(length > 1)[] | .at + {what: "more than one declaration imports as \(.name)"});

def projection($given): imported($given) | . as $book | ($given.protocols | paths) as $protocols
    | roots($given; $protocols) as $roots | .selection.choices as $choices | swift_looks as $looks
    | accepted($book.own; naming_faults($roots; $choices; $looks))
    | ([$roots[].definitions[]] | unique | map({key: ., value: geometry($book)}) | from_entries) as $records
    | accepted($book.own; ($records[].fields[].when.fault | values))
    | {projection: true, own: .own, codes: .codes, $protocols, $roots, $choices, $records, $looks,
        imports: imports($roots; $choices; $looks; $protocols),
        representations: ([$records[].fields[] | select(.lane != null)] | unique_by(.lane) | map({key: .lane, value: representation}) | from_entries),
        enumerations: ([$choices[], ($records[].fields[].type | select(in($book.enumerations)))] | unique
            | map({key: ., value: ($book.enumerations[.] | {imported, flags, cases: [.cases[] | .value = (. as $case | .symbol | measured($case))]})}) | from_entries)};

def resolved: . as $book | [path(expressions)] as $places
    | [inputs | .inner[]? | select(.kind == "EnumConstantDecl" and .name != "listing_first")
        | {name, value: (first(.. | objects | select(.kind == "ConstantExpr") | .value | values | integer) // null)}] as $answers
    | reduce range([($places | length), ($answers | length)] | max) as $index (.;
        $places[$index] as $place | $answers[$index] as $answer
        | if $place and $answer.name == "listing_value_\($index)" and $answer.value != null then setpath($place; $answer.value)
          else ($book | getpath($place // $places[-1] // [])) as $field
            | "\($field.path // .own[0]):\($field.line // 1): error: cannot resolve layout measurement \($index) for \($field.measured // $answer.name)\n" | halt_error end);

# --- [SWIFT_CONTROLS]

def scalar: if .kind == 0 then "bool" elif .bits | IN(8, 16, 32, 64) then "\(["bool", "float", "int", "uint"][.kind])\(.bits)" else "opaque" end;

def control($book; $name): . as $field | .notes as $notes | $book.records[$name] as $record | $book.representations[.lane // ""] as $number
    | select(.pointer == 0 and .reserved != true and .role != "gpu")
    | select($book.enumerations[.type] != null or .role != null or (.lane == null and ($notes != {} or $book.records[.type].notes.slot != null))
        or any("parameter", "usual", "color", "share", "seed", "entry", "surface", "word", "field", "counts", "supplied"; $notes[.] != null))
    | try (.count = .dimensions[0] | member($book; $record.fields; true)
        | if .refused then error(.refused)
          elif $notes.parameter and ($notes.parameter[0].value == null or $book.codes[$notes.parameter[0].value] == null) then error("names no parameter unit")
          elif $notes.lanes and (.lanes != null and ($notes.lanes | length) != .lanes) then error("names a different number of lanes than its representation")
          elif $number.kind >= 2 and ($notes.parameter // $notes.color // $notes.share // $notes.counts) == null and (.kind != "choice" or .flags) then . + ($number | {least, most})
          else . end
        | .path = $field.name | .when = $field.when | .subject //= ($record.notes | subject)
        | (.cases | values) |= stated_cases | present)
      catch {fault: ($field | {path, line}) + {what: "\($name).\($field.name) \(.)"}};

def controls:
    .representations as $numbers
    | .scalars = (INDEX(.records[].fields[] | select(.lane != null); .type)
        | map_values({scalar: ($numbers[.lane] | scalar), lanes: (.lanes // 1)}))
    | .enumerations |= with_entries(.value.underlying = .key)
    | . as $book
    | .records |= with_entries(.key as $name | .value.fields |= map(. + {parameter: (control($book; $name) // null)}))
    | accepted(.own; .records[].fields[].parameter.fault | values);

def parameters($book; $root):
    def rows($type; $parent): $book.records[$type].fields[] | . as $field | ($parent | joined_path($field.name)) as $path
        | (.parameter | objects | select(.fault == null) | .path = $path),
          (select(.pointer == 0 and .lane == null and $book.records[.type] != null)
              | (.dimensions // [] | indices_of[]) as $index | rows(.type; "\($path)\($index)"));
    [rows($root; "")];

def storage($book; $root; $parameters):
    def definition($type): $book.records[$type] as $record
        | {size: $record.size, stride: $record.size, alignment: $record.alignment,
            fields: [$record.fields[] | {name, offset, size, alignment, type, dimensions, strides, counts, role, reserved, unused,
                lanes: (if .lanes > 1 then .lanes else null end), pointer: (if .pointer > 0 then .pointer else null end),
                scalar: (if .type | IN($root.definitions[]) then null elif .pointer > 0 then "opaque" elif .lane then $book.scalars[.type].scalar else null end),
                when: (if .when then .when as $when | first($record.fields[] | select(.name == $when.path) | $book.enumerations[.type].cases[]
                    | select(.name == $when.case) | {path: $when.path, value: (.value | tostring)}) else null end)} | present]};
    ([$root.definitions[] | $book.records[.] | (select(.notes.slot[0] == "rows"), (.fields[] | select(.role == "rows") | $book.records[.type])) | row_type] | unique) as $rows
    | {root: $root.name, imported: $root.type,
        records: ([$root.definitions[] | . as $type | {key: ., value: (definition($type)
            + (if IN($rows[]) then {parameters: (if $type == $root.name then $parameters else parameters($book; $type) end)} else {} end))}] | from_entries), $parameters};

# --- [SWIFT_EMISSION]

def conforming($protocol; $also): if $protocol == null then "" else ": \([$protocol, ($also[] | "@retroactive \(.)")] | join(", "))" end;
def embedded: tojson | . as $text | ([(scan("#+") | length), 1] | max + 1) as $count | ("#" * $count) as $fence | "\($fence)\"\($text)\"\($fence)";

def swift: . as $book | .protocols as [$stored, $listed, $chosen]
    | def listing: "    public static var listing: String { \(embedded) }";
      .imports[],
      ($book.roots[] | . as $root | parameters($book; .name) as $parameters
          | (if .storage | not then "" elif .listed | not then ": MeasuredRecord" elif .borrowed then conforming($listed; [])
             else conforming($stored; ["Decodable", "Encodable", (select(.equatable | not) | "Equatable")]) end) as $witness
          | "\nextension \(.type)\($witness) {",
            (if .storage then (storage($book; $root; $parameters) | embedded) as $declaration
                | if .listed then "    public static let storage = unsafe RecordStorage<\(.type)>(generated: \($declaration))"
                  else "    package static let measuredStorage = unsafe RecordStorage<\(.type)>(generated: \($declaration))",
                       "    package static var measuredLayout: RecordLayout { \(if .borrowed then "unsafe " else "" end)measuredStorage.layout }" end
              else $parameters | listing end), "}"),
      ($book.choices[] | $book.enumerations[.] | "\nextension \(.imported)\(conforming($chosen; ["Decodable", "Encodable"])) {", (.cases | stated_cases | listing),
          (select($chosen != null) | "    public init(from decoder: any Decoder) throws(any Error) { self = try .read(from: decoder) }",
              "    public func encode(to encoder: any Encoder) throws(any Error) { try write(to: encoder) }"), "}"),
      ($book.looks | presets);

# --- [MEASURED_OUTPUTS]

def filled: if type == "object" and (.measured | type) == "string" then .scalar as $scalar | input | if $scalar == null then . elif type == "array" then (.. | numbers | select(floor != .)) |= shortest($scalar) else shortest($scalar) end elif type == "object" or type == "array" then .[] |= filled else . end;
def dense: .values |= with_entries(if .value | type == "object" then .value |= .counted[:.count * .lanes] else select(any(.value[]; . != 0)) end) | (.rows | values) |= map_values(map(dense)) | (.follows | values) |= map_values(.field |= dense);

# --- [ENTRY_POINTS] ---------------------------------------------------------------------

$ARGS.named as $given
| if $given.output == "measured.swift" then resolved | controls | swift
  elif $given.output | startswith("measured") then filled | del(.state) | .records[].presets[] |= dense
  elif $given.output == "cpp" then .own = ($given.own | paths) | .codes = codes | ranged
  elif $given.output == "h" then book($given; false; claimed) | constants
  elif $given.output == "swift" then book($given; false; claimed) | projection($given)
  else book($given; joined or (.name as $name | any(.kinds[]; has($name))); claimed) | facts(.) end
