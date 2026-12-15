# --- [CONSTANTS] ------------------------------------------------------------------------

def engines: {
    exa: {weight: 2, url: "https://api.exa.ai", header: "x-api-key: \($ENV.EXA_API_KEY)"},
    tavily: {weight: 1, url: "https://api.tavily.com", header: "Authorization: Bearer \($ENV.TAVILY_API_KEY)"}
};

def transfer: {compressed: true, "remove-on-error": true, "max-time": 60, retry: 1};

# --- [OPERATIONS] -----------------------------------------------------------------------

def canonical: sub("^https?://(www\\.)?"; "") | sub("(/index)?(\\.(md|html?))?/*(#.*)?$"; "");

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
    | .results // [] | to_entries[] as {key: $rank, $value} | $value | select(.url | canonical | startswith($root))
    | {$engine, $rank, url, title, date: (.publishedDate // .published_date | day), body: (.text // .raw_content),
        passage: (.highlights // [.content] | join(" … ") | gsub("\\s+"; " "))};

def page:
    sort_by(.rank) | unique_by(.engine)
    | .[0] + {
        engines: (map(.engine) | join("+")), title: ((map(.title) - [null, ""])[0] // ""), date: (map(.date) | max // ""),
        score: add(.[] | 1 / (60 + .rank)), body: max_by((.body | length) * engines[.engine].weight).body
    };

def pages:
    [group_by(.url | canonical)[] | page] | sort_by(-.score) | (length | tostring | length) as $width | to_entries
    | map((.key + 1 | tostring) as $place | .key as $above | .value
        | .file = "\("0" * ($width - ($place | length)))\($place)-\(.url | canonical | gsub("[^A-Za-z0-9.]+"; "-") | .[-60:]).md"
        | .passage |= .[:2000 / ($above + 2)]);

# --- [DIGEST]

def digest($pages):
    INDEX($pages[]; .url | canonical) as $files
    | (.[].output | values | "# Answer", .content, "",
        ([.grounding[].citations[].url] | to_entries[] | "[\(.key + 1)] <\(.value)> \($files[.value | canonical].file)"), ""),
    "# Pages in \($ENV.PWD)",
    ($pages[] | "\(.file) \(.engines) \(.date) \(.title) <\(.url)>", (.passage | select(. != "") | ., "")),
    ([.[] | "\(.engine): \(.notices[]?.message, (.error // .detail | values | .error? // .))"] | unique[]);

# --- [COMPOSITION] ----------------------------------------------------------------------

def config:
    [$ARGS.positional | (.[0] | select(test("^https?://")) | section) // question | engines[.name | split("-")[0]] as {$url, $header}
        | transfer + {url: "\($url)/\(.path // "search")", $header, output: "\(.name).json", json: (.body | del(.[] | select(. == [])) | tojson)}
        | [to_entries[] | [.key, (.value | select(. != true) | tojson)] | join(" = ")] | join("\n")]
    | join("\nnext\n");

def files:
    [inputs | .engine = (input_filename | split("-")[0])]
    | ([.[] | hits] | pages) as $pages
    | ($pages[] | .file, "# \(.title)\n\n<\(.url)> \(.date)\n\n\(.body)"), ([digest($pages)] | join("\n"))
    | gsub("\u0000"; "");
