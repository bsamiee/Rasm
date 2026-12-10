include "format";

# --- [OPERATIONS] -----------------------------------------------------------------------

# --- [VERSION]

def classify($commit; $graph):
    $graph as {$nodes, $dependencies}
    | {attach: "attach", publish: "nx-release-publish"} as $targets
    | def names(rows): [rows.project] | join(",");
      map({tag: .} + capture("^(?<project>.+)@(?<version>[^@]+)$")
        | $nodes[.project].data as {metadata: {$technologies}, targets: $declared}
        | .targets = [$targets[] | select($declared[.])]
        | .job = first((select(IN($technologies[]?; "unreal")) | "unreal"), (select(IN($technologies[]?; "chrome")) | "browser"), (select(.targets != []) | "deliver"), "version"))
    | INDEX(group_by(.job)[]; .[0].job) as {$browser, $deliver, $unreal}
    | ([[], [$deliver[]?.project]]
        | until(last == []; [add, ([$dependencies[last[]][]?.target | select($nodes[.])] | unique) - add])
        | [$nodes[first[]].data.metadata.technologies[]?]) as $built
    | {$commit, tags: map(.tag), browser: names($browser[]?)}
        + ($targets | map_values(. as $target | names($deliver[]? | select(IN(.targets[]; $target)))))
        + {
            publishers: [$nodes[$deliver[]?.project].data.targets[$targets.publish].metadata.technologies[]?] | unique,
            cmake: IN($built[]; "cpp"),
            codesign: IN($built[]; "swift", "xcode"),
            engines: [$unreal[]? | {engine: $nodes[.project].data.metadata.engines[]?, project}] | group_by(.engine) | map({engine: .[0].engine, projects: names(.[])}),
            rows: .
        };

def outputs: del(.rows) | to_entries[] | "\(.key)=\(.value)";

def summary($repository):
    "### [RELEASE]", "",
    "Projects released at commit [`\(.commit[:7])`](\($repository)/commit/\(.commit)):", "",
    (.rows | sort_by(.job, .project) | map({project: "`\(.project)`", version: "[`\(.version)`](\($repository)/releases/tag/\(.tag | @uri))", job: "`\(.job)`", targets: ((.targets | select(length > 0) | "`\(join("`, `"))`") // "None")}) | table({}));

# --- [ATTEST]

def assets_query: "{ repository(owner: \"{owner}\", name: \"{repo}\") { \(to_entries | map(@json "r\(.key): release(tagName: \(.value)) { tagName url releaseAssets(first: 100) { nodes { name size digest } } }") | join(" ")) } }";

def assets_summary:
    "### [RELEASE_ASSETS]", "",
    (map({release: "[`\(.tag)`](\(.url))", asset: "`\(.name)`", size: (.size | iec), digest: "`\((.digest / ":")[1][:12])`"})
        | select(length > 0) | "Release assets with a digest:", "", table({size: "-:"}))
    // "No release asset has a digest, and the job attests nothing.";
