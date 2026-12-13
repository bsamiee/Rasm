import "c-family" as $family {search: "./../.config"};
import "products/developer/nx/cpp/package" as $cpp {search: "./.."};

# --- [CONSTANTS] ------------------------------------------------------------------------

def triggers: {
    all: [
        "^(nx\\.json|\\.gitignore|\\.nxignore|\\.editorconfig|sgconfig\\.yml|flake\\.(nix|lock))$",
        "^\\.config/(hk\\.pkl|c-family\\.json)",
        "^\\.github/(actions/|ci\\.jq$|workflows/ci\\.yml$)",
        "^(libs/typescript/(developer/nx|data/errors|system/process)|products/developer/nx/workspace|tools/(conformance|ast-grep))/"
    ],
    ts_test: ["^(vitest\\.config\\.|tests/support/typescript/)"],
    node_workspace: ["^(pnpm-(lock|workspace)\\.yaml|tsconfig\\.base\\.json)$"],
    java: ["\\.java$", "^\\.config/pmd\\.xml$"],
    c_family: [
        "\\.(\($family::family[0] | join("|")))$",
        "(^|/)[._]clang-format$"
    ],
    cpp: [
        "^(libs/cpp|tests/(libs|support|benchmarks)/cpp)/",
        "\\.cmake(\\.in)?$",
        "(^|/)(CMakeLists\\.txt(\\.in)?|CMakePresets\\.json|vcpkg(-configuration)?\\.json|\\.clang-tidy|\\.clangd|\\.gersemirc)$",
        "^\\.config/cmake/",
        "^products/developer/nx/cpp/"
    ],
    cpp_test: ["^tests/products/developer/nx/cpp/"],
    apple_deployment: ["^\\.config/xcode/xcode\\.xcconfig$"],
    metal_config: ["^\\.config/xcode/metal\\.cfg$"],
    dotnet: [
        "\\.(cs|fs|vb|csproj|fsproj|vbproj|slnx?|props|targets)$",
        "(^|/)(global\\.json|[Nn]u[Gg]et\\.[Cc]onfig|manifest\\.yml|packages\\.lock\\.json)$",
        "^\\.config/((patches/)?ClangSharp|licenses/)",
        "^(products|tests/products)/developer/nx/dotnet/"
    ],
    dotnet_native: ["^libs/cpp/(graphics/shading|rhino)/", "^\\.config/cmake/"],
    dotnet_apple: [
        "^libs/cpp/(data/handles|graphics/(denoising|imaging))/",
        "^tests/support/cpp/background/",
        "^(CMakeLists\\.txt|CMakePresets\\.json|vcpkg(-configuration)?\\.json)$"
    ],
    rust: [
        "\\.rs$",
        "(^|/)(Cargo\\.(toml|lock)|rust-toolchain\\.toml)$",
        "^\\.cargo/",
        "^\\.config/(clippy|deny|nextest)",
        "^((products|tests/products)/developer/nx/rust|tools/dylint)/"
    ],
    rust_fixtures: ["^tests/products/ai/derang/fixtures/"],
    python: [
        "\\.pyi?$",
        "(^|/)(pyproject\\.toml|uv\\.(lock|toml)|\\.python-versions?|blender_manifest\\.toml|py\\.typed)$",
        "^((libs|tests/support)/python|products/cli)/.*/LICENSE([.]|$)",
        "^\\.config/python/",
        "^((products|tests/products)/developer/nx/(python|blender)|tools/refurb)/"
    ],
    ts: [
        "\\.([cm]?[jt]s|css|html|svg)$",
        "(^|/)(package\\.json|pnpm-(lock|workspace)\\.yaml|tsconfig.*\\.json|\\.oxfmtrc\\.json)$",
        "^\\.config/(knip|jscpd|oxlint|stylelint)",
        "^libs/typescript/typography/harfbuzz/",
        "^(infra|plugins|(products|tests/products)/developer/nx/(typescript|vite|vitest|playwright|chrome|uxp|claude-code|docker|pulumi|blender|unreal|workspace|graph))/",
        "^products/developer/nx/[^/]+/(executors|generators)(\\.json|/)"
    ],
    browser: [
        "playwright\\.config\\.",
        "\\.media\\.ts$",
        "^(tests/(e2e|products/apps/chrome|libs/typescript/web|products/web)|products/(web|apps/chrome|developer/nx/(playwright|chrome|vite|vitest))|libs/typescript/(data/errors|web|graphics|typography|developer/vite))/"
    ],
    apple: [
        "\\.(swift|modulemap|apinotes|metal)$",
        "^libs/cpp/graphics/(imaging|shading|vector)/",
        "(^|/)(Package\\.resolved|Info\\.plist|metal\\.rsp|\\.clang-tidy)$",
        "\\.(xcodeproj|xcworkspace|xcconfig|xctestplan|xcscheme|entitlements|icon|xcassets)(/|$)",
        "^\\.config/(xcode/|swift(lint\\.yml|-format\\.json)$)",
        "^((products|tests/products)/developer/nx/swift|(libs|tests/libs)/swift|libs/typescript/(macos|ai|adobe|developer/vite|observability|network/rpc|data/(errors|search)|typography)|tests/libs/typescript/(macos|adobe)|products/(macos|apps/adobe))/"
    ],
    unreal: ["\\.(uproject|uplugin)$", "^products/developer/nx/unreal/"]
} | map_values(join("|"));

def selectors:
    ({
        ts: ["ts"], python: ["python"], rust: ["rust"], browser: ["browser"],
        dotnet: ["dotnet", "dotnet_native", "apple_deployment"],
        dotnet_apple: ["dotnet", "dotnet_native", "dotnet_apple", "apple_deployment", "metal_config"],
        cpp_linux: ["cpp", "cpp_test", "c_family"],
        cpp_llvm: ["cpp", "cpp_test", "apple_deployment"],
        cpp_xcode: ["cpp", "cpp_test", "cpp_metal", "apple_deployment", "metal_config"],
        apple: ["apple", "metal_tests"],
        rust_darwin: ["dotnet", "rust", "rust_fixtures"]
    } | map_values(. + ["ts_test", "node_workspace"]))
    + {lint: ["lint"], java: ["java"], unreal: ["cpp", "unreal", "node_workspace"]};

def rows: [
    {name: "Lint", slug: "lint", when: "lint", runner: "ubuntu-26.04", env: "ci-lint", timeout: 10, deps: ["ast-grep"], hk: ["ast-grep", "check-symlinks", "editorconfig-checker", "file-names", "lib-folders", "typescript-paths", "hk", "jactionlint", "jactionlint-config", "oxfmt", "pkl-format", "ryl", "shellcheck", "shfmt", "tombi", "tombi-format"]},
    {name: "Java · Linux", slug: "java", when: "java", runner: "ubuntu-26.04", env: "ci-java", timeout: 10, deps: [], hk: ["javac", "pmd", "google-java-format"]},
    {name: "TypeScript · Linux", slug: "typescript", when: "ts", runner: "ubuntu-26.04", env: "ci-ts", timeout: 30, deps: ["pnpm"], group: "ts", targets: "build,check,test", root_targets: "check--typescript,check--jscpd", checks: true, hk: ["stylelint", "stylelint-config"]},
    {name: "Python · Linux", slug: "python", when: "python", runner: "ubuntu-26.04", env: "ci-python", timeout: 30, deps: ["pnpm", "uv"], group: "python", targets: "check,test,build,pack", root_targets: "check--python", hk: ["ruff", "ruff-format", "ty-scripts", "vulture"]},
    {name: ".NET · Linux", slug: "dotnet-linux", when: "dotnet", runner: "ubuntu-26.04", env: "ci-dotnet", timeout: 30, deps: ["pnpm", "msbuild-analyzer"], group: "dotnet-linux", targets: "check,test,build", root_targets: "check--dotnet", dotnet: true, hk: ["dotnet-format", "dotnet-file-apps", "dotnet-file-app-style"]},
    {name: "C++ · Linux", slug: "cpp-linux", when: "cpp_linux", runner: "ubuntu-26.04", env: "ci-cpp", timeout: 30, deps: ["pnpm", "vcpkg"], group: "cpp-linux", targets: "check,test,build", root_targets: "check--cpp", cmake: "llvm", presets: true, hk: ["clang-format", "clang-tidy-config", "cmake-presets", "gersemi", "vcpkg"]},
    {name: "Rust check · Linux", slug: "rust-check", when: "rust", runner: "ubuntu-26.04", env: "ci-rust", timeout: 20, deps: ["pnpm"], group: "rust-linux", targets: "check", root_targets: "check--rust", hk: ["rustfmt"]},
    {name: "Rust test · Linux", slug: "rust-test", when: "rust", runner: "ubuntu-26.04", env: "ci-rust", timeout: 30, deps: ["pnpm"], group: "rust-linux", targets: "test,build"},
    {name: "Rust · Windows", slug: "rust-windows", when: "rust", runner: "windows-2025", env: "ci-rust", timeout: 20, group: "rust-win32", targets: "check", config: "clippy", runtime: "test"},
    {name: "Rust · macOS", slug: "rust-macos", when: "rust_darwin", runner: "xcode-27", env: "ci-derang", timeout: 30, deps: ["pnpm", "msbuild-analyzer", "python"], group: "rust-darwin", targets: "check,test,build", dotnet: true},
    {name: "Browser · Linux", slug: "browser", when: "browser", runner: "ubuntu-26.04", env: "ci-browser", timeout: 30, deps: ["playwright"], group: "browser", targets: "check,test,build,pack", batch: "false"},
    {name: "Swift · macOS", slug: "swift", when: "apple", runner: "xcode-27", env: "ci-apple", timeout: 30, deps: ["nx-swift"], group: "apple", targets: "check,test,build", metal: true, checks: true, hk: ["swiftlint", "swift-format", "plutil", "xcprojformatter"]},
    {name: ".NET · macOS", slug: "dotnet-macos", when: "dotnet_apple", runner: "xcode-27", env: "ci-dotnet", timeout: 30, deps: ["pnpm", "msbuild-analyzer", "vcpkg"], group: "dotnet-darwin", targets: "check,test,build,pack", dotnet: true, cmake: "xcode", metal: true, checks: true},
    {name: "C++ LLVM · macOS", slug: "cpp-llvm", when: "cpp_llvm", runner: "xcode-27", env: "ci-cpp", timeout: 30, deps: ["pnpm", "vcpkg"], group: "cpp-darwin", targets: "check,test,build", cmake: "llvm", presets: true},
    {name: "C++ Xcode · macOS", slug: "cpp-xcode", when: "cpp_xcode", runner: "xcode-27", env: "ci-cpp", timeout: 45, deps: ["pnpm", "vcpkg"], group: "cpp-darwin", targets: "check,test,build", cmake: "xcode", metal: true, presets: true},
    {name: ".NET SDK · Windows", slug: "dotnet-windows", when: "dotnet", runner: "windows-2025", env: "ci-dotnet", timeout: 30, group: "dotnet-win32", targets: "check,build", dotnet: true}
];

# --- [OPERATIONS] -----------------------------------------------------------------------

# --- [PLAN]

def plan($base; $files; $descriptors; $shaders):
    triggers as $paths
    | ((select($base != "" and all($files[]; test($paths.all) | not))
        | INDEX(($shaders[], $files[]) | select(test("^tests/.*\\.metal$")) | .[:rindex("/") + 1]; .) as $probe_dirs
        | (reduce $files[] as $file ({probes: [], other: []};
            (($file | select(startswith("tests/") and any(indices("/")[]; $probe_dirs[$file[:. + 1]])) | "probes") // "other") as $kind
            | (.[$kind] | .[length]) = $file)) as {$probes, $other}
        | {cpp: $other} as $scoped
        | ($paths | del(.all)
            | with_entries(. as {$key, $value} | select(any(($scoped[$key] // $files)[]; test($value))))) as $matched
        | ([$matched[], "(^|/)(README|CHANGELOG|LICENSE)([.]|$)|^docs/"] | join("|")) as $covered
        | select(all($other[]; test($covered)))
        | $matched + {lint: ($files != []), metal_tests: ($probes != []), cpp_metal: any($probes[]; test($paths.cpp))}) // null) as $active
    | ($active == null) as $full
    | first(($active | objects | has("apple_deployment")), any($files[]; test($paths.apple_deployment))) as $apple_deployment
    | selectors as $selectors
    | def scheduled($lane): $full or any($selectors[$lane][]; $active[.]);
    {
        $full,
        matrix: [rows[] | select(scheduled(.when))
            | select(.when == "cpp_linux" and (($full or $active.cpp or $active.cpp_test) | not))
                |= (del(.group, .deps, .targets, .root_targets, .cmake, .presets) | .hk = ["clang-format"])
            | (select(.group == "cpp-darwin" and $apple_deployment) | .full) = true
            | del(.when)
            | .selection = ([(.targets, .root_targets, .runtime) | strings] | join(","))],
        engines: ([select(scheduled("unreal")) | $descriptors[] | select(.Installed != true)
            | (.EngineAssociation, .EngineVersion) | strings
            | capture("^\\s*(?:UE_)?(?<version>[0-9]+[.][0-9]+)").version] | unique)
    };

def plan_outputs:
    to_entries[] | "\(.key)=\(.value | tojson)";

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

def members($group; $engine; $targets; $affected; $family; $configuration):
    lane($group; $engine) as $lane
    | .graph.nodes as $nodes
    | INDEX($affected[]?; split(":")[:2] | join(":")) as $changed
    | def affected: select($affected == null or $changed["\(.name):\(.target)"]);
    [$nodes[].data | select(.root != "." and qualified($lane))] as $eligible
    | ([$eligible | lane_tasks($nodes; $family; $targets.lane; $configuration)]
        | select(length > 0) // error("No \($group) projects declare a selected target: \($targets.lane | join(", "))")) as $tasks
    | ([$targets.runtime[] as $target
        | ([$eligible[] | select(.targets[$target] and (.root | startswith("tests/libs/rust/runtime/"))) | {name, $target}]
            | select(length > 0) // error("No Windows Rust runtime projects declare \($target)"))[]]) as $runtime
    | ((select($family != "") | $targets.lane - ["check", ($tasks[] | select(.configuration) | .target)]) // []) as $missing
    | select($missing == []) // error("Missing \($group) CMake \($missing | join(", ")) for \($family)")
    | {
        tasks: [$tasks[], $runtime[] | affected] | batches,
        root: [$nodes[].data | select(.root == ".") | . as {$name, targets: $declared}
            | $targets.root[] as $target | select($declared[$target]) | {$name, $target} | affected] | batches
    }
    | plan_outputs;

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
