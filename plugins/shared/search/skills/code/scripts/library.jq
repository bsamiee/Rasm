# --- [CONSTANTS] ------------------------------------------------------------------------

def lookup: "query($owner: String!, $name: String!, $version: String!, $issues: String!) {
    repository(owner: $owner, name: $name) {
        url homepageUrl isArchived primaryLanguage { name } defaultBranchRef { name }
        languages(first: 4, orderBy: {field: SIZE, direction: DESC}) { nodes { name } }
        refs(refPrefix: \"refs/tags/\", query: $version, first: 100) { nodes { name } }
        releases(first: 100, orderBy: {field: CREATED_AT, direction: DESC}) { nodes { tagName publishedAt description } }
    }
    search(query: $issues, type: ISSUE_ADVANCED, first: 10) { nodes {
        ... on Issue { state title url updatedAt }
        ... on PullRequest { state title url updatedAt }
    } }
}";

def post: "curl --silent --show-error --compressed --header 'Accept: application/json, text/event-stream'";

def sites: "-g '**/*test*/**' -g '**/*test*' -g '**/*spec*' -g '**/*example*/**' -g '**/*sample*/**'";

def answer: {type: "deep", numResults: 10, outputSchema: {
    type: "text", description: "Direct answer for the version asked, with exact signatures, defaults, and a short code example from its sources, each claim followed by its source number as [n], stating where versions differ or sources leave a part open"
}};

# --- [OPERATIONS] -----------------------------------------------------------------------

# --- [LIBRARY]

def endpoint: "url = \("https://api.deps.dev/v3alpha/purl/\($ARGS.positional[0] | @uri)" | tojson)";

def versions: [.package.versions[] | {version: .versionKey.version, date: .publishedAt[:10], isDefault}];

def stable: versions | (map(select(.isDefault)) + [max_by(.date)])[0];

def library:
    [inputs] as [$listing, $release] | $ARGS.named.package as $package
    | {
        $package, version: ($release.version.versionKey.version // $ARGS.named.version), date: $release.version.publishedAt[:10],
        stable: (($listing | values | stable) // null), latest: (($listing | values | versions | max_by(.date)) // null),
        advisories: [$release.version.advisoryKeys[]?.id], links: [$release.version.links[]? | select(.label | IN("HOMEPAGE", "DOCUMENTATION")).url],
        repository: (first(($release.version.links // [{url: "github.com/\($package)"}])[].url
            | capture("github\\.com[/:](?<owner>[^/]+)/(?<name>[^/#?]+?)(?:\\.git)?(?:[/#?]|$)")) // error("\($package) links no GitHub repository"))
    };

def request:
    $ARGS.named.library | {query: lookup, variables: (.repository + {
        version, issues: "repo:\(.repository.owner)/\(.repository.name) (\($ARGS.positional | map(tojson) | join(" OR ")))"
    })};

def tag($library):
    ($library.package | split("/")[-1] | ascii_downcase) as $name
    | [.refs.nodes[].name | select($library.version != "" and test("(^|[^0-9.])\\Q\($library.version)\\E$"))]
    | min_by([(ascii_downcase | contains($name) | not), length]);

def domains($library):
    [.url, .homepageUrl, $library.links[] | values | sub("^https?://(www\\.)?"; "") | sub("/([^/]*\\.[^/]*)?$"; "") | select(. != "")]
    | [.[0], (.[1:][] | select(startswith("github.com") | not))] | unique;

# --- [REPORT]

def heading($library; $tag):
    "# \([$library.package, $library.version] - [""] | join(" "))",
    "<\(.url)> \($tag // .defaultBranchRef.name), \(.primaryLanguage.name)\(if .isArchived then ", archived" else "" end)",
    ($library | .date | values | "published \(.), stable \($library.stable | "\(.version) \(.date)"), latest \($library.latest | "\(.version) \(.date)")"),
    ($library.advisories | select(. != []) | "advisories \(join(", "))");

def issues: .search.nodes[] | "\(.state) \(.updatedAt[:10]) \(.title) <\(.url)>";

def changes($symbols):
    .repository.releases.nodes[] | "\(.tagName) \(.publishedAt[:10])" as $release
    | .description // "" | splits("\\r?\\n") | select([contains($symbols[])] | any) | "\($release) \(.[:400])";

# --- [PARTS]

def answered: .error // (.output.content, "", ([.output.grounding[].citations[].url] | (to_entries[] | "[\(.key + 1)] <\(.value)>")), (select(.output.grounding == []).results[] | "<\(.url)>"));

def member($name):
    [inputs] as [$definition, $search]
    | ($definition.results // []) as $declared
    | ([$definition, $search | .message // (select(.results == []).note) | values] | unique[]),
    ((($declared | map(select(.qualifiedName | endswith($name | gsub("::"; ".")))) | select(. != [])) // $declared)[:5][]
        | "definition <\(.url)>\n\(.signature[:1200])\n"),
    ([$search.matches[]? | select(.text | test("^\\s*(import|use|using|from|export .* from|//|/?\\*|#)") | not)
        | select(. as $site | all($declared[]; .path != $site.path or .startLine > $site.line or .endLine < $site.line))]
        | to_entries | group_by(.value.path) | map(.[0]) | sort_by(.key)[:3][].value
        | "call site <\(.url)>\n\([.before[]?.text, .text, .after[]?.text] | join("\n"))\n"),
    ($search | select(.matches == []).notes[]?);

def passages($id): select(test("(^|\\n)Library: ") | not), select(test("(^|\\n)Library: \\Q\($id)\\E(/|\\n)"; "i"));

def public:
    ltrimstr("data: ") | fromjson? | .error.message // (
        [.result.content[]?.text | capture("^Repository: (?<repository>.+)\\n(?:.*\\n)*?URL: (?<url>.+)\\n(?:License: (?<license>.+)\\n)?(?:.*\\n)*?--- Snippet 1 \\(Line (?<line>\\d+)\\) ---\\n(?<code>(?:.|\\n)*?)\\s*(?:\\n--- Snippet|\\z)")]
        | to_entries | group_by(.value.repository) | map(.[0]) | sort_by(.key)[:5][].value | "<\(.url)#L\(.line)> \(.license)\n\(.code)\n"
    );

# --- [COMMANDS]

def text($title; g): [g] | select(. != []) | "printf '%s\\n' \(["", "# \($title)", "", .[]] | map(@sh) | join(" "))";

def run($title; $command): "found=$({ \($command); } 2>&1); [ -z \"$found\" ] || printf '\\n# %s\\n\\n%s\\n' \($title | @sh) \"$found\"";

def part($flags; $filter): "jq \($flags) -L \(get_search_list[0] | @sh) \("include \"library\"; \($filter)" | @sh)";

# --- [COMPOSITION] ----------------------------------------------------------------------

def commands:
    $ARGS.named as {$library, $question} | $ARGS.positional as $symbols
    | .data.repository as $repository
    | ($repository | tag($library)) as $tag
    | ($tag // $repository.defaultBranchRef.name) as $ref
    | ($tag | (values | " --tag \(@sh)") // "") as $at
    | ($library.version | (select($tag | values | test("^v?[0-9]")) | " --library-version \(@sh)") // "") as $release
    | "/\($library.repository.owner)/\($library.repository.name)" as $id
    | ([($library.package | split("/")[-1]), $library.version] - [""] | join(" ")) as $subject
    | "printf '%s\\n' \([$repository | heading($library; $tag)] | map(@sh) | join(" "))",
    run("Answer"; "\(post) --max-time 30 --json \(answer + {query: "\($subject): \($question)", includeDomains: ($repository | domains($library))} | tojson | @sh) --header \"x-api-key: $EXA_API_KEY\" https://api.exa.ai/search | \(part("-r"; "answered"))"),
    ($symbols[] as $symbol | ([$symbol | scan("[\\w.:-]+")][0] // $symbol) as $member
        | run("\($member) at \($ref)"; "{ ctx7 code --json --op definition\($at) -- \($id | @sh) \($member | @sh); ctx7 code --json -F -C 4 --head-limit 100 \(sites)\($at) -- \($id | @sh) \($symbol | @sh); } | \(part("-rn"; "member(\($member | tojson))"))"),
        run("Public code holding \($symbol)"; "\(post) --max-time 8 --json \({jsonrpc: "2.0", id: "\($symbol) \(now)", method: "tools/call", params: {name: "searchGitHub", arguments: {
            query: $symbol, matchCase: true, language: [$repository.languages.nodes[].name]
        }}} | tojson | @sh) https://mcp.grep.app | \(part("-Rr"; "public"))")),
    run("Documentation"; "ctx7 search \($question | @sh) --library \($id | @sh)\($release) | \(part("-Rrs"; "passages(\($id | tojson))"))"),
    (.data | text("Issues and pull requests"; issues), text("Release notes"; changes($symbols)));
