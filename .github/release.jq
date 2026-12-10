include "format";

# --- [OPERATIONS] -----------------------------------------------------------------------

# --- [VERSION]

def classify($commit; $graph):
    $graph as {$nodes, $dependencies}
    | {attach: "attach", publish: "nx-release-publish"} as $targets
    | map({tag: .} + capture("^(?<project>.+)@(?<version>[^@]+)$")
        | $nodes[.project].data as {metadata: {$technologies}, targets: $declared}
        | .targets = [$targets[] | select($declared[.])]
        | .job = first((select(IN($technologies[]?; "unreal")) | "unreal"), (select(IN($technologies[]?; "chrome")) | "browser"), (select(.targets != []) | "deliver"), "version"))
    | INDEX(group_by(.job)[]; .[0].job) as {$browser, $deliver, $unreal}
    | {$commit, tags: map(.tag), browser: [$browser[]?.project]}
        + ($targets | map_values(. as $target | [$deliver[]? | select(IN(.targets[]; $target)).project]))
        + {publishers: [$nodes[$deliver[]?.project].data.targets[$targets.publish].metadata.technologies[]?] | unique}
        + ([[], [$deliver[]?.project]]
            | until(last == []; [add, ([$dependencies[last[]][]?.target | select($nodes[.])] | unique) - add])
            | [$nodes[first[]].data.metadata.technologies[]?]
            | {cmake: IN(.[]; "cpp"), codesign: IN(.[]; "swift", "xcode")})
        + {
            engines: [$unreal[]? | {engine: $nodes[.project].data.metadata.engines[]?, project}] | group_by(.engine) | map({engine: .[0].engine, projects: map(.project)}),
            rows: .
        }
    | (.browser, .[$targets | keys[]], .engines[].projects) |= join(",");

def outputs: del(.rows) | to_entries[] | "\(.key)=\(.value)";

def summary($repository):
    "### [RELEASE]", "",
    "Projects released at commit [`\(.commit[:7])`](\($repository)/commit/\(.commit)):", "",
    (.rows | sort_by(.job, .project) | map({project: "`\(.project)`", version: "[`\(.version)`](\($repository)/releases/tag/\(.tag | @uri))", job: "`\(.job)`", targets: ([(.targets[] | "`\(.)`") // "None"] | join(", "))}) | table({}));

# --- [ATTEST]

def assets_query: [to_entries[] | @json "r\(.key): release(tagName: \(.value)) { tagName url releaseAssets(first: 100) { nodes { name size digest } } }"] | join(" ") | "{ repository(owner: \"{owner}\", name: \"{repo}\") { \(.) } }";

def assets_summary:
    "### [RELEASE_ASSETS]", "",
    (map({release: "[`\(.tag)`](\(.url))", asset: "`\(.name)`", size: (.size | iec), digest: "`\((.digest / ":")[1][:12])`"})
        | select(. != []) | "Release assets with a digest:", "", table({size: "-:"}))
    // "No release asset has a digest, and the job attests nothing.";
