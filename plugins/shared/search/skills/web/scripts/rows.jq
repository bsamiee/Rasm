include "search";

# --- [CONSTANTS] ------------------------------------------------------------------------

def conduct: "Name candidates from several search angles before checking any. Keep a found row once the page of its owner or registry confirms every criterion, and keep every row of the input data. Leave a field null where no page states it.";

# --- [OPERATIONS] -----------------------------------------------------------------------

def operands(prefix): [$ARGS.positional[1:][] | select(startswith(prefix))];

def schema:
    [.[] | capture("^(?<key>[^:]+?)\\s*(:\\s*(?<description>.+))?$") | {key, value: {type: ["string", "null"], description: (.description // .key)}}]
    | {type: "object", required: ["rows"], properties: {rows: {type: "array", items: {
        type: "object", required: ["name"], properties: ({name: {type: "string"}} + from_entries)
    }}}};

def cells($fields; $grounds; $sources):
    .key as $row | .value
    | [.name, ($fields[] as $field | "\(.[$field] // "-") \([$grounds["structured.rows[\($row)].\($field)"].citations[]?.url | "[\($sources[.])]"] | add // "")")]
    | map(gsub("\\s*[|\\n]\\s*"; " / ") | trim);

def line: "| \(join(" | ")) |";

# --- [COMPOSITION] ----------------------------------------------------------------------

def run:
    ["+", "-", "agent_run_"] as $prefixes
    | {
        query: $ARGS.positional[0], effort: "auto", systemPrompt: conduct, outputSchema: ($ARGS.positional[1:] - operands($prefixes[]) | schema),
        previousRunId: operands("agent_run_")[0], input: ({data: operands("+"), exclusion: operands("-")} | map_values(select(. != []) | map({name: .[1:]})))
    }
    | map_values(select(. != null and . != {}))
    | {url: "\(engines.exa.url)/agent/runs", header: [engines.exa.header, "Accept: text/event-stream"], "max-time": 900, json: tojson}
    | request;

def table:
    last(inputs | ltrimstr("data: ") | fromjson?)
    | (.output.structured.rows // error(.error // .)) as $rows
    | [.output.grounding[]] as $grounds
    | ([$grounds[].citations[].url] | unique | to_entries | INDEX(.value) | map_values(.key + 1)) as $sources
    | ([$rows[] | keys_unsorted[]] | unique - ["name"]) as $fields
    | "# Rows of \(.id), \(.stopReason)", "", (["name"] + $fields | line, (map("---") | line)),
    ($rows | to_entries[] | cells($fields; INDEX($grounds[]; .field); $sources) | line),
    "", "# Sources", "", ($sources | to_entries[] | "[\(.value)] <\(.key)>");
