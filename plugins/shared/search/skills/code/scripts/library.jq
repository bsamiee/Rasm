# --- [CONSTANTS] ------------------------------------------------------------------------

def lookup: "query($owner: String!, $name: String!, $version: String!, $issues: String!) {
    repository(owner: $owner, name: $name) {
        url isArchived primaryLanguage { name } defaultBranchRef { name }
        refs(refPrefix: \"refs/tags/\", query: $version, first: 100) { nodes { name } }
        releases(first: 100, orderBy: {field: CREATED_AT, direction: DESC}) { nodes { tagName publishedAt description } }
    }
    search(query: $issues, type: ISSUE_ADVANCED, first: 10) { nodes {
        ... on Issue { state title url updatedAt }
        ... on PullRequest { state title url updatedAt }
    } }
}";

def post: "curl --fail --silent --show-error --compressed --max-time 40 --retry 2 --retry-max-time 40 --header 'Accept: application/json, text/event-stream' --json";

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
        advisories: [$release.version.advisoryKeys[]?.id],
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

# --- [COMMANDS]

def text($title; g): [g] | select(. != []) | "printf '%s\\n' \(["", "# \($title)", "", .[]] | map(@sh) | join(" "))";

def run($title; $command): "printf '\\n# %s\\n\\n' \($title | @sh); { \($command); } 2>&1";

def call($title; $url; $name; $arguments; $filter):
    {jsonrpc: "2.0", id: 1, method: "tools/call", params: {$name, $arguments}} | tojson
    | run($title; "\(post) \(@sh) \($url) | jq -Rr \("ltrimstr(\"data: \") | fromjson? | [.result.content[]?.text] | \($filter)" | @sh)");

# --- [COMPOSITION] ----------------------------------------------------------------------

def commands:
    $ARGS.named as {$library, $question} | $ARGS.positional as $symbols
    | .data.repository as $repository
    | ($repository | tag($library)) as $tag
    | "\($library.repository.owner)/\($library.repository.name)" as $repoName
    | ("/\($repoName)" | ascii_downcase | @sh) as $id
    | "printf '%s\\n' \([$repository | heading($library; $tag)] | map(@sh) | join(" "))",
    run("Documentation"; "ctx7 search \($question | @sh) --library \($id)\($library.version | (select(. != "") | " --library-version \(@sh)") // "")"),
    ($symbols[] | run("Definition of \(.) at \($tag // $repository.defaultBranchRef.name)";
        "ctx7 code --op definition\($tag | (values | " --tag \(@sh)") // "") -- \($id) \([scan("[\\w-]+")][-1] // . | @sh)")),
    call("Wiki answer from the default branch"; "https://mcp.deepwiki.com/mcp"; "ask_wiki_question"; {$repoName, $question}; ".[]"),
    ($symbols[] as $query | call("Public code holding \($query)"; "https://mcp.grep.app"; "searchGitHub"; {$query, matchCase: true, language: [$repository.primaryLanguage.name | values]};
        "[group_by(split(\"\\n\")[0])[][:2][]][:5][] // \"no match\"")),
    (.data | text("Issues and pull requests"; issues), text("Release notes"; changes($symbols)));
