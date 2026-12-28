include "declarations";
include "presets";
include "listing";

# --- [OPERATIONS] -----------------------------------------------------------------------

def literal: if type == "object" then .constant // "{\(.counted | map(tojson) | join(", "))}" elif length == 1 then .[0] | tojson else "{\(map(tojson) | join(", "))}" end;

def lists($symbol): .rows // {} | to_entries | map({path: .key, name: "\($symbol)_\(.key | gsub("\\W+"; "_"))", value});

def declared($book; $type; $symbol): . as $look | lists($symbol) as $lists
    | if (.follows // .responses // .pictures) != null then error("\($symbol) follows a field or holds a picture, which no constant states") else . end
    | (reduce $lists[] as $list ([]; (reduce ($list.path / ".")[] as $step ($type; $book.fields[.][$step].part)) as $part
        | [$list.value | to_entries[] | .key as $index | .value | declared($book; $part; "\($list.name)_\($index)")] as $rows
        | . + [$rows[].before[]] + ["PRESET \($part) \($list.name)[] = {\($rows | map(.text) | join(", "))};"])) as $before
    | {$before, text: "{\(([$look.values | to_entries[] | ".\(.key) = \(.value | literal)"] + [$lists[] | ".\(.path) = {\(.name), \(.value | length)}"]) | join(", "))}"};

(book($ARGS.named; joined) | .symbolic = true) as $book
| looks($book; $book.fields | map_values(true); .record as $record | "\($record)_\(.name)" as $symbol | preset | declared($book; $record; $symbol) + {$record, $symbol}) | .before[], "PRESET \(.record) \(.symbol) = \(.text);"
