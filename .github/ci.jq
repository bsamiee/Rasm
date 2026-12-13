import "products/developer/nx/cpp/package" as $cpp {search: "./.."};

# --- [OPERATIONS] -----------------------------------------------------------------------

# --- [PROJECTS]

def platform: {macOS: "darwin", Windows: "win32", Linux: "linux"}[$ENV.RUNNER_OS];

# Native generators inherit the platform of their project inputs. Consumers inherit it through the Nx graph.
def generated_platforms:
    .nodes as $nodes
    | (reduce (.dependencies[][] | select($nodes[.target])) as $edge ({}; .[$edge.target] += [$edge.source])) as $users
    | def consumers($name): {next: [$name], seen: {}}
        | until(.next == []; .seen += INDEX(.next[]; .) | .next = [.next[] | $users[.][]?] - (.seen | keys))
        | .seen[];
    reduce ($nodes[].data | .name as $name | .targets.codegen.inputs[]? | objects | .projects | arrays[] | . as $input
        | ($nodes[$input] | .data.metadata.platforms // (select(. == null) | [])) | arrays as $allowed
        | consumers($name) | {name: ., $allowed}) as {$name, $allowed}
        ({}; .[$name] = [(.[$name] // $allowed)[] | select(IN($allowed[]))]);

def qualified($lane):
    (.metadata + {platforms: (.metadata.platforms // [null]), host: [.metadata.host], hosted: [.metadata.host != null]}) as $facts
    | def matches: IN($facts[.key][]?; .value[]);
    ($lane.require + {platforms: [platform, (select($lane.native | not) | null)]} + (($ENV.ENGINE | values | {engines: [.]}) // {})) as $require
    | all($lane.reject // {} | to_entries[]; matches | not) and all($require | to_entries[]; matches);

def family($family): .metadata.lineage | with_entries(select(.value | index($family)));

def family_presets($family): [.graph.nodes[].data.targets.configure | objects | family($family) | keys[]] | unique[];

def traced($name): $ENV.NX_TRACE | select(length > 0) | "NX_PROFILE=\(.)-\($name).json";

def lane_tasks($nodes; $family; $targets; $configuration):
    "\($cpp::cpp[0].name):cmake" as $cmake
    | (reduce (select($family != "") | $nodes[].data.targets.configure | select(.executor == $cmake)) as $configure ({};
        .[$configure.options.tree | tostring] = ($configure | family($family)))) as $trees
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
    | (reduce ($affected[] | split(":")[:2] | join(":")) as $key ({}; .[$key] = true)) as $changed
    | def touched: select($changed["\(.name):\(.target)"]);
    generated_platforms as $platforms
    | [$nodes[].data | .name as $name | .metadata.platforms //= $platforms[$name] | select(.root != "." and qualified($lane))] as $eligible
    | [([($eligible | lane_tasks($nodes; $family; $targets; $configuration)),
            ($runtime[]? as $target | $eligible[] | select(.targets[$target] and (.root | startswith("tests/libs/rust/runtime/"))) | {name, $target})
            | touched] | batches),
        ([$nodes[].data | select(.root == ".") | . as {$name, targets: $declared}
            | $root[]? as $target | select($declared[$target]) | {$name, $target} | touched] | batches)]
    | to_entries[] as {key: $n, value: $argv}
    | [traced($n), "nx", "run-many", $argv[]]
    | @sh;

# Lanes running whole preset families configure each of the family's presets, other lanes their one configuration
def configures:
    (($ENV.CMAKE_FAMILY | strings | select(length > 0)) as $family | family_presets($family)) // ($ENV.CMAKE_CONFIGURATION | strings | select(length > 0))
    | [traced("configure-\(.)"), "nx", "run-many", "--targets=configure", "--configuration=\(.)"]
    | @sh;

def engines($affected): "engines=\([.graph.nodes[$affected[]].data.metadata.engines[]?] | unique | tojson)";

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

def hosted($host): .metadata.host == $host and IN(platform; (.metadata.platforms // [platform])[]);

def host_projects:
    $ENV as {TEST_HOST: $host, CONFIGURATION: $configuration}
    | [.graph.nodes[].data
        | . as {$name, targets: {"test-host": $test}}
        | select(hosted($host) and $test and ($configuration == "" or $test.configurations[$configuration]))
        | $name]
    | select(length > 0) // error("No \($host) host tests on \(platform) for \($configuration | select(length > 0) // "default")")
    | "PROJECTS=\(sort | join(","))";

def host_benchmarks:
    $ENV.TEST_HOST as $host
    | [.graph.nodes[].data | select(hosted($host) and IN("bench:host"; .tags[]?)) | .name]
    | select(length > 0) // error("No \($host) host benchmarks on \(platform)")
    | "PROJECTS=\(sort | join(","))";
