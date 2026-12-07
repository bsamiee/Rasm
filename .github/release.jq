include "format";

# --- [OPERATIONS] -----------------------------------------------------------------------

# --- [VERSION]

def classify($commit; $graph):
    $graph as {nodes: $n, dependencies: $d}
    | def tech($t): $n[.].data.metadata.technologies // [] | index($t) != null;
      def closure: (. + [.[] | $d[.][]?.target | select($n[.])] | unique) as $next | if $next == . then . else $next | closure end;
    [.[] | {tag: .} + capture("^(?<project>.+)@(?<version>[^@]+)$")
        | .targets = [$n[.project].data.targets // {} | keys[] | select(. == "attach" or . == "nx-release-publish")]
        | .job = (.project as $p | if $p | tech("unreal") then "unreal" elif $p | tech("chrome") then "browser" elif .targets != [] then "deliver" else "version" end)] as $rows
    | def list(f): $rows | map(select(f) | .project) | join(",");
    ($rows | map(select(.job == "deliver") | .project) | closure) as $built
    | {
        $commit,
        tags: ($rows | map(.tag)),
        browser: list(.job == "browser"),
        attach: list(.job == "deliver" and (.targets | index("attach"))),
        publish: list(.job == "deliver" and (.targets | index("nx-release-publish"))),
        publishers: [$rows[] | select(.job == "deliver") | $n[.project].data.targets["nx-release-publish"].metadata.technologies[]?] | unique,
        cmake: ($built | any(tech("cpp"))),
        codesign: ($built | any(tech("swift") or tech("xcode"))),
        engines: [$rows[] | select(.job == "unreal") | .project as $p | $n[$p].data.metadata.engines[]? | {engine: ., project: $p}] | group_by(.engine) | map({engine: .[0].engine, projects: map(.project) | join(",")}),
        rows: $rows
      };

def outputs: del(.rows) | to_entries[] | "\(.key)=\(.value | if type == "string" then . else tojson end)";

def summary:
    "\($ENV.GITHUB_SERVER_URL)/\($ENV.GITHUB_REPOSITORY)" as $repo
    | "### [RELEASE]", "",
      "Projects released at commit [`\(.commit[:7])`](\($repo)/commit/\(.commit)):", "",
      (.rows | sort_by(.job, .project) | map({project: "`\(.project)`", version: "[`\(.version)`](\($repo)/releases/tag/\(.tag | @uri))", job: "`\(.job)`", targets: (.targets | map("`\(.)`") | join(", ") | if . == "" then "None" end)}) | table({}));

# --- [ATTEST]

def assets_query: "{ repository(owner: \"{owner}\", name: \"{repo}\") { \(to_entries | map("r\(.key): release(tagName: \(.value | tojson)) { tagName url releaseAssets(first: 100) { nodes { name size digest } } }") | join(" ")) } }";

def assets_summary:
    "### [RELEASE_ASSETS]", "",
    if length == 0 then "No release asset has a digest, and the job attests nothing."
    else "Release assets with a digest:", "",
        (map({release: "[`\(.tag)`](\(.url))", asset: "`\(.name)`", size: (.size | iec), digest: "`\(.digest[7:19])`"}) | table({size: "-:"})) end;
