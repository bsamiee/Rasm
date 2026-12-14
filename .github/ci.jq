import "ci-matrix" as $matrix {search: "./"};
import "nx" as $nx {search: "./.."};
import "path-filters" as $filters {search: "./"};

# --- [CONSTANTS] ------------------------------------------------------------------------

def all_plugins:
    [$nx::nx[0].plugins[] | (strings // .plugin) | select(startswith("@rasm/nx-")) | ltrimstr("@rasm/nx-") | select(. != "workspace")] | unique;

def disable_for($nx_plugins):
    (all_plugins - $nx_plugins) | join(",");

def system_platform:
    {linux: "linux", darwin: "darwin", windows: "win32"}[split("-")[1]] // error("Unsupported system \(.)");

def selection($id):
    $nx::nx[0].sync.generatorOptions["@rasm/nx-workspace:path-filters"].filters[$id]
    | {targets, configuration, require: .metadata};

def literal_prefix: sub("[*?\\[\\]{}()!\\\\].*$"; "");

def full_pattern:
    "^(flake\\.(nix|lock)|nx\\.json|package\\.json|pnpm-(lock\\.yaml|workspace\\.yaml)|\\.github/|libs/typescript/developer/nx/|products/developer/nx/workspace/)";

# --- [OPERATIONS] -----------------------------------------------------------------------

def graph_nodes: .graph.nodes // .nodes;

# --- [PLAN]

def select_jobs($changed; $full; $runners; $main_push):
    map(
        . as {$id, $system, $nx_plugins}
        | [$filters::filters[0][$id][] | literal_prefix] as $paths
        | select($paths | length > 0)
        | select($full or any($changed[]; startswith($paths[])))
        | del(.nx_plugins)
        + {
            platform: ($system | system_platform),
            runner: $runners[$system].runner,
            timeout: $runners[$system].timeout,
            disable_plugins: disable_for($nx_plugins),
            projects: selection($id),
            save_caches: (.save_caches // [] | select($main_push) // [])
        }
    );

def plan($changed; $runners; $ref; $event):
    ($event == "workflow_dispatch" or ($changed | length == 0) or any($changed[]; test(full_pattern))) as $full
    | ($ref == "refs/heads/main" and $event != "pull_request") as $main
    | ($main and $event == "push") as $main_push
    | {changed: ($changed | length), $full}
    + ($matrix::matrix[0] | .unreal |= map(select($main)) | map_values(select_jobs($changed; $full; $runners; $main_push)));

def plan_outputs($base; $head):
    "base=\($base)",
    "head=\($head)",
    (to_entries[] | select(.value | arrays | length > 0) | "\(.key)=\(.value | tojson)");

def job_row:
    "| \(.name) | `\(.runner)` | `\(.env // .id)` | `\((.projects | [.targets[]?, .configuration?] | map(select(. != null)) | join(":")) // "none")` |";

def plan_summary($base; $head):
    "### CI plan",
    "",
    "- Comparison: `\($base)` → `\($head)` (\(.changed) changed files, scope: `\((select(.full) | "full") // "affected")`)",
    "",
    "| Job | Runner | Env | Targets |",
    "| :--- | :--- | :--- | :--- |",
    (.[] | arrays[] | job_row);

# --- [PROJECTS]

def platform:
    ($ARGS.named.platform | strings | select(length > 0))
    // ($ENV.JOB_PLATFORM | strings | select(length > 0))
    // error("Missing job platform");

def supported: IN(platform; (.metadata.platforms // [platform])[]);

def qualified($selection):
    (.metadata + {name: [.name], host: [.metadata.host], hosted: [.metadata.host != null]}) as $facts
    | def matches: IN($facts[.key][]?; .value[]);
    (($selection.require // {}) + (($ENV.ENGINE | values | {engines: [.]}) // {})) as $require
    | supported
    and all($selection.reject // {} | to_entries[]; matches | not)
    and all($require | to_entries[]; matches);

def traced($name): $ENV.NX_TRACE | select(length > 0) | "NX_PROFILE=\(.)-\($name).json";

def declared_tasks($targets; $configuration):
    .[] | .name as $name
    | $targets[] as $target
    | .targets[$target] | values
    | select($configuration == null or .configurations[$configuration] != null)
    | {$name, $target, $configuration};

def batches:
    group_by(.name, .configuration)
    | map({project: .[0].name, configuration: .[0].configuration, targets: map(.target) | unique})
    | group_by(.targets, .configuration)[]
    | .[0] as {$targets, $configuration}
    | ["--targets=\($targets | join(","))", "--projects=\(map(.project) | join(","))", ($configuration | strings | "--configuration=\(.)")];

# --- [TASKS]

def affected($selection):
    $selection as {$targets, $configuration}
    | ["affected", "--targets=\($targets | join(","))", ($configuration | strings | "--configuration=\(.)"), "--explain=\($ENV.RUNNER_TEMP)/affected.json"]
    | @sh;

def runs($selection; $affected):
    $selection as {$targets, $configuration}
    | .nodes as $nodes
    | INDEX($affected[]; split(":")[:2] | join(":")) as $changed
    | def touched: select($changed["\(.name):\(.target)"]);
    [$nodes[].data | select(.root != "." and qualified($selection))]
    | [([declared_tasks($targets; $configuration) | touched] | batches)]
    | to_entries[] as {key: $n, value: $argv}
    | [traced($n), "NX_FORCE_REUSE_CACHED_GRAPH=true", "nx", "run-many", $argv[]]
    | @sh;

def engines($affected): "engines=\([graph_nodes[$affected[]].data.metadata.engines[]?] | unique | tojson)";

# --- [SUMMARY]

def remote_cache_state:
    if $ENV.NX_REMOTE_STATE == "disabled" then "unavailable"
    elif $ENV.NX_SELF_HOSTED_REMOTE_CACHE_READ_ONLY == "true" then "read-only"
    else "read-write" end;

def job_summary($affected; $caches; $rows):
    "### \($ENV.JOB_NAME)",
    "",
    "| Metric | Value |",
    "| :--- | :--- |",
    "| System | `\($ENV.JOB_SYSTEM)` (`\($ENV.RUNNER_ENVIRONMENT)`) |",
    "| Affected tasks | `\($affected | length)` |",
    "| Nx remote cache | `\(remote_cache_state)` |",
    ($rows | to_entries[] | "| \(.key) | `\(.value)` |"),
    ($caches | to_entries[] | "| Cache `\(.key)` | `\(.value)` |");

# --- [DEPLOYS]

def deploy_disable_plugins: disable_for(["pulumi", "typescript", "vite"]);

def stacks($infra): "projects=\(join(","))", "infra=\(any(. == $infra))", "apps=\(map(select(. != $infra)) | join(","))";

def deploy_summary($affected):
    "### Cloud stacks",
    "",
    "- Commit: `\($ENV.GITHUB_SHA)`",
    "- Selection: \(if $affected then "stacks changed since the last successful Deploy" else "every stack" end)",
    (.[] | "- Stack: `\(.)`"),
    (select(length == 0) | "- No stack changed");

# --- [RELEASES]

def retained_packages($name):
    .artifacts
    | (arrays // error("Missing artifact list"))
    | (select(length == 0) | "status=missing")
      // (select(length == 1 and .[0].expired == false and .[0].name == $name) | "status=found")
      // error("Expected one unexpired archive of retained packages");

def credentials: [$ENV.CREDENTIALS | fromjson | .[] | select(($ENV[.] // "") == "")] | select(length > 0) | error("Publishing requires \(join(", "))");
