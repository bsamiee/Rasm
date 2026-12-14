import "nx" as $nx {search: "./.."};

# --- [SECTIONS] -------------------------------------------------------------------------

# Arrays hold identifiers, strings hold text, and column names come from the first row's keys
def cell:
    first(
        (arrays | [.[] | values | "`\(.)`"] | select(. != []) | join(", ")),
        (booleans | {"true": "Yes", "false": "No"}[tostring]),
        (numbers | tostring),
        (strings | select(. != "")),
        "None")
    | gsub("\\|"; "\\|");

# GitHub draws a line under a level 2 heading, and sub with sup shrinks its text
def section($title; facts; rows; $none):
    "## <sub><sup>\([($title | ascii_upcase), facts] | join(" · "))</sup></sub>", "",
    ([rows]
        | (select(. == []) | $none),
          (select(. != [])
            | (.[0] | keys_unsorted) as $columns
            | ["[INDEX]", ($columns[] | "[\(ascii_upcase)]")],
              [":-----:", ($columns[] | ":---")],
              (to_entries[] | ["[\(.key + 1 | tostring | "0" * (2 - length) + .)]", (.value[$columns[]] | cell)])
            | "| \(join(" | ")) |")),
    "";

def count($noun): "\(.) \($noun)\({"1": ""}[tostring] // "s")";

def duration:
    round
    | [[. / 3600, "h"], [. % 3600 / 60, "m"], [. % 60, "s"] | .[0] |= floor | select(.[0] > 0) | "\(.[0])\(.[1])"][:2]
    | join(" ")
    | select(. != "") // "0s";

def seconds: (.[:19] + "Z" | fromdate) + ("0" + .[19:23] | tonumber);

def repository_url: "\($ENV.GITHUB_SERVER_URL)/\($ENV.GITHUB_REPOSITORY)";

def comparison: "[`\($ENV.NX_BASE[:7])...\($ENV.NX_HEAD[:7])`](\(repository_url)/compare/\($ENV.NX_BASE)...\($ENV.NX_HEAD))";

# --- [TASKS] ----------------------------------------------------------------------------

def disable_for($nx_plugins):
    [$nx::nx[0].plugins[] | (strings // .plugin) | select(startswith("@rasm/nx-")) | ltrimstr("@rasm/nx-")] | unique - ["workspace"] - $nx_plugins | join(",");

def qualified($selection):
    ($ENV.JOB_PLATFORM // error("Missing job platform")) as $platform
    | (.metadata + {name: [.name], host: [.metadata.host], hosted: [.metadata.host != null]}) as $facts
    | def matches: IN($facts[.key][]?; .value[]);
    (($selection.require // {}) + (($ENV.ENGINE | values | {engines: [.]}) // {})) as $require
    | IN($platform; (.metadata.platforms // [$platform])[])
    and all($selection.reject // {} | to_entries[]; matches | not)
    and all($require | to_entries[]; matches);

def affected($selection):
    $selection as {$targets, $configuration}
    | ["affected", "--targets=\($targets | join(","))", ($configuration | strings | "--configuration=\(.)"), "--explain=\($ENV.RUNNER_TEMP)/affected.json"]
    | @sh;

def tasks($selection; $affected):
    $selection as {$targets, $configuration}
    | INDEX($affected[]; split(":")[:2] | join(":")) as $changed
    | [.nodes[].data | select(.root != "." and qualified($selection))]
    | .[] | .name as $name
    | $targets[] as $target
    | .targets[$target] | values
    | select($configuration == null or .configurations[$configuration] != null)
    | select($changed["\($name):\($target)"])
    | {$name, $target, $configuration};

def batches:
    group_by(.name, .configuration)
    | map({project: .[0].name, configuration: .[0].configuration, targets: map(.target) | unique})
    | group_by(.targets, .configuration)[]
    | .[0] as {$targets, $configuration}
    | {
        title: "\($targets | join(", "))\(($configuration | strings | " (\(.))") // "") · \(length | count("project"))",
        argv: ["--targets=\($targets | join(","))", "--projects=\(map(.project) | join(","))", ($configuration | strings | "--configuration=\(.)")]
    };

# Each line opens with the title its log section prints
def runs($selection; $affected):
    [[tasks($selection; $affected)] | batches]
    | to_entries[] as {key: $n, value: {$title, $argv}}
    | [$title, ($ENV.NX_TRACE | select(length > 0) | "NX_PROFILE=\(.)-\($n).json"), "NX_FORCE_REUSE_CACHED_GRAPH=true", "nx", "run-many", $argv[]]
    | @sh;

# Reads Nx run records, where a task two runs share counts once
def task_summary($title):
    (map((.run.endTime | seconds) - (.run.startTime | seconds)) | add // 0) as $elapsed
    | [.[].tasks[]] | unique_by(.taskId)
    | map(. + {failed: (.status != 0), cached: (.cacheStatus != "cache-miss"), elapsed: ((.endTime | seconds) - (.startTime | seconds))})
    | map(select(.failed)) as $failed
    | section($title;
        "\(length) run",
        ($failed | length | select(. > 0) | "\(.) failed"),
        (map(select(.cached)) | length | select(. > 0) | "\(.) from cache"),
        ($elapsed | select(. > 0) | duration),
        ($ENV.NX_BASE | values | select(. != "") | comparison);
        group_by(.target)[] | max_by(.elapsed) as $longest | {
            target: [.[0].target],
            tasks: length,
            failed: (map(select(.failed)) | length),
            cached: (map(select(.cached)) | length),
            longest: "`\($longest.projectName)` \($longest.elapsed | duration)"
        };
        "No task ran"),
      ($failed | select(. != []) | "> [!CAUTION]", "> Failed: \(map([.taskId] | cell) | join(", "))", "");

def engines($affected):
    [.nodes[$affected[]].data.metadata.engines[]?] | unique | select(. != []) | "engines=\(tojson)";

def engines_from_files:
    [.[] | (.EngineAssociation, .EngineVersion) | strings | capture("^(?:UE_)?(?<release>[0-9]+\\.[0-9]+)").release]
    | unique | select(. != []) | "engines=\(tojson)";

# --- [CACHES] ---------------------------------------------------------------------------

def cache_summary:
    ($ENV.STEPS | fromjson | map_values(.outputs | select(."cache-primary-key")
        | {state: ({"true": "Restored"}[."cache-hit" // ""] // (."cache-matched-key" | values | select(. != "") | "Restored from an older key") // "Missed")})) as $restored
    | ([inputs / "\t" | {key: (.[1] | ltrimstr(".cache/")), value: {size: .[0]}}] | from_entries) as $sizes
    | section("Caches";
        "Nx remote cache \(($ENV | select(.NX_DISABLE_REMOTE_CACHE == "true" or .NX_SKIP_NX_CACHE == "true" or .NX_SELF_HOSTED_REMOTE_CACHE_SERVER == "") | "off")
            // {"true": "read-only"}[$ENV.NX_SELF_HOSTED_REMOTE_CACHE_READ_ONLY // ""] // "read and write")";
        $restored * $sizes | to_entries[] | {cache: [.key], state: .value.state, size: .value.size};
        "No cache is in use");

# --- [DEPLOYS] --------------------------------------------------------------------------

def stacks($infra): "projects=\(join(","))", "infra=\(any(. == $infra))", "apps=\(. - [$infra] | join(","))";

def deploy_summary($infra):
    section("Stacks"; "\(length) selected", ($ENV.NX_BASE | values | select(. != "") | comparison); sort_by(. != $infra)[] | {stack: [.]}; "No stack changed");

# --- [RELEASES] -------------------------------------------------------------------------

def version_summary($commit):
    section("Versions";
        (length | count("project")), ($commit | select(. != "") | "release commit [`\(.[:7])`](\(repository_url)/commit/\(.))");
        .[] | map_values((strings | [.]) // .);
        {"": "Nx selected no version change"}[$commit] // "Every release is already published");

def release_summary:
    section("Releases"; "\(length) published"; .[] | {release: "[`\(.tagName)`](\(repository_url)/releases/tag/\(.tagName | @uri))", assets: (.assets | length)}; "No release was published");

def checksums: .[].assets[] | select(.digest | strings | startswith("sha256:")) | "\(.digest | ltrimstr("sha256:"))  \(.name)";

def retained_packages($name):
    .artifacts
    | (arrays // error("Missing artifact list"))
    | (select(length == 0) | "status=missing")
      // (select(length == 1 and .[0].expired == false and .[0].name == $name) | "status=found")
      // error("Expected one unexpired archive of retained packages");

def credentials: [$ENV.CREDENTIALS | fromjson | .[] | select(($ENV[.] // "") == "")] | select(length > 0) | error("Publishing requires \(join(", "))");
