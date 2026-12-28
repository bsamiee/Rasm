include "declarations";
include "presets";
include "listing";

# --- [OPERATIONS] -----------------------------------------------------------------------

def reference: {"$ref": "#/$defs/\(.)"};

def number($member): {type: (if $member.scalar // "float32" == "float32" then "number" else "integer" end), minimum: $member.least, maximum: $member.most} | with_entries(select(.value != null));

def lanes($member): number($member) as $number | if $member.lanes == 1 and $member.count == null then $number
    else {type: "array", items: $number, minItems: (if $member.count == null then $member.lanes else 0 end), maxItems: ($member.lanes * ($member.count // 1))} end;

def answers($member): {type: "array", items: {type: "array", prefixItems: [{type: "number"}, lanes($member)], minItems: 2, maxItems: 2}};

def list($member; $drawn): ($member.part | reference | if $drawn then {anyOf: [., {type: "string", description: "A row of names of one character each"}]} else . end) as $entry | {anyOf: [{type: "array", items: $entry} + (if $member.count == null then {} else {maxItems: $member.count} end), {type: "object", additionalProperties: $entry}]};

def followed($member): {type: "object", required: ["field"], properties: {
    field: {type: "object", required: ["stage"], properties: {stage: {type: "string"}}},
    lane: {enum: ["x", "y", "z", "w", "each", "luminance"]}, knots: answers($member), value: lanes($member), blend: {type: "string"}, measure: {type: "string"}, reach: {type: "string"}}, additionalProperties: false};

def stated($book): . as $member
    | if .kind == "rows" or (.kind == "part" and .count != null) then list($member; ($book.fields[$member.part] | to_entries | length == 1 and .[0].value.names != null and .[0].value.names != "word"))
      elif .kind == "part" then .part | reference
      elif .kind == "field" then {type: "object", required: ["stage"], properties: {stage: {type: "string"}}}
      elif .kind == "picture" then {anyOf: [{type: "string", description: "Path of the picture"}, (select($book.records[$member.type].notes.slot != null) | followed({lanes: 4}))]}
      elif .kind == "choice" then {enum: (.cases | map(.name))} | if $member.flags then {anyOf: [., {type: "array", items: .}]} else . end
      elif .kind == "response" then {anyOf: [lanes($member), answers($member), {type: "object", properties: {knots: answers($member), blend: {type: "string"}, measure: {type: "string"}}, additionalProperties: false}]}
      elif .names != null then {anyOf: [lanes($member), {type: "string", description: (if .names == "word" then "A word other lists join it by" elif .names == "surface" then "Name of a surface" else "Name of an entry of \($member.names)" end)}]}
      else {anyOf: [lanes($member), (($book.constants[.type] // {} | keys) | if . == [] then empty else {enum: .} end), followed($member)]} end
    | . + ({title: $member.title, description: (if $member.meaning == "" then null else $member.meaning end)} | with_entries(select(.value != null)));

book($ARGS.named; joined) as $book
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
}
