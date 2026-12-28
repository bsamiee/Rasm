include "declarations";

# --- [OPERATIONS] -----------------------------------------------------------------------

# --- [VALUES]

def refused($place; $why): error("\($place) \($why)");

def rounding: fabs * pow(2; -23);

def number($member; $place): if type != "number" then refused($place; "is \(tojson), no number")
    elif ($member.scalar // "float32") != "float32" and floor != . then refused($place; "is \(tojson), no integer")
    elif ($member.least != null and . < ($member.least | . - rounding)) or ($member.most != null and . > ($member.most | . + rounding)) then refused($place; "is \(.), outside \($member.least // "any") to \($member.most // "any")")
    else . end;

def lanes($member; $place): if type == "array" then . else [.] end | flatten(1) | ($member.lanes * ($member.count // 1)) as $most
    | if length == $most or ($member.count != null and length < $most and length % $member.lanes == 0) then map(number($member; $place)) else refused($place; "needs \($most) numbers, not \(tojson)") end;

def answers($member; $place): (. // []) | to_entries | map("\($place).knots[\(.key)]" as $at | .value | if type == "array" and length == 2 then [.[0], (.[1] | lanes($member; $at))] else refused($at; "is \(tojson), no pair of a place and a value") end);

def choice($member; $place): . as $wanted | ($member.cases | map(.name)) as $known
    | if $member.flags and type == "array" then map(. as $one | if $known | index([$one]) then . else refused($place; "holds \(tojson), none of \($known | join(", "))") end)
      elif type == "string" and ($known | index([$wanted])) then .
      else refused($place; "is \(tojson), none of \($known | join(", "))") end;

def bytes: explode[] | if . < 128 then . elif . < 2048 then 192 + (. / 64 | floor), 128 + . % 64
    elif . < 65536 then 224 + (. / 4096 | floor), 128 + (. / 64 | floor) % 64, 128 + . % 64
    else 240 + (. / 262144 | floor), 128 + (. / 4096 | floor) % 64, 128 + (. / 64 | floor) % 64, 128 + . % 64 end;

def word: reduce bytes as $byte (0; (. * 31 + $byte) % 4294967296) | if . == 0 then 1 else . end;

# --- [LOOKS]

def formed($book; $record; $place; $node): . as $held | $book.fields[$record] as $members | $book.constants[$record] as $constants | $book.documents[$record] as $looks
    | def stated: ["base", "source", "name", "synonyms", "title", "family", "appearance"];
      def list($member; $at; $value; $before): $value | to_entries
          | map(.key as $index | (.value | if type == "string" then {base: .} else . end) as $entry
              | first($before[] | select(.name != null and .name == $entry.name?)) // null | formed($book; $member.part; "\($at).\($entry.name? // $index)"; $entry));
      def drawn($member): $book.fields[$member.part] | to_entries | if length == 1 and .[0].value.names != null and .[0].value.names != "word" then .[0].key else null end;
      def entries($member; $at; $stated): (. // []) as $before
          | ($stated | if type == "array" and drawn($member) != null and all(.[]; type == "string") then map(explode[] | {(drawn($member)): ([.] | implode)}) else . end) as $value
          | if $member.count != null and ($value | length) > $member.count then refused($at; "has \($value | length) entries, \($member.count) fit")
            elif $value | type == "array" then list($member; $at; $value; $before)
            elif $value | type != "object" then refused($at; "is \($value | tojson), no list of \($member.part)")
            else reduce ($value | to_entries[]) as $entry ($before; (map(.name) | index([$entry.key])) as $index
                | if $index == null then refused($at; "has no entry \($entry.key)") else .[$index] |= formed($book; $member.part; "\($at).\($entry.key)"; $entry.value) end) end;
      def followed($member; $at; $value): $value | if .field | type == "object" and has("stage") then . else refused($at; "follows \(.field | tojson), and a look holds the field it follows as an object with its stage") end
          | (if .knots then .knots |= answers($member; $at) else . end)
          | .field |= (. as $field | {stage, look: (null | formed($book; $field.stage; "\($at).field"; ($field | del(.stage))))});
      def member($member; $at; $value):
          if $member == null then refused($at; "is no field of \($record)")
          elif $member.supplied then refused($at; "is filled by the draw")
          elif $member.kind | IN("rows") then entries($member; $at; $value)
          elif $member.kind == "part" and $member.count != null then entries($member; $at; $value)
          elif $member.kind == "part" then formed($book; $member.part; $at; $value)
          elif $member.kind == "field" and ($value | type == "object") then {follows: followed($member; $at; {field: $value})}
          elif $value | type == "object" and has("field") then {follows: followed($member; $at; $value)}
          elif $member.kind == "picture" then $value | if type == "string" then {picture: .} else refused($at; "is \(tojson), no path of a picture") end
          elif $member.kind == "response" then {response: ($value | if type == "object" then . elif type == "array" and all(.[]; type == "array") then {knots: .} else {knots: [[0, .]]} end | .knots |= answers($member; $at))}
          elif $member.kind == "choice" then $value | choice($member; $at)
          elif $member.names != null and ($value | type == "string") then {entry: $value}
          elif $value | type == "string" and $book.constants[$member.type][.] != null then {constant: $value}
          elif $value | type == "string" and $member.kind == "color" and $member.count == null then
              first($book.constants | to_entries[] | select(.value[$value] != null) | $book.records[.key].fields[0] | select($book.scalars[.type].lanes == $member.lanes) | {constant: "\($value).\(.name)"})
              // refused($at; "is \($value | tojson), no measured color")
          else $value | lanes($member; $at) end;
    ($node | if type == "string" then {base: .} elif type == "object" then . else refused($place; "is \(tojson), neither a preset of \($record) nor its values") end) as $node
    | $node.base as $base
    | (if $base == null then $held // {}
       elif $book.taken["\($record).\($base)"] then refused($place; "stands on itself")
       elif $looks[$base] != null then null | formed($book | .taken["\($record).\($base)"] = true; $record; "\($record).\($base)"; $looks[$base])
       elif $constants[$base] != null then {constant: $base, source: $constants[$base].source}
       else refused($place; "stands on \($base), no preset of \($record)") end)
    | reduce ($node | to_entries[] | select(.key | IN(stated[]) | not)) as $value (
        if .constant? != null and ($node | del(.base, .source, .name, .title, .synonyms) != {}) then refused($place; "changes \(.constant), a measured constant") else . end;
        .[$value.key] |= member($members[$value.key]; "\($place).\($value.key)"; $value.value))
    | (if .constant? then . else (. as $look | [$members | to_entries[] | select(.value.when != null and $look[.key] != null)]) as $bodies
        | if ($bodies | length) > 1 then refused($place; "states \($bodies | map(.key) | join(" and ")), which share their memory")
          elif $bodies != [] and .[$bodies[0].value.when.path] != $bodies[0].value.when.case then refused($place; "states \($bodies[0].key), and \($bodies[0].value.when.path) is \(.[$bodies[0].value.when.path] | tojson)")
          else . end end)
    | (if $node.name != null then .name = $node.name else . end) | .source = ($node.source // .source) | . + {base: ($base // .base)} + ($node | {synonyms, title, family, appearance});

def resolved($book): $book.documents | to_entries[] | .key as $record | .value | to_entries[] | .key as $name | .value as $node
    | {record: $record, name: $name, look: (null | formed($book; $record; "\($record).\($name)"; $node))};

# --- [RECORDS]

def constant_lanes($book; $type; $place; $path): if $book.symbolic then {group: "values", key: $path, value: {constant: $place}} elif $book.scalars[$type] != null then $book.scalars[$type] as $scalar | {group: "values", key: $path, value: [range($scalar.lanes) | {measured: "LANE(\($scalar.lane), \($place), \(.))"}]}
    else $book.fields[$type] | to_entries[] | .key as $name | .value as $member | (if $member.count == null then "" else range($member.count) | "[\(.)]" end) as $index
        | constant_lanes($book; $member.type; "\($place).\($name)\($index)"; "\($path)\(if $path == "" then "" else "." end)\($name)\($index)") end;

def pairs: reduce .[] as $pair ({values: {}}; .[$pair.group][$pair.key] = $pair.value);

def written($book; $record; $path; $around):
    def entry($name): {name: $name, title, family, source, synonyms, appearance} | with_entries(select(.value != null));
    def fielded($around): {stage} + (.stage as $stage | .look | [written($book; $stage; ""; $around)] | pairs);
    . as $look
    | (select(.base != null) | {group: "bases", key: $path, value: .base}),
      if .constant != null then constant_lanes($book; $record; .constant; $path) else
        ($around + [$look]) as $around
        | $book.fields[$record] | to_entries[] | .value as $member | .key as $name | (if $path == "" then $name else "\($path).\($name)" end) as $at | $look[$name] as $value
        | if $member.names == "word" and $name == "name" and $look.name != null then {group: "values", key: $at, value: [$look.name | word]}
          elif $value == null then empty
          elif $member.kind == "rows" then {group: "rows", key: $at, value: ($value | map(. as $entry | entry(.name) + ([written($book; $member.part; ""; $around)] | pairs)))}
          elif $member.kind == "part" and $member.count != null then $value | to_entries[] | "\($at)[\(.key)]" as $at | (select(.value.name != null) | {group: "names", key: $at, value: .value.name}), (.value | written($book; $member.part; $at; $around))
          elif $member.kind == "part" then $value | written($book; $member.part; $at; $around)
          elif $member.kind == "choice" then {group: "values", key: $at, value: [$value | if type == "array" then map(. as $one | first($member.cases[] | select(.name == $one) | .value)) | add // 0 else . as $one | first($member.cases[] | select(.name == $one) | .value) end]}
          elif $value | type == "array" then range(0; $value | length; $member.lanes) as $first | {group: "values", key: (if $member.count == null then $at else "\($at)[\($first / $member.lanes)]" end), value: $value[$first:$first + $member.lanes]}
          elif $value.constant != null then constant_lanes($book; $member.type; $value.constant; $at)
          elif $value.entry != null then {group: "values", key: $at, value: [if $member.names == "word" then $value.entry | word
              else first($around | reverse[] | getpath($member.names / ".")? | arrays | map(.name)) as $names | ($names // [] | index([$value.entry])) as $index
                  | if $index == null then refused($at; "names \($value.entry), no entry of \($member.names)") else $index + 1 end end]}
          elif $value.follows != null then {group: "follows", key: $at, value: ($value.follows | .field |= fielded($around))}
          elif $value.response != null then {group: "responses", key: $at, value: $value.response}
          else {group: "pictures", key: $at, value: $value.picture} end end;

def preset($book): .record as $record | .name as $name | .look | ({name: $name, title: (.title // ($name | titled)), family, source, synonyms, appearance} | with_entries(select(.value != null)))
    + ([written($book; $record; ""; [])] | pairs);
