import "nx" as $nx {search: "./.."};

# --- [CONSTANTS] ------------------------------------------------------------------------

def all_plugins:
    [$nx::nx[0].plugins[] | (strings // .plugin) | select(startswith("@rasm/nx-")) | ltrimstr("@rasm/nx-") | select(. != "workspace")] | unique;

def disable_for($keep):
    (all_plugins - $keep) | join(",");

def system_platform($system):
    {linux: "linux", darwin: "darwin", windows: "win32"}[$system | split("-")[1]] // error("Unsupported system \($system)");

def full_pattern:
    "^(flake\\.(nix|lock)|nx\\.json|package\\.json|pnpm-(lock\\.yaml|workspace\\.yaml)|\\.github/|libs/typescript/developer/nx/|products/developer/nx/workspace/)";

def check_lanes:
    [
        {
            id: "browser-linux",
            name: "Browser · Linux",
            system: "x86_64-linux",
            env: "ci-browser",
            deps: ["playwright"],
            batch: false,
            keep: ["chrome", "typescript", "vite", "vitest", "playwright", "docker"],
            writes: ["pnpm", "plugins"],
            capabilities: {pnpm: true, uv: false, plugins: true, strip_dotnet: true},
            projects: {targets: ["check", "test", "build", "pack"], require: {technologies: ["playwright", "webdriverio", "webdriver"]}},
            watch: "^(libs/typescript/(web|graphics|typography|documents|imaging|color)|products/(apps/chrome|web|developer/nx/(playwright|chrome|vite|vitest))|tests/(e2e/|products/(apps/chrome|web|developer/nx/(playwright|chrome))))"
        },
        {
            id: "blender-linux",
            name: "Blender · Linux",
            system: "x86_64-linux",
            env: "ci-blender",
            deps: ["pnpm", "uv"],
            batch: false,
            keep: ["python", "blender"],
            writes: ["uv", "plugins"],
            capabilities: {pnpm: true, uv: true, plugins: true, strip_dotnet: true},
            projects: {targets: ["test-host"], require: {host: ["blender"]}},
            watch: "^(\\.config/python|libs/python/blender|products/(apps/blender|developer/nx/blender)|tests/((libs|support)/python/blender|products/(apps/blender|developer/nx/blender)))/|libs/python/blender/(pyproject\\.toml|uv\\.lock)$"
        }
    ];

def windows_lanes:
    [
        {
            id: "rhino-windows",
            name: "Rhino · Windows",
            system: "x86_64-windows",
            keep: ["dotnet"],
            writes: ["pnpm", "nuget", "roslyn", "plugins", "clangsharp"],
            capabilities: {rust: false, dotnet: true, rhino: true},
            projects: {targets: ["test-host"], configuration: "headless", require: {host: ["rhino"]}},
            watch: "^(libs/dotnet/(rhino|geometry|collections|drawing|graphics|runtime|ui)/|products/developer/nx/dotnet/|tests/(libs/dotnet/rhino|support/dotnet/RhinoHost)/|Workspace\\.slnx$|(tests/)?Directory\\.(Build|Packages)\\.|NuGet\\.config$|global\\.json$|\\.github/actions/windows-toolchain/)"
        }
    ];

# --- [OPERATIONS] -----------------------------------------------------------------------

def graph_nodes: .graph.nodes // .nodes;

# --- [PLAN]

def select_lanes($lanes; $changed; $full; $runners):
    [
        $lanes[]
        | . as {$watch, $system}
        | select($full or any($changed[]; test($watch)))
        | . + {
            platform: system_platform($system),
            runner: $runners[$system].runner,
            timeout: $runners[$system].timeout,
            disable_plugins: disable_for(.keep)
        }
        | del(.watch, .keep)
    ];

def plan($changed; $projects; $runners; $ref; $event):
    ($event == "workflow_dispatch" or ($changed | length == 0) or any($changed[]; test(full_pattern))) as $full
    | ($ref == "refs/heads/main" and $event != "pull_request") as $main
    | {
        changed: ($changed | length),
        full: $full,
        check: select_lanes(check_lanes; $changed; $full; $runners),
        windows: select_lanes(windows_lanes; $changed; $full; $runners),
        unreal: (any($projects[]; endswith(".uproject")) and $main and ($full or any($changed[]; test("^(products/.*unreal|libs/cpp/|products/developer/nx/unreal/)|\\.u(project|plugin)$")))),
        unreal_disable_plugins: disable_for(["unreal"])
    };

def plan_outputs($base; $head):
    "base=\($base)",
    "head=\($head)",
    "check=\(.check | tojson)",
    "windows=\(.windows | tojson)",
    "unreal=\(.unreal)",
    "unreal_disable_plugins=\(.unreal_disable_plugins)";

def lane_row:
    "| \(.name) | `\(.runner)` | `\(.env // .id)` | `\((.projects | [.targets[]?, .configuration?] | map(select(. != null)) | join(":")) // "none")` |";

def plan_summary($base; $head):
    "### CI plan",
    "",
    "- Comparison: `\($base)` → `\($head)` (\(.changed) changed files, scope: `\((select(.full) | "full") // "affected")`)",
    "- Unreal: `\((select(.unreal) | "enabled") // "skipped")`",
    "",
    "| Lane | Runner | Env | Targets |",
    "| :--- | :--- | :--- | :--- |",
    ((.check[], .windows[]) | lane_row);

# --- [PROJECTS]

def platform:
    ($ARGS.named.platform | strings | select(length > 0))
    // ($ENV.LANE_PLATFORM | strings | select(length > 0))
    // error("Missing lane platform");

def supported: IN(platform; (.metadata.platforms // [platform])[]);

def qualified($lane):
    (.metadata + {name: [.name], host: [.metadata.host], hosted: [.metadata.host != null]}) as $facts
    | def matches: IN($facts[.key][]?; .value[]);
    (($lane.require // {}) + (($ENV.ENGINE | values | {engines: [.]}) // {})) as $require
    | supported
    and all($lane.reject // {} | to_entries[]; matches | not)
    and all($require | to_entries[]; matches);

def traced($name): $ENV.NX_TRACE | select(length > 0) | "NX_PROFILE=\(.)-\($name).json";

def lane_tasks($targets; $configuration):
    .[] | .name as $name
    | $targets[] as $target
    | .targets[$target] | values
    | select($configuration == null or .configurations[$configuration] != null)
    | {$name, $target, $configuration};

def batches:
    group_by(.name, .configuration)
    | map({project: .[0].name, configuration: .[0].configuration, targets: map(.target) | unique})
    | group_by((IN("check"; .targets[]) | not), .targets, .configuration)[]
    | .[0] as {$targets, $configuration}
    | ["--targets=\($targets | join(","))", "--projects=\(map(.project) | join(","))", ($configuration | strings | "--configuration=\(.)")];

# --- [LANES]

def affected($lane):
    $lane as {$targets, $configuration}
    | ["affected", "--targets=\($targets | join(","))", ($configuration | strings | "--configuration=\(.)"), "--explain=\($ENV.RUNNER_TEMP)/affected.json"]
    | @sh;

def runs($lane; $affected):
    $lane as {$targets, $configuration}
    | .nodes as $nodes
    | INDEX($affected[]; split(":")[:2] | join(":")) as $changed
    | def touched: select($changed["\(.name):\(.target)"]);
    [$nodes[].data | select(.root != "." and qualified($lane))]
    | [([lane_tasks($targets; $configuration) | touched] | batches)]
    | to_entries[] as {key: $n, value: $argv}
    | [traced($n), "NX_FORCE_REUSE_CACHED_GRAPH=true", "nx", "run-many", $argv[]]
    | @sh;

def engines($affected): "engines=\([graph_nodes[$affected[]].data.metadata.engines[]?] | unique | tojson)";

# --- [TELEMETRY]

def lane_summary($affected; $caches; $extra):
    "### \($ENV.LANE_NAME) telemetry",
    "",
    "| Metric | Value |",
    "| :--- | :--- |",
    "| System | `\($ENV.LANE_SYSTEM)` (`\($ENV.RUNNER_ENVIRONMENT)`) |",
    "| Affected tasks | `\($affected | length)` |",
    "| Nx remote cache | `\((select($ENV.NX_REMOTE_STATE == "disabled") | "disabled (fallback)") // (select($ENV.NX_SELF_HOSTED_REMOTE_CACHE_READ_ONLY == "true") | "read-only") // "read-write")` |",
    ($extra | to_entries[] | "| \(.key) | `\(.value)` |"),
    ($caches | to_entries[] | "| Cache `\(.key)` | `\(.value)` |");

# --- [DEPLOYS]

def deploy_disable_plugins: disable_for(["pulumi", "typescript", "vite"]);

def stacks($infra): "projects=\(join(","))", "infra=\(any(. == $infra))", "apps=\(map(select(. != $infra)) | join(","))";

# --- [RELEASES]

def payload($name):
    .artifacts
    | (arrays // error("Missing artifact list"))
    | (select(length == 0) | "status=new")
      // (select(length == 1 and .[0].expired == false and .[0].name == $name) | "status=held")
      // error("Expected one unexpired release payload");

def credentials: [$ENV.CREDENTIALS | fromjson | .[] | select(($ENV[.] // "") == "")] | select(length > 0) | error("Publishing requires \(join(", "))");
