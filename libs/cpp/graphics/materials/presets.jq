def refused($place; $why): error("\($place) \($why)");

def rounding: fabs * pow(2; -23);

def number($field; $place): if type != "number" then refused($place; "is \(tojson), no number")
    elif $field.scalar != "float32" and floor != . then refused($place; "is \(tojson), no integer")
    elif ($field.least != null and . < ($field.least | . - rounding)) or ($field.most != null and . > ($field.most | . + rounding)) then refused($place; "is \(.), outside \($field.least // "any") to \($field.most // "any")")
    else . end;

def constant($book; $kind): type == "string" and $book.constants[$kind][.] != null;

def formed($book; $record; $place; $node): . as $held
    | ($node | if type == "string" then {base: .} elif type == "object" then . else refused($place; "is \(tojson), neither a preset of \($record) nor its values") end) as $node
    | reduce ($node | del(.base, .source) | to_entries[]) as $stated (
        if $node.base == null and $held.constant? != null then refused($place; "changes \($held.constant), a measured constant")
        elif $node.base == null then $held // {}
        elif $book.taken["\($record).\($node.base)"] then refused($place; "stands on itself")
        elif $book.documents[$record][$node.base] != null then $book.documents[$record][$node.base] as $base | null | formed($book | .taken["\($record).\($node.base)"] = true; $record; "\($record).\($node.base)"; $base)
        elif $node.base | constant($book; $record) | not then refused($place; "stands on \($node.base), no preset of \($record)")
        elif $node | del(.base, .source, .name) != {} then refused($place; "changes \($node.base), a measured constant")
        else {constant: $node.base, source: $book.constants[$record][$node.base].source} end;
        "\($place).\($stated.key)" as $at | $stated.value as $value | $book.fields[$record][$stated.key] as $field
        | .[$stated.key] |= if $stated.key == "name" then $value
            elif $field == null then refused($at; "is no field of \($record)")
            elif $field.cases != null then $value | if type == "string" and $field.cases[.] != null then . else refused($at; "is \(tojson), none of \($field.cases | keys_unsorted | join(", "))") end
            elif $field.lanes == 1 then $value | if type == "string" and $field.scalar != "float32" then . else number($field; $at) end
            elif $field.lanes != null then $value | if constant($book; $field.type) then {constant: .} elif type == "array" and (length == $field.lanes or ($field.count != null and length < $field.lanes)) then map(number($field; $at)) else refused($at; "needs \($field.lanes) numbers, not \($value | tojson)") end
            elif $field.count == null then formed($book; $field.type; $at; $value)
            elif $value | type == "array" then (. // []) as $before | $value | if length > $field.count then refused($at; "has \(length) entries, \($field.count) fit") else . end
                | to_entries | map(.key as $index | (.value | if type == "string" then {base: .} else . end) as $entry | first($before[] | select(.name != null and .name == $entry.name?)) // null | formed($book; $field.type; "\($at).\($entry.name? // $index)"; $entry))
            else reduce ($value | to_entries[]) as $entry (.; (map(.name) | index([$entry.key])) as $index | if $index == null then refused($at; "has no entry \($entry.key)") else .[$index] |= formed($book; $field.type; "\($at).\($entry.key)"; $entry.value) end)
            end)
    | .source = ($node.source // .source);

def resolved($book): $book.documents | to_entries[] | .key as $record | .value | to_entries[] | .key as $name | .value as $node
    | null | formed($book; $record; "\($record).\($name)"; $node) | {record: $record, name: $name, symbol: "\($record)_\($name)", source, value: .};

def written($fields; $record; $place; $lists): . as $value | if .constant != null then .constant else
    ([$fields[$record] | to_entries[] | select(.value.scalar == null and .value.cases == null and .value.count != null) | $value[.key] // empty | map(.name)] + $lists) as $lists
    | [$fields[$record] | to_entries[] | .key as $name | .value as $field | "\($place).\($name)" as $at | $value[$name] | select(. != null)
        | def entry: . as $wanted | first($lists[] | index([$wanted]) // empty) // refused($at; "names \($wanted), no entry around it") | number($field; $at);
          def text: if type == "object" and .constant != null then .constant elif $field.cases != null then $field.cases[.] elif $field.scalar == "float32" then tojson | if test("[.eE]") then "\(.)F" else "\(.).0F" end
              elif $field.scalar != null then (if type == "string" then entry else . end) | if $field.scalar == "int32" then tojson else "\(.)U" end
              else written($fields; $field.type; if .name then "\($at).\(.name)" else $at end; $lists) end;
          ".\($name) = " + if type == "array" then "{" + (map(text) | (($field.lanes // 1) / ($field.count // 1)) as $wide | if $field.count != null and $wide > 1 then [range(0; length; $wide) as $first | "{" + (.[$first:$first + $wide] | join(", ")) + "}"] else . end | join(", ")) + "}" else text end]
    | "{" + join(", ") + "}" end;

def called($fields; $record; $path): . as $value | $fields[$record] | to_entries[] | .key as $name | .value as $field | $value[$name] | select(. != null and $field.scalar == null and $field.cases == null)
    | if type == "array" then to_entries[] | "\($path)\($name)[\(.key)]" as $place | (select(.value.name != null) | {key: $place, value: .value.name}), (.value | called($fields; $field.type; "\($place).")) else called($fields; $field.type; "\($path)\($name).") end;
