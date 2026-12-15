# --- [CONSTANTS] ------------------------------------------------------------------------

def engines: {
    exa: {weight: 2, url: "https://api.exa.ai", header: "x-api-key: \($ENV.EXA_API_KEY)"},
    tavily: {weight: 1, url: "https://api.tavily.com", header: "Authorization: Bearer \($ENV.TAVILY_API_KEY)"}
};

def transfer: {compressed: true, "remove-on-error": true, "max-time": 60, retry: 1};

# --- [OPERATIONS] -----------------------------------------------------------------------

def canonical: sub("^https?://(www\\.)?"; "") | sub("(/index)?(\\.(md|html?))?/*(#.*)?$"; "");

def request: [to_entries[] | .key as $key | [.value] | flatten[] | [$key, (select(. != true) | tojson)] | join(" = ")] | join("\n");

# --- [REQUESTS]

def section:
    canonical as $path
    | {name: "exa-section", body: {query: $path, includeDomains: [$path], numResults: 100, contents: {text: true}}},
    {name: "tavily-section", path: "crawl", body: {url: ., max_depth: 2, limit: 100, allow_external: false}};

def question:
    .[0] as $question
    | (.[1:] | map(select(test("\\s")))) as $additionalQueries
    | (.[1:] - $additionalQueries) as $includeDomains
    | {text: true, highlights: true} as $contents
    | {name: "exa-answer", body: {
        query: $question, type: "deep", $additionalQueries, $includeDomains, $contents, numResults: 25,
        outputSchema: {type: "text", description: "Direct answer with exact names, flags, versions, and dates from its sources, stating where sources conflict or leave a part open"}
    }},
    ([$question, $additionalQueries[]] | to_entries[] as {$key, value: $query}
        | {name: "exa-\($key)", body: {$query, objective: $question, $includeDomains, $contents}},
        {name: "tavily-\($key)", body: {
            $query, search_depth: "advanced", include_domains: $includeDomains, include_raw_content: "markdown", include_published_date: true
        }});

# --- [PAGES]

def day: (strptime("%a, %d %b %Y %H:%M:%S %Z") | strftime("%F"))? // .[:10];

def hits:
    .engine as $engine | (.base_url // "" | canonical) as $root
    | .results // [] | to_entries[] as {key: $rank, $value} | $value | (.url | canonical) as $key | select($key | startswith($root))
    | {$engine, $rank, $key, url, title, date: (.publishedDate // .published_date | day), body: (.text // .raw_content // .content // ""),
        passage: (.highlights // [.content // ""] | join(" … ") | gsub("\\s+"; " "))};

def page($cited):
    sort_by(.rank) | unique_by(.engine)
    | .[0] + {
        cited: (.[0].key as $key | $cited | index($key)),
        engines: (map(.engine) | join("+")), title: ((map(.title) - [null, ""])[0] // ""), date: (map(.date) | max // ""),
        score: add(.[] | 1 / (60 + .rank)), body: max_by((.body | length) * engines[.engine].weight).body
    };

def pages($cited):
    [group_by(.key)[] | page($cited)] | sort_by(.cited // infinite, -.score) | (length | tostring | length) as $width | to_entries
    | map((.key + 1) as $place | .value | .place = $place
        | (.key | split("/") | [.[0], (.[1:] | last // empty)] | join("-") | gsub("[^A-Za-z0-9.]+"; "-") | .[:60]) as $name
        | .file = "\("0" * ($width - ($place | tostring | length)))\($place)-\($name).md");

# --- [DIGEST]

def excerpt: (select(length > 600) | .[:600] | sub("\\s+\\S*$"; " …")) // .;

def digest($pages; $cited):
    INDEX($pages[]; .key) as $sources
    | (.[].output | values | "# Answer",
        (.content | gsub("(?<!\\w)\\[(?<n>[1-9]\\d*)\\]"; "[\($sources[$cited[(.n | tonumber) - 1] // ""].place // .n)]")), ""),
    "# Pages in \($ENV.PWD)",
    ($pages[] | ([.file, .engines, .date, .title[:120], "<\(.url)>"] - [""] | join(" ")), (select(.place <= 12 and .passage != "") | (.passage | excerpt), "")),
    ([.[] | "\(.engine): \(.notices[]?.message, (.error // .detail | values | .error? // .))"] | unique[]);

# --- [COMPOSITION] ----------------------------------------------------------------------

def config:
    [$ARGS.positional | (.[0] | select(test("^https?://")) | section) // question | engines[.name | split("-")[0]] as {$url, $header}
        | transfer + {url: "\($url)/\(.path // "search")", $header, output: "\(.name).json", json: (.body | del(.[] | select(. == [])) | tojson)} | request]
    | join("\nnext\n");

def files:
    [inputs | .engine = (input_filename | split("-")[0])]
    | [.[].output | values | .grounding[].citations[].url | canonical] as $cited
    | ([.[] | hits] | pages($cited)) as $pages
    | ($pages[] | .file, "# \(.title)\n\n<\(.url)> \(.date)\n\n\(.body)"), ([digest($pages; $cited)] | join("\n"))
    | gsub("\u0000"; "");
