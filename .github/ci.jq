import "products/developer/nx/cpp/package" as $cpp {search: "./.."};

# --- [CONSTANTS] ------------------------------------------------------------------------

def all_plugins:
    ["python", "blender", "swift", "rust", "cpp", "dotnet", "chrome", "claude-code", "unreal", "uxp", "pulumi", "typescript", "vite", "vitest", "playwright", "docker"];

def full_pattern:
    "^(flake\\.(nix|lock)|nx\\.json|package\\.json|pnpm-(lock\\.yaml|workspace\\.yaml)|\\.config/hk\\.pkl|\\.github/|libs/typescript/developer/nx/|products/developer/nx/workspace/|tools/conformance/)";

def watch_rust:
    "^(libs/rust/|products/(ai|developer/(dylint|nx/rust))/|tests/((libs|support|benchmarks)/rust|products/(ai|developer/(dylint|nx/rust)))/|Cargo\\.(toml|lock)$|rust-toolchain\\.toml$|\\.cargo/|\\.config/(clippy|dylint|nextest|rustfmt))";

def watch_dotnet:
    "^(libs/dotnet/|products/(apps/rhino|developer/(nx/dotnet|rhino|roslyn))/|tests/((libs|support|benchmarks)/dotnet|e2e/rhino|products/(apps/rhino|developer/(nx/dotnet|rhino|roslyn)|ai/derang/fixtures/dotnet))/|Workspace\\.slnx$|(tests/)?Directory\\.(Build|Packages)\\.|NuGet\\.config$|global\\.json$|\\.config/dotnet/|\\.editorconfig$|plugins/.*/scripts/.*\\.cs$)";

def watch_cpp:
    "^(libs/cpp/|products/developer/nx/cpp/|tests/((libs|support|benchmarks)/cpp|products/developer/nx/cpp)/|CMakeLists\\.txt(\\.in)?$|CMakePresets\\.json$|vcpkg|\\.config/cmake/|\\.clang-|\\.gersemirc$)|\\.cmake(\\.in)?$";

def check_lanes($projects):
    [
        {name: "Lint", env: "ci-lint", deps: ["ast-grep", "pnpm"], hk: "lint", keep: ["typescript"], projects: {targets: [], root: ["check--jscpd"]}, watch: "."},
        {name: "Java · Linux", env: "ci-java", hk: "java", watch: "(\\.java$|^\\.config/(java/|pmd\\.xml$)|ghidra)"},
        {
            name: "TypeScript · Linux",
            env: "ci-ts",
            deps: ["pnpm", "ast-grep"],
            checks: true,
            drop: ["swift", "unreal"],
            projects: {
                targets: ["build", "check", "test"],
                root: ["check--tsc", "check--knip", "check--oxlint", "check--conformance"],
                require: {technologies: ["typescript", "vite", "vitest", "chrome", "uxp", "pulumi", "docker", "cloudflare", "npm"]},
                reject: {
                    technologies: ["rust", "python", "blender", "dotnet", "cpp", "unreal", "playwright", "webdriverio", "webdriver"],
                    name: ["@rasm/test-nx-cpp", "@rasm/test-nx-dotnet", "@rasm/test-nx-rust", "@rasm/test-nx-python", "@rasm/test-nx-blender"]
                }
            },
            watch: "^(libs/typescript/|products/(apps/(adobe|chrome)|cli|developer/(nx|oxlint|stylelint)|web)/|tests/(libs/typescript|products/(apps/(adobe|chrome)|cli|developer|web)|support/typescript|tools|benchmarks/(typescript|shell))/|infra/|plugins/|tools/|tsconfig|oxlint|\\.config/(knip|stylelint|jscpd|pnpm))"
        },
        {
            name: "Python · Linux",
            env: "ci-python",
            deps: ["pnpm", "uv"],
            hk: "python",
            keep: ["python", "blender", "typescript", "vitest"],
            projects: {targets: ["check", "test", "build", "pack"], root: ["check--python"], require: {technologies: ["python", "blender"]}, extra: ["@rasm/test-nx-python", "@rasm/test-nx-blender"]},
            watch: "^(\\.config/python|libs/python|products/(apps/blender|developer/(nx/(python|blender)|refurb))|tests/((libs|support|benchmarks)/python|products/(apps/blender|developer/nx/(python|blender))))/|(^|/)(pyproject\\.toml|uv\\.(lock|toml)|ty\\.toml|\\.python-versions?|py\\.typed)$|\\.py(i|\\.lock)?$"
        },
        {
            name: ".NET · Linux",
            env: "ci-dotnet",
            deps: ["pnpm"],
            hk: "dotnet",
            dotnet: true,
            keep: ["dotnet", "typescript", "vitest"],
            projects: {targets: ["check", "test", "build"], root: ["check--dotnet"], require: {technologies: ["dotnet"]}, extra: ["@rasm/test-nx-dotnet"]},
            watch: watch_dotnet
        },
        {
            name: "C++ · Linux",
            env: "ci-cpp",
            deps: ["pnpm", "vcpkg"],
            hk: "cpp",
            cmake: "llvm",
            presets: true,
            keep: ["cpp", "typescript", "vitest"],
            projects: {targets: ["check", "test", "build"], root: ["check--cpp"], require: {technologies: ["cpp"]}, extra: ["@rasm/test-nx-cpp"]},
            watch: "\(watch_cpp)|\\.(c|cc|cpp|cppm|cxx|h|hh|hpp|hxx|inl|ipp|ixx|m|mm|metal|tpp)$"
        },
        {name: "Rust check · Linux", env: "ci-rust", deps: ["pnpm"], hk: "rust", cargo: "read", dylint: true, keep: ["rust"], projects: {targets: ["check"], root: ["check--rust"], require: {technologies: ["rust"]}}, watch: watch_rust},
        {name: "Rust test · Linux", env: "ci-rust", deps: ["pnpm"], cargo: "write", keep: ["rust", "typescript", "vitest"], projects: {targets: ["test", "build"], require: {technologies: ["rust"]}, extra: ["@rasm/test-nx-rust"]}, watch: watch_rust},
        {
            name: "Rust · macOS",
            system: "aarch64-darwin",
            env: "ci-derang",
            deps: ["pnpm"],
            dotnet: true,
            cargo: "write",
            keep: ["rust"],
            projects: {targets: ["check", "test", "build"], require: {technologies: ["rust"]}, native: true},
            watch: "^(libs/rust/|products/ai/|tests/((libs|support|benchmarks)/rust|products/ai)/|Cargo\\.(toml|lock)$|rust-toolchain\\.toml$|\\.cargo/)"
        },
        {
            name: "Browser · Linux",
            env: "ci-browser",
            deps: ["playwright"],
            batch: false,
            keep: ["chrome", "typescript", "vite", "vitest", "playwright", "docker"],
            projects: {targets: ["check", "test", "build", "pack"], require: {technologies: ["playwright", "webdriverio", "webdriver"]}},
            watch: "^(libs/typescript/(web|graphics|typography|documents|imaging|color)|products/(apps/chrome|web|developer/nx/(playwright|chrome|vite|vitest))|tests/(e2e/|products/(apps/chrome|web|developer/nx/(playwright|chrome))))"
        },
        {
            name: "Apple · macOS",
            system: "aarch64-darwin",
            env: "ci-apple",
            deps: ["pnpm"],
            hk: "swift",
            keep: ["swift", "cpp", "typescript", "vite", "vitest"],
            projects: {targets: ["check", "test", "build"], require: {technologies: ["swift", "xcode", "typescript", "vite", "vitest"], hosted: [false]}, native: true},
            roots: [$projects[] | select(endswith(".xcproj")) | split("/")[:-2] | join("/") + "/"],
            watch: "^((tests/)?(libs/(swift|cpp/graphics|typescript/(macos|ai))|products/developer/nx/swift)/|plugins/.*/templates/.*\\.m$|\\.clang-tidy$|tests/(support/cpp/metal|benchmarks/typescript/libraries/(ai|macos))/|\\.config/(xcode/|cmake/digest\\.cmake$|metal\\.cfg$|swiftlint\\.yml$|swift-format\\.json$))|(^|/)Package\\.resolved$|\\.(swift|metal|xcproj|xcscheme|xctestplan|xcconfig|xcworkspacedata|xcstrings|entitlements|plist)$"
        },
        {
            name: ".NET · macOS",
            system: "aarch64-darwin",
            env: "ci-dotnet",
            deps: ["pnpm", "vcpkg"],
            dotnet: true,
            cmake: "xcode",
            keep: ["cpp", "dotnet"],
            projects: {targets: ["check", "test", "build", "pack"], require: {technologies: ["dotnet"], hosted: [false]}, native: true},
            watch: "\(watch_dotnet)|^(libs/cpp/|CMakeLists\\.txt(\\.in)?$|CMakePresets\\.json$|vcpkg|\\.config/(cmake|xcode)/)|\\.cmake(\\.in)?$"
        },
        {
            name: "C++ Xcode · macOS",
            system: "aarch64-darwin",
            env: "ci-cpp",
            deps: ["pnpm", "vcpkg"],
            cmake: "xcode",
            presets: true,
            keep: ["cpp"],
            projects: {targets: ["check", "test", "build"], require: {technologies: ["cpp"]}},
            watch: "\(watch_cpp)|^\\.config/xcode/"
        }
    ];

def windows_lanes:
    [
        {
            name: "Rust · Windows",
            env: "ci-rust",
            cargo: "write",
            keep: ["rust"],
            projects: {targets: ["check"], configuration: "clippy", runtime: ["test"], require: {technologies: ["rust"]}},
            watch: "\(watch_rust)|^\\.github/actions/windows-toolchain/"
        },
        {
            name: ".NET SDK · Windows",
            env: "ci-dotnet",
            dotnet: true,
            keep: ["dotnet"],
            projects: {targets: ["check", "build"], require: {technologies: ["dotnet"]}, native: true},
            watch: "\(watch_dotnet)|^\\.github/actions/windows-toolchain/"
        }
    ];

# --- [OPERATIONS] -----------------------------------------------------------------------

def reach(next): [[], unique] | until(last == []; [add, ([last[] | next] | unique) - add]) | first;

def graph_nodes: .graph.nodes // .nodes;

# --- [PLAN]

def select_lanes($lanes; $changed; $full):
    [
        $lanes[]
        | . as {$watch, $roots}
        | select($full or any($changed[];
            . as $file | test($watch) or (endswith(".md") | not) and any($roots[]?; . as $dir | $file | startswith($dir))
        ))
        | (select(.keep or .drop) |= . + {disable_plugins: ((.drop // (all_plugins - .keep)) | join(","))})
        | del(.watch, .roots, .keep, .drop)
    ];

def plan($changed; $projects; $runners; $ref; $event):
    ($event == "workflow_dispatch" or ($changed | length == 0) or any($changed[]; test(full_pattern))) as $full
    | ($ref == "refs/heads/main" and $event != "pull_request") as $main
    | {
        changed: ($changed | length),
        full: $full,
        check: select_lanes(check_lanes($projects); $changed; $full) | map(({system: "x86_64-linux"} + .) | . + {
            runner: ((select(.env == "ci-apple" and $main) | "metal") // $runners[.system].runner),
            timeout: $runners[.system].timeout
        }),
        windows: select_lanes(windows_lanes; $changed; $full),
        unreal: (any($projects[]; endswith(".uproject")) and $main and ($full or any($changed[]; test("^(products/.*unreal|libs/cpp/|products/developer/nx/unreal/)|\\.u(project|plugin)$"))))
    };

def plan_outputs($base; $head):
    "base=\($base)", "head=\($head)", "check=\(.check | tojson)", "windows=\(.windows | tojson)", "unreal=\(.unreal)";

def lane_row($runner):
    "| \(.name) | `\($runner)` | `\(.env)` | `\((.projects | [.targets[]?, .root[]?, .runtime[]?] | select(length > 0) | join(", ")) // "hk")` |";

def plan_summary($base; $head):
    "### CI plan",
    "",
    "- Comparison: `\($base)` → `\($head)` (\(.changed) changed files, scope: `\((select(.full) | "full") // "affected")`)",
    "- Unreal: `\((select(.unreal) | "enabled") // "skipped")`",
    "",
    "| Lane | Runner | Env | Targets |",
    "| :--- | :--- | :--- | :--- |",
    (.check[] | lane_row(.runner)),
    (.windows[] | lane_row("windows-2025"));

# --- [PROJECTS]

def platform:
    ($ARGS.named.platform | strings | select(length > 0)) // {Linux: "linux", macOS: "darwin", Windows: "win32"}[$ENV.RUNNER_OS] // error("Missing Node platform");

def supported: IN(platform; (.metadata.platforms // [platform])[]);

# Follow dependencies back from targets that hash the selected SDK.
def sdk_consumers:
    .nodes as $nodes
    | (reduce (.dependencies[][] | select($nodes[.target])) as $e ({}; (.[$e.target] | .[length]) = $e.source)) as $users
    | [$nodes[].data | select(any(.targets[]?.inputs[]?; . == "xcode")) | .name]
    | INDEX(reach($users[.][]?)[]; .);

def qualified($lane; $sdk):
    (.metadata + {name: [.name], host: [.metadata.host], hosted: [.metadata.host != null]}) as $facts
    | def matches: IN($facts[.key][]?; .value[]);
    (($lane.require // {}) + (($ENV.ENGINE | values | {engines: [.]}) // {})) as $require
    | supported
    and (
        IN(.name; ($lane.extra // [])[])
        or (($sdk[.name] == null or ($ENV.XCODE_SDK_BUILD | length > 0))
            and (($lane.native | not) or .metadata.platforms != null or $sdk[.name] != null)
            and all($lane.reject // {} | to_entries[]; matches | not)
            and all($require | to_entries[]; matches))
    );

def family_presets($family):
    (.configurePresets | INDEX(.name)) as $by_name
    | [
        .configurePresets[]
        | select(.hidden // false | not)
        | ([.name] | reach($by_name[.].inherits | strings, (arrays | .[]))) as $lineage
        | select(IN($family; $lineage[]) and (IN("tidy-fix"; $lineage[]) | not))
        | .name
    ]
    | unique;

def traced($name): $ENV.NX_TRACE | select(length > 0) | "NX_PROFILE=\(.)-\($name).json";

def lane_tasks($nodes; $family; $targets; $configuration):
    "\($cpp::cpp[0].name):cmake" as $cmake
    | (reduce (select($family != "") | $nodes[].data.targets.configure | select(.executor == $cmake)) as $c ({};
        .[$c.options.tree | tostring] = ($c.metadata.lineage | with_entries(select(.value | index($family)))))) as $trees
    | .[] | .name as $name
    | $targets[] as $target | .targets[$target] | values
    | (select(.executor != $cmake) | {$name, $target, $configuration}),
      (select(.executor == $cmake and $family != "") | $trees[.options.tree] as $enabled
        | .configurations | objects | to_entries[]
        | select((.value.presets | length > 0) and all(.value.presets[]; $enabled[.configure]))
        | {$name, $target, configuration: .key});

def batches:
    group_by(.name, .configuration)
    | map({project: .[0].name, configuration: .[0].configuration, targets: map(.target) | unique})
    | group_by((IN("check"; .targets[]) | not), .targets, .configuration)[]
    | .[0] as {$targets, $configuration}
    | ["--targets=\($targets | join(","))", "--projects=\(map(.project) | join(","))", ($configuration | strings | "--configuration=\(.)")];

# --- [LANES]

def affected($lane):
    $lane as {$targets, $root, $runtime, $configuration}
    | ["affected", "--targets=\([$targets[], $root[]?, $runtime[]?] | join(","))", ($configuration | strings | "--configuration=\(.)"), "--explain=\($ENV.RUNNER_TEMP)/affected.json"]
    | @sh;

# Reads the project graph file Nx writes beside its workspace data
def runs($lane; $affected; $family):
    $lane as {$targets, $root, $runtime, $configuration}
    | .nodes as $nodes
    | INDEX($affected[]; split(":")[:2] | join(":")) as $changed
    | def touched: select($changed["\(.name):\(.target)"]);
    sdk_consumers as $sdk
    | [$nodes[].data | select(.root != "." and qualified($lane; $sdk))] as $eligible
    | [
        ([($eligible | lane_tasks($nodes; $family; $targets; $configuration)),
            ($runtime[]? as $target | $eligible[] | select(.targets[$target] and (.root | startswith("tests/libs/rust/runtime/"))) | {name, $target})
            | touched] | batches),
        ([$nodes[].data | select(.root == ".") | . as {$name, targets: $declared} | $root[]? as $target | select($declared[$target]) | {$name, $target} | touched] | batches)
    ]
    | to_entries[] as {key: $n, value: $argv}
    | [traced($n), "NX_FORCE_REUSE_CACHED_GRAPH=true", "nx", "run-many", $argv[]]
    | @sh;

# Reads CMakePresets.json directly to list presets belonging to the lane's family or single configuration
def configures:
    [(($ENV.CMAKE_FAMILY | strings | select(length > 0)) as $family | family_presets($family)[])
      // ($ENV.CMAKE_CONFIGURATION | strings | select(length > 0))][]
    | [traced("configure-\(.)"), "NX_FORCE_REUSE_CACHED_GRAPH=true", "nx", "run-many", "--targets=configure", "--configuration=\(.)"]
    | @sh;

def engines($affected): "engines=\([graph_nodes[$affected[]].data.metadata.engines[]?] | unique | tojson)";

# --- [TELEMETRY]

def lane_summary($affected; $caches; $sccache):
    "### \($ENV.LANE_NAME) telemetry",
    "",
    "| Metric | Value |",
    "| :--- | :--- |",
    "| Runner | `\($ENV.RUNNER_OS)/\($ENV.RUNNER_ARCH)` (`\($ENV.RUNNER_ENVIRONMENT)`) |",
    "| Affected tasks | `\($affected | length)` |",
    "| Nx remote cache | `\((select($ENV.NX_REMOTE_STATE == "disabled") | "disabled (fallback)") // (select($ENV.NX_SELF_HOSTED_REMOTE_CACHE_READ_ONLY == "true") | "read-only") // "read-write")` |",
    ($caches | to_entries[] | "| Cache `\(.key)` | `\(.value)` |"),
    (select($sccache != null) | "| sccache | `hits=\([$sccache.stats.cache_hits.counts[]?] | add // 0), misses=\([$sccache.stats.cache_misses.counts[]?] | add // 0), requests=\($sccache.stats.compile_requests // 0)` |");

# --- [DEPLOYS]

def stacks($infra): "projects=\(join(","))", "infra=\(any(. == $infra))", "apps=\(map(select(. != $infra)) | join(","))";

# --- [RELEASES]

def payload($name):
    .artifacts
    | (arrays // error("Missing artifact list"))
    | (select(length == 0) | "status=new")
      // (select(length == 1 and .[0].expired == false and .[0].name == $name) | "status=held")
      // error("Expected one unexpired release payload");

def credentials: [$ENV.CREDENTIALS | fromjson | .[] | select(($ENV[.] // "") == "")] | select(length > 0) | error("Publishing requires \(join(", "))");

# --- [HOSTS]

def host_select($kind; pred):
    $ENV.TEST_HOST as $host
    | [graph_nodes[].data | select(.metadata.host == $host and supported and pred) | .name]
    | select(length > 0) // error("No \($host) \($kind) on \(platform)")
    | sort | join(",");

def host_projects:
    $ENV.CONFIGURATION as $c
    | host_select("host tests for \($c | select(length > 0) // "default")"; .targets["test-host"] as $t | $t and ($c == "" or $t.configurations[$c]));

def host_benchmarks:
    host_select("host benchmarks"; IN("bench:host"; .tags[]?));
