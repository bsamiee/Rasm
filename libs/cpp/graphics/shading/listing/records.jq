include "declarations";
include "presets";
include "interface";
include "listing";

# --- [OPERATIONS] -----------------------------------------------------------------------

def present: with_entries(select(.value != null));

def measured($type): if . == null then null elif $type == "float32" then {measured: "FLOAT(\(.))"} else . end;

def member($book; $record): .key as $name | .value as $member | $member.scalar as $scalar | ($scalar // "float32") as $lane | {
        path: $name, type: $member.type, title: $member.title, kind: ($member.names | if . == null then $member.kind elif IN("surface", "word") then . else "entry" end), offset: {measured: "NUMBER(offsetof(\($record), \($name)))"},
        count: $member.count, stride: (if $member.count == null then null else {measured: "NUMBER(sizeof(\($member.type)))"} end),
        part: ($member.part // ($member.names | if IN("surface", "word") then null else . end)), scalar: $scalar, lanes: $member.lanes, lane_names: $member.lane_names,
        unit: $member.unit, code: (if $member.unit == null then null else $book.codes[$member.unit] end),
        least: ($member.least | measured($lane)), most: ($member.most | measured($lane)),
        usual_least: ($member.usual_least | measured($lane)), usual_most: ($member.usual_most | measured($lane)),
        input: ($member.input | if . == null then null else {unit, code: $book.codes[.unit], least: (.least | measured("float32")), most: (.most | measured("float32"))} | present end),
        when: $member.when, enumeration: $member.enumeration, flags: $member.flags, cases: ($member.cases | if . == null then null else map({name, title: (.notes.title[0] // (.name | titled)), value, meaning: .notes.meaning[0]} | present) end),
        counts: $member.counts, share: $member.share, seed: $member.seed, per_piece: $member.per_piece, supplied: $member.supplied,
        subject: $member.subject, meaning: (if $member.meaning == "" then null else $member.meaning end)
    } | present;

(book($ARGS.named; joined) | .digest = $interface | .claims = (reduce ($documents[] | .path as $path | .content | to_entries[] | select(.key | IN(claimed[])) | {key, path: $path, value}) as $claim ({}; .[$claim.key] += [$claim]))) as $book
| ([$documents[] | select(.path | owned($book)) | .content | keys_unsorted[]] | unique - ["$schema", "synonyms"] - claimed) as $stated
| ($stated - ($book.records | keys)) as $strangers
| accepted($strangers[] | "\($book.stated[.]): error: \(.) names no record of the headers beside it") as $_
| (reduce ($book.fields | keys_unsorted[] | select(IN($stated[]) or ($book.records[.] | joined))) as $name ({}; def reached($name): if has($name) then . else .[$name] = true
    | reduce (($book.fields[$name][] | .part // empty), ($book.documents[$name] // {} | .. | objects | .stage? | strings)) as $part (.; reached($part)) end; reached($name))) as $listed
| (reduce looks($book; $listed; {record, preset: preset}) as $look ({}; .[$look.record] += [$look.preset])) as $presets
| {
    digest: $digest,
    records: [$book.fields | to_entries[] | .key as $name | select($listed[$name]) | $book.records[$name].notes as $notes | {
        name: $name, title: ($notes.title[0] // ($name | sub("^[a-z]+_"; "") | sub("_parameters$"; "") | titled)), meaning: $notes.meaning[0], subject: ($notes | subject), synonyms: $book.synonyms[$name], family: ($book.homes[$name] | family($book)), size: {measured: "NUMBER(sizeof(\($name)))"}
    } + ($book.records[$name] | stated($book; $name)) + {
        parameters: [.value | to_entries[] | member($book; $name)],
        presets: ([$book.constants[$name] // {} | to_entries[] | (.key | ltrimstr("\($name)_")) as $look | {name: $look, title: ($look | titled), source: .value.source, values: ([constant_lanes($book; $name; .key; "")] | from_entries)} | present] + ($presets[$name] // []))
    } | present],
    enumerations: ([$book.fields | to_entries[] | select($listed[.key]) | .value[] | .enumeration // empty] | unique | map(. as $name | $book.enumerations[$name] | {
        name: $name, title: ($name | sub("^[a-z]+_"; "") | titled), meaning: .notes.meaning[0], family: ($book.homes[$name] | family($book)), flags: (if .flags then true else null end),
        cases: (.cases | map({name, title: (.notes.title[0] // (.name | titled)), value, meaning: .notes.meaning[0]} | present))} | present))
} + (if exported == [] then {} else interface($book; exported; []; []) end) + extended($book)
