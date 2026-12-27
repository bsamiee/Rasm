include "declarations";
include "presets";

book(records; enumerations) as $book
| ([$book.documents | keys[]] | until(. as $names | ([.[] | $book.fields[.][] | select(.scalar == null and .cases == null) | .type] - $names) == []; . + [.[] | $book.fields[.][] | select(.scalar == null and .cases == null) | .type] | unique)) as $records
| def reference: {"$ref": "#/$defs/\(.)"};
def described($field): if $field.meaning == "" then . else . + {description: $field.meaning} end;
def number($field): {type: (if $field.scalar == "float32" then "number" else "integer" end)} + ({minimum: $field.least, maximum: $field.most} | with_entries(select(.value != null)));
def stated: . as $field
    | if .cases != null then {enum: (.cases | keys_unsorted)}
      elif .lanes == 1 and .scalar != "float32" then number($field) | {anyOf: [., {type: "string", description: "Name of an entry of the nearest list around it"}]}
      elif .lanes == 1 then number($field)
      elif .lanes != null then {type: "array", items: number($field), minItems: (if .count == null then .lanes else 1 end), maxItems: .lanes} | . as $numbers | ($book.constants[$field.type] // {} | keys) | if . == [] then $numbers else {anyOf: [$numbers, {enum: .}]} end
      elif .count == null then .type | reference
      else {anyOf: [{type: "array", items: (.type | reference), maxItems: .count}, {type: "object", additionalProperties: (.type | reference)}]} end
    | described($field);
{
    "$schema": "https://json-schema.org/draft/2020-12/schema",
    type: "object",
    properties: ({"$schema": {type: "string"}} + ($records | map({key: ., value: {type: "object", additionalProperties: reference}}) | from_entries)),
    additionalProperties: false,
    "$defs": ($records | map(. as $record | {enum: (($book.documents[.] // {} | keys) + ($book.constants[.] // {} | keys))} as $names | {key: ., value: {
        anyOf: [$names, {
            type: "object",
            properties: ({base: $names, name: {type: "string"}, source: {type: "string", description: "Where a measured value comes from"}} + ($book.fields[$record] | map_values(stated))),
            additionalProperties: false
        }]
    }}) | from_entries)
}
