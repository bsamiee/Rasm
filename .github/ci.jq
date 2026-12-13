import "products/developer/nx/cpp/package" as $cpp {search: "./.."};

# --- [OPERATIONS] -----------------------------------------------------------------------

# --- [PROJECTS]

def lane($group; $engine):
    ({
        ts: {
            require: {technologies: ["typescript", "vite", "vitest", "chrome", "uxp", "pulumi", "docker", "cloudflare", "npm"], platforms: [null, "linux"], host: [null, "adobe"]},
            reject: {technologies: ["rust", "python", "blender", "dotnet", "cpp", "unreal", "playwright", "webdriverio", "webdriver"], root: ["dotnet", "cpp", "python", "rust"]}
        },
        python: {require: {technologies: ["python", "blender"], platforms: [null, "linux"]}, accept: {root: ["python"]}},
        browser: {require: {technologies: ["playwright", "webdriverio", "webdriver"]}, accept: {host: ["browser"]}},
        apple: {require: {technologies: ["swift", "xcode", "typescript", "vite", "vitest"], platforms: ["darwin"], host: [null]}},
        unreal: {require: {technologies: ["unreal"], engines: [$engine]}}
    }[$group] // (
        ($group / "-") as [$technology, $platform]
        | {
            require: {technologies: [$technology], platforms: [$platform, (select($platform == "linux" or $technology == "cpp" or $group == "rust-win32") | null)],
                host: [(select($technology == "dotnet" and $platform != "win32") | null)]},
            reject: {host: [(select($group == "dotnet-win32") | "metal")]},
            accept: {root: [(select($platform == "linux") | $technology)]}
        }
    ))
    | (.accept.root[]?, .reject.root[]?) |= "tests/products/developer/nx/" + .
    | map_values([to_entries[] | select(.value != [])]);

def qualified($lane):
    (.metadata + {root: [.root], platforms: (.metadata.platforms // [null]), host: [.metadata.host]}) as $facts
    | def matches: IN($facts[.key][]?; .value[]);
    all($lane.reject[]?; matches | not) and (any($lane.accept[]?; matches) or all($lane.require[]; matches));

def lane_tasks($nodes; $family; $targets; $configuration):
    "\($cpp::cpp[0].name):cmake" as $cmake
    | (reduce (select($family != "") | $nodes[].data.targets.configure | select(.executor == $cmake)) as $configure ({};
        .[$configure.options.tree | tostring] = ($configure | INDEX(.configurations[$family].presets[]?; .configure)))) as $trees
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
    | group_by((IN("check"; .targets[]) | not), .targets, .configuration)
    | map(.[0] as {$targets, $configuration}
        | ["--targets=\($targets | join(","))", "--projects=\(map(.project) | join(","))",
            ($configuration | strings | "--configuration=\(.)")]);

def members($projects; $engine; $affected; $family):
    $projects as {$group, $targets, $root, $runtime, $configuration}
    | lane($group; $engine) as $lane
    | .graph.nodes as $nodes
    | INDEX($affected[]; split(":")[:2] | join(":")) as $changed
    | def affected: select($changed["\(.name):\(.target)"]);
    [$nodes[].data | select(.root != "." and qualified($lane))] as $eligible
    | {
        tasks: [($eligible | lane_tasks($nodes; $family; $targets; $configuration)),
            ($runtime[]? as $target | $eligible[] | select(.targets[$target] and (.root | startswith("tests/libs/rust/runtime/"))) | {name, $target})
            | affected] | batches,
        root: [$nodes[].data | select(.root == ".") | . as {$name, targets: $declared}
            | $root[]? as $target | select($declared[$target]) | {$name, $target} | affected] | batches
    }
    | to_entries[] | "\(.key)=\(.value | tojson)";

def host_projects:
    $ENV as {RUNNER_OS: $runner, TEST_HOST: $host, CONFIGURATION: $configuration}
    | {macOS: "darwin", Windows: "win32", Linux: "linux"}[$runner] as $platform
    | [.graph.nodes[].data
        | . as {$name, $metadata, targets: {"test-host": $test}}
        | select($metadata.host == $host and $test and IN($platform; ($metadata.platforms // [$platform])[]))
        | select($configuration == "" or $test.configurations[$configuration])
        | $name]
    | select(length > 0) // error("No \($host) host tests on \($platform) for \($configuration | select(length > 0) // "default")")
    | "PROJECTS=\(sort | join(","))";
