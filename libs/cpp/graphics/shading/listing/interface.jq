include "declarations";

# --- [OPERATIONS] -----------------------------------------------------------------------

def number: {measured: "NUMBER(\(.))"};

def interface($book; $prefixes; $roots; $named): functions($prefixes) as $functions
    | def vector: ($book.scalars[.].lanes // 1) > 1 and $book.records[.] == null;
      def lanes: . as $record | $book.scalars[$record] as $scalar | {size: ("sizeof(\($record))" | number), alignment: ("alignof(\($record))" | number),
          fields: [range($scalar.lanes) | {name: (["x", "y", "z", "w"][.] // "s\(.)"), offset: ("\(.) * sizeof(\($scalar.lane))" | number), kind: "field", type: $scalar.lane, pointer: 0, count: 1}]};
      def layout: . as $record | (first($prefixes[] | select("\(.)interface" == $record)) // null) as $table | if $book.records[$record] == null then {} else {
          size: ("sizeof(\($record))" | number), alignment: ("alignof(\($record))" | number),
          fields: [$book.records[$record].fields | to_entries[] | .key as $index | .value
              | {name, offset: ((if $book.scalars[$record] != null then "\($index) * sizeof(\(.type))" else "offsetof(\($record), \(.name))" end) | number)}
                + (if $table != null then {kind: "function"} + ($functions["\($table)\(.name)"] // error("no declaration for \($table)\(.name)"))
                   else {kind: "field", type, pointer, count: (.count // 1)} end)]
      } end;
      ([$functions[] | (.result, .parameters[]) | .type] + ($roots | map(select($book.records[.] != null))) | unique
          | until(([$prefixes[] | "\(.)interface"]) as $tables | ([.[] | select(IN($tables[]) | not) | $book.records[.]?.fields[]? | .type] - .) == [];
              ([$prefixes[] | "\(.)interface"]) as $tables | . + [.[] | select(IN($tables[]) | not) | $book.records[.]?.fields[]? | .type] | unique)) as $reached
    | if $reached == [] then {} else {interface: {
        digest: $book.digest,
        functions: ($functions | with_entries(.key as $name | .value += ("\($name | rtrimstr("_plan"))_role" as $role | if ($name | endswith("_plan")) and $book.enumerations[$role] != null then {roles: $role} else {} end))),
        records: ($reached | map(select(vector) | {key: ., value: lanes}) + map(select(in($book.records)) | {key: ., value: layout}) | from_entries),
        scalars: (($reached | map(select(vector | not))) + ($reached | map(select(vector) | $book.scalars[.].lane)) | unique - ($book.records | keys) - ["void", "char", "bool", "size_t"] | map({key: ., value: {measured: "SCALAR(\(.))"}}) | from_entries),
        cases: ($reached + $named + [$functions | keys[] | "\(rtrimstr("_plan"))_role"] | unique | map(select(in($book.enumerations)) | . as $enum | {
            key: $enum, value: ($book.enumerations[$enum].cases | map({key: (.notes.ucum[0] // .name), value}) | from_entries)}) | from_entries)
    }} end;
