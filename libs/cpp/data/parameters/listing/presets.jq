include "declarations";

# --- [OPERATIONS] -----------------------------------------------------------------------

# --- [DECODING]

def number($member; $place):
    def value: if $member.scalar | IN("float16", "float32") then stored($member.scalar) else . end;
    ($member.scalar // "float32" | startswith("float") | not) as $whole
    | if type != "number" then refused($place; "is \(tojson), no number")
    elif $whole and floor != . then refused($place; "is \(tojson), no integer")
    elif ($member.least != null and value < ($member.least | value)) or ($member.most != null and value > ($member.most | value)) then refused($place; "is \(.), outside \($member.least // "any") to \($member.most // "any")")
    elif $whole then floor
    else . end;

def lanes($member; $place): if type == "array" then . else [.] end | flatten(1) | ($member.lanes * ($member.count // 1)) as $most
    | if length == $most or ($member.count != null and length < $most and length % $member.lanes == 0) then map(number($member; $place)) else refused($place; "needs \($most) numbers, not \(tojson)") end;

def answers($member; $place):
    def ordinate($at): ($member.lanes * ($member.count // 1)) as $width
        | if type != "array" and $width == 1 then [number($member; $at)]
          elif type == "array" and length == $width then to_entries | map(.key as $lane | .value | number($member; "\($at)[\($lane)]"))
          else refused($at; "needs \($width) numbers, not \(tojson)") end;
    if has("knots") | not then .
    elif .knots | type != "array" then refused("\($place).knots"; "is \(.knots | tojson), no list of pairs")
    else .knots |= (to_entries | map("\($place).knots[\(.key)]" as $at | .value
        | if type != "array" or length != 2 then refused($at; "is \(tojson), no pair of a place and a value")
          elif .[0] | type != "number" then refused("\($at)[0]"; "is \(.[0] | tojson), no number")
          else [.[0], (.[1] | ordinate("\($at)[1]"))] end)) end;

def changed($value; $size; $at; read): reduce ($value | to_entries[]) as $entry (. // []; ((map(.name? // null) | index([$entry.key])) // ($entry.key | capture("^\\[(?<place>\\d+)\\]$").place | tonumber) // null) as $index | "\($at)\($entry.key | if startswith("[") then . else ".\(.)" end)" as $at
    | if $index == null or $index * $size > length then refused($at; "is no entry of \(length / $size)")
      elif $entry.value == null then del(.[$index * $size:($index + 1) * $size])
      else .[$index * $size:($index + 1) * $size] = [{held: .[$index * $size], value: $entry.value, $at} | read] end);

def choice($member; $place): ($member.cases | map(.name)) as $known
    | def named($at): if IN($known[]) then . else refused($at; "is \(tojson), none of \($known | join(", "))") end;
      if $member.flags and type == "array" then to_entries | map(.key as $index | .value | named("\($place)[\($index)]")) else named($place) end;

# --- [LOOKS]

def faulty: type == "object" and has("?");
def faults: [.. | objects | .["?"]? | values[]];

def formed($book; $record; $place; $node): . as $before | $book.fields[$record] as $members | $book.constants[$record] as $constants | $book.documents[$record] as $looks
    | (["source", "title", "family", "synonyms", "appearance", "fields"] - ($members | keys_unsorted) + ["base", "name"]) as $words
    | ($node | if type == "string" then {base: .} elif type == "object" then . else refused($place; "is \(tojson), neither a preset of \($record) nor its values") end) as $node
    | ($node | with_entries(select(.key | IN($words[])))) as $said | $said.base as $base | ($book | .shared += ($said.fields // {} | with_entries({key, value: {node: .value, at: "\($place).fields.\(.key)"}}))) as $book
    | def list($member; $at; $value; $before): $value | to_entries
          | map(.key as $index | (.value | if type == "string" then {base: .} else . end) as $entry
              | first($before[] | select(.name != null and .name == $entry.name?)) // null | formed($book; $member.part; "\($at)[\($index)]"; $entry));
      def entries($member; $at; $stated): (. // []) as $before | ($book.fields[$member.part] | to_entries | if length == 1 then .[0] else null end) as $only
          | ($stated | if type != "array" or $only == null then . elif all(.[]; type == "number") then ($only.value | (.lanes // 1) * (.count // 1)) as $size | [range(0; length; $size) as $first | {($only.key): .[$first:$first + $size]}]
              elif ($only.value.kind | IN("entry", "surface")) and all(.[]; type == "string") then map(explode[] | {($only.key): ([.] | implode)}) else . end) as $value
          | if $member.pointer and $member.count == 1 and ($value | type) != "array" then [$before[0] | formed($book; $member.part; $at; $value)]
            elif $member.count != null and ($value | length) > $member.count then refused($at; "has \($value | length) entries, \($member.count) fit")
            elif $value | type == "array" then list($member; $at; $value; $before)
            elif $member.part == "field_waypoint" and ($value | type) == "string" then {path: $value}
            elif $before | type == "object" then refused($at; "changes places of a path, which its text states as a whole")
            elif $value | type != "object" then refused($at; "is \($value | tojson), no list of \($member.part)")
            else changed($value; 1; $at; . as $entry | .held | formed($book; $member.part; $entry.at; $entry.value)) end;
      def followed($member; $at; $value): (objects | .follows // .response) // {} | ($value | keys_unsorted - ["field", "knots", "blend", "measure", "lane", "reach", "value", "follows", "extent"]) as $strange
          | ($value.field | strings | $book.shared[.]) // {node: $value.field, at: "\($at).field"} as {node: $field, at: $from}
          | if $strange != [] then refused($at; "holds \($strange | join(", ")), no part of a control that follows") else . end
          | . + ($value | del(.field) | answers($member; $at))
          | if $value | has("field") | not then . elif $field == null then del(.field)
            elif $field | type != "object" then refused($at; "follows \($field | tojson), and a look holds the field it follows as an object with its stage")
            elif $field.stage != null then .field = {stage: $field.stage, look: (null | formed($book; $field.stage; $from; ($field | del(.stage))))}
            elif .field != null then .field.stage as $stage | .field.look |= formed($book; $stage; $from; $field)
            else refused($at; "changes a field, and follows none") end
          | if .field != null then {follows: .} elif $member.kind == "guide" and .knots != null then {response: .} else refused($at; "names no field to follow") end;
      def member($name; $at; $value): $members[$name] as $member | ($value | type) as $type
          | if $member == null then refused($at; "is no field of \($record)")
            elif $member.supplied then refused($at; "is filled by the draw")
            elif $member.kind == "rows" or ($member.kind == "part" and $member.count != null) then entries($member; $at; $value)
            elif $member.kind == "part" then formed($book; $member.part; $at; $value)
            elif $member.kind == "picture" and $type == "string" then {picture: $value}
            elif $member.kind == "picture" and $book.records[$member.type].notes.slot == null then refused($at; "is \($value | tojson), no path of a picture")
            elif $member.kind == "response" or ($member.kind == "guide" and ($type | IN("number", "array"))) then
                {response: ((.response // {}) + ($value | if $type == "object" then . elif $type == "array" and all(.[]; type == "array") then {knots: .} else {knots: [[0, .]]} end | answers($member; $at)))}
            elif $member.kind == "field" and ($type | IN("object", "string")) then followed($member; $at; {field: $value})
            elif $type == "array" and $member.count == null and any($value[]; type == "object") then
                if $value | length != $member.lanes then refused($at; "needs \($member.lanes) numbers, not \($value | length)") else null | member($name; $at; $value | with_entries(.key |= "[\(.)]")) end
            elif $type == "object" and ($value | keys_unsorted[0] // "" | startswith("[")) then
                (if type == "object" then .lanes // refused($at; "changes lanes of \($value | keys_unsorted[0]) it holds, no numbers") else . end)
                | (if $member.count != null and any($members[]; .counts == $name) then . else (. // []) + [range(length; $member.lanes * ($member.count // 1)) | 0] end)
                | (if $member.count == null then 1 else $member.lanes end) as $size
                | changed($value; $size; $at; . as $entry | if $size == 1 and ($entry.value | type == "object") then .held | followed($member | .lanes = 1 | del(.count); $entry.at; $entry.value) else .value | lanes($member | .count = null | .lanes = $size; $entry.at)[] end)
                | if any(.[]; type == "object") then {lanes: .} else lanes($member; $at) end
            elif $type == "object" then followed($member; $at; $value)
            elif $member.kind == "choice" then $value | choice($member; $at)
            elif $type == "string" and ($member.kind | IN("entry", "surface", "word")) then {entry: $value}
            elif $type == "string" and $book.constants[$member.type][$value] != null then {constant: $book.constants[$member.type][$value].symbol}
            elif $type == "string" and $member.kind == "color" and $member.count == null then
                first($book.constants | to_entries[] | .value[$value].symbol as $symbol | select($symbol != null) | $book.records[.key].fields[0] | select($book.scalars[.type].lanes == $member.lanes) | {constant: "\($symbol).\(.name)"})
                // refused($at; "is \($value | tojson), no measured color")
            else $value | lanes($member; $at) end;
    (if $base == null then $before // {held: {}}
       elif $book.taken["\($record).\($base)"] then error({at: "\($place).base", what: "\($place) stands on itself"})
       elif $looks[$base] != null then null | formed($book | .taken["\($record).\($base)"] = true; $record; "\($record).\($base)"; $looks[$base])
       elif $constants[$base] != null then ($constants[$base] | {constant: .symbol, source, held: {}})
       else error({at: "\($place).base", what: "\($place) stands on \($base), no preset of \($record)"}) end)
    | reduce ($node | del(.[$words[]]) | to_entries[]) as $value (.;
        if .constant != null then refused("\($place).\($value.key)"; "changes \(.constant), a measured constant") else .held[$value.key] |= if faulty then . else try member($value.key; "\($place).\($value.key)"; $value.value) catch {"?": [.]} end end)
    | .held as $held | [$members | to_entries[] | select(.value.when != null and $held[.key] != null)] as $bodies
    | if ($bodies | length) > 1 then refused("\($place).\($bodies[1].key)"; "stands beside \($bodies[0].key), which shares its memory")
      elif $bodies != [] and ($held[$bodies[0].value.when.path] | faulty or . == $bodies[0].value.when.case | not) then refused("\($place).\($bodies[0].key)"; "is stated, and \($bodies[0].value.when.path) is \($held[$bodies[0].value.when.path] | tojson)")
      else del(.title, .family, .synonyms, .appearance) + ($said | del(.fields)) end;

# --- [RECORDS]

def joined_path($name): if . == "" then $name else "\(.).\($name)" end;

def constant_lanes($book; $type; $place; $path): ($book.scalars[$type] // $book.scalars[$book.enumerations[$type].underlying // ""]) as $scalar
    | if $book.symbolic then {group: "values", key: $path, value: {constant: $place}}
      elif $scalar != null then {group: "values", key: $path, value: [range($scalar.lanes) | {measured: "LANE(\($scalar.lane), \($place), \(.))", scalar: $scalar.scalar}]}
      else ($book.fields[$type] // refused($place; "holds a list or follows a field, which no constant states")) as $members | $members | to_entries[] | select((.value.supplied | not) and .value.kind != "picture") | .key as $name | .value as $member | ($path | joined_path($name)) as $at
          | first($members | to_entries[] | select(.value.counts == $name and $member.scalar != null)) // null
          | if . != null then {group: "values", key: $at, value: {
                counted: [range($member.count) | constant_lanes($book; $member.type; "\($place).\($name)[\(.)]"; "").value[]], lanes: $member.lanes, count: constant_lanes($book; .value.type; "\($place).\(.key)"; "").value[0]}}
            else (if $member.count == null then "" else range($member.count) | "[\(.)]" end) as $index | constant_lanes($book; $member.type; "\($place).\($name)\($index)"; "\($at)\($index)") end end;

def pairs: reduce .[] as $pair ({values: {}}; .[$pair.group][$pair.key] = $pair.value);
def told: {name, title, family, source, synonyms, appearance} | present;

def word:
    def bytes: explode[] | if . < 128 then . elif . < 2048 then 192 + (. / 64 | floor), 128 + . % 64
        elif . < 65536 then 224 + (. / 4096 | floor), 128 + (. / 64 | floor) % 64, 128 + . % 64
        else 240 + (. / 262144 | floor), 128 + (. / 4096 | floor) % 64, 128 + (. / 64 | floor) % 64, 128 + . % 64 end;
    reduce bytes as $byte (0; (. * 31 + $byte) % 4294967296) | if . == 0 then 1 else . end;

def written($book; $record; $path; $around): . as $look | ($around + [.held]) as $around
    | def fielded: {stage} + (.stage as $stage | .look | [written($book; $stage; ""; $around)] | pairs);
      def group($group; $key): {$group, $key, value: .};
      (.base | values | short($record) | group("bases"; $path)),
      if .constant != null then constant_lanes($book; $record; .constant; $path) else
        $book.fields[$record] | to_entries[] | .value as $member | .key as $name | ($path | joined_path($name)) as $at | $look.held[$name] as $value | $value
        | if $member.kind == "word" and $name == "name" then $look.name | values | [word] | group("values"; $at)
          elif $member.counts != null and $look.held[$member.counts] != null then [$look.held[$member.counts] | length / ($book.fields[$record][$member.counts].lanes // 1)] | group("values"; $at)
          elif . == null then empty
          elif $member.kind == "rows" and type == "object" then ("\($book.place).\($at)" | located($book; $book.place) | diagnostic($book.own)) as $told
              | {measured: "PATH(\(.path | tojson), \($told.text | tojson), \($told.stops))", scalar: "float32"} | group("rows"; $at)
          elif $member.kind == "rows" then map(told + ([written($book; $member.part; ""; $around)] | pairs)) | group("rows"; $at)
          elif $member.kind == "part" then (if $member.count == null then {key: "", value: .} else to_entries[] | .key |= "[\(.)]" end) as $entry
              | "\($at)\($entry.key)" as $at | $entry.value | (select($member.count != null).name | values | group("names"; $at)), written($book; $member.part; $at; $around)
          elif $member.kind == "choice" then ([.] | flatten) as $names | [$member.cases[] | select(IN(.name; $names[]))] as $cases
              | (if $book.symbolic then {choice: $cases}
                 elif $member.flags then [{measured: "FLAGS(\($member.type), \($cases | map(.symbol) | join(" | ") | select(. != "") // "0"))"}]
                 else [$cases[0].value] end) | group("values"; $at)
          elif type == "array" and any($book.fields[$record][]; .counts == $name) then {counted: ., lanes: $member.lanes, count: (length / $member.lanes)} | group("values"; $at)
          elif type == "array" then range(0; length; $member.lanes) as $first | .[$first:$first + $member.lanes] | group("values"; if $member.count == null then $at else "\($at)[\($first / $member.lanes)]" end)
          elif .lanes != null then (.lanes | map(if type == "object" then .follows.value // 0 else . end) | group("values"; $at)),
              (.lanes | to_entries[] | .key as $lane | .value | objects | .follows | .field |= fielded | group("follows"; "\($at)[\($lane)]"))
          elif .constant != null then constant_lanes($book; $member.type; .constant; $at)
          elif .entry != null and $member.kind == "word" then .entry | ([word] | group("values"; $at)), group("names"; $at)
          elif .entry != null then ($member.part // $member.kind) as $list | (first($around | reverse[] | getpath([$list / "." | .[] | ., "held"][:-1])? | arrays | map(.name)) // null) as $names | ($names // [] | index([$value.entry])) as $index
              | if $index != null then [$index + 1] | group("values"; $at) elif $names == null and any($book.fields[]; has($list | split(".")[0])) then .entry | group("names"; $at)
                else {at: "\($book.place).\($at)", what: "\($book.place).\($at) names \($value.entry), no entry of \($list)"} | group("?"; $at) end
          elif .follows != null then .follows | .field |= fielded | group("follows"; $at)
          elif .response != null then .response | group("responses"; $at)
          else .picture | group("pictures"; $at) end end;

def preset($book): .name as $name | .record as $record | .look | (.name = $name | .title //= ($name | titled) | told) + ([written($book; $record; ""; [])] | pairs);

def looks($book; chosen): $book.documents | to_entries[] | .key as $record | select($book.fields[$record] != null) | .value | to_entries[] | .key as $name | select({$record, $name} | chosen) | "\($record).\($name)" as $place | .value as $node
    | ($book | .place = $place) as $book | try (if $book.constants[$record]["\($record | ascii_downcase)_\($name)"] != null then refused($place; "is a constant of its header already, and one name holds one look") else {$record, $name, look: (null | formed($book; $record; $place; $node))} end
        | def resolved: faults as $faults | if $faults == [] then . else error($faults) end;
          .look |= resolved | .preset = (preset($book) | resolved))
      catch {refused: ((arrays[], (select(type != "array"))) | located($book; $place))};
