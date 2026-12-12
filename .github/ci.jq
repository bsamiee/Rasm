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
    cpp: [
        "\\.(\($family::family[0] | join("|"))|cmake|modulemap|apinotes)$",
        "(^|/)(CMakeLists\\.txt|CMakePresets\\.json|vcpkg(-configuration)?\\.json|\\.clang-(tidy|format)|\\.clangd)$",
        "^\\.config/cmake/",
        "^products/developer/nx/cpp/"
    ],
    cpp_test: ["^tests/products/developer/nx/cpp/"],
    dotnet: [
        "\\.(cs|fs|vb|csproj|fsproj|vbproj|slnx?|props|targets)$",
        "(^|/)(global\\.json|[Nn]u[Gg]et\\.[Cc]onfig|manifest\\.yml|packages\\.lock\\.json)$",
        "^\\.config/((patches/)?ClangSharp|licenses/|xcode/(metal\\.cfg|xcode\\.xcconfig)$)",
        "^(products|tests/products)/developer/nx/dotnet/"
    ],
    rust: [
        "\\.rs$",
        "(^|/)(Cargo\\.(toml|lock)|rust-toolchain\\.toml)$",
        "^\\.cargo/",
        "^\\.config/(clippy|deny|nextest)",
        "^((products|tests/products)/developer/nx/rust|tools/dylint)/"
    ],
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
        "^libs/cpp/graphics/.*\\.h$",
        "(^|/)(Package\\.resolved|Info\\.plist|\\.clang-tidy)$",
        "\\.(xcodeproj|xcworkspace|xcconfig|xctestplan|xcscheme|entitlements|icon|xcassets)(/|$)",
        "^\\.config/(xcode/|swift(lint\\.yml|-format\\.json)$)",
        "^((products|tests/products)/developer/nx/swift|(libs|tests/libs)/swift|libs/typescript/(macos|ai|adobe|developer/vite|observability|network/rpc|data/(errors|search)|typography)|tests/libs/typescript/(macos|adobe)|products/(macos|apps/adobe))/"
    ],
    unreal: ["\\.(uproject|uplugin)$", "^products/developer/nx/unreal/"]
} | map_values(join("|"));

def selectors:
    ({
        ts: ["ts"], python: ["python"], rust: ["rust"], browser: ["browser"],
        dotnet: ["cpp", "dotnet"], cpp: ["cpp", "cpp_test"], apple: ["cpp", "apple"],
        rust_darwin: ["cpp", "dotnet", "rust"]
    } | map_values(. + ["ts_test", "node_workspace"]))
    + {java: ["java"], unreal: ["cpp", "unreal", "node_workspace"]};

def rows: [
    {name: "Lint", slug: "lint", when: "lint", runner: "ubuntu-26.04", env: "ci-lint", timeout: 10, deps: ["ast-grep"], hk: ["ast-grep", "check-symlinks", "editorconfig-checker", "file-names", "lib-folders", "typescript-paths", "hk", "jactionlint", "jactionlint-config", "oxfmt", "pkl-format", "ryl", "shellcheck", "shfmt", "tombi", "tombi-format"]},
    {name: "Java · Linux", slug: "java", when: "java", runner: "ubuntu-26.04", env: "ci-java", timeout: 10, deps: [], hk: ["javac", "pmd", "google-java-format"]},
    {name: "TypeScript · Linux", slug: "typescript", when: "ts", runner: "ubuntu-26.04", env: "ci-ts", timeout: 30, deps: ["pnpm"], group: "ts", targets: "build,check,test", root_targets: "check--typescript,check--jscpd", checks: true, hk: ["stylelint", "stylelint-config"]},
    {name: "Python · Linux", slug: "python", when: "python", runner: "ubuntu-26.04", env: "ci-python", timeout: 30, deps: ["pnpm", "uv"], group: "python", targets: "check,test,build,pack", root_targets: "check--python", hk: ["ruff", "ruff-format", "ty-scripts", "vulture"]},
    {name: ".NET · Linux", slug: "dotnet-linux", when: "dotnet", runner: "ubuntu-26.04", env: "ci-dotnet", timeout: 30, deps: ["pnpm", "msbuild-analyzer"], group: "dotnet-linux", targets: "check,test,build", root_targets: "check--dotnet", dotnet: true, hk: ["dotnet-format", "dotnet-file-apps", "dotnet-file-app-style"]},
    {name: "C++ · Linux", slug: "cpp-linux", when: "cpp", runner: "ubuntu-26.04", env: "ci-cpp", timeout: 30, deps: ["pnpm", "vcpkg"], group: "cpp-linux", targets: "check,test,build", root_targets: "check--cpp", cmake: "llvm", presets: true, hk: ["clang-format", "clang-format-config", "clang-tidy-config", "cmake-presets", "gersemi", "vcpkg"]},
    {name: "Rust check · Linux", slug: "rust-check", when: "rust", runner: "ubuntu-26.04", env: "ci-rust", timeout: 20, deps: ["pnpm"], group: "rust-linux", targets: "check", root_targets: "check--rust", hk: ["rustfmt"]},
    {name: "Rust test · Linux", slug: "rust-test", when: "rust", runner: "ubuntu-26.04", env: "ci-rust", timeout: 30, deps: ["pnpm"], group: "rust-linux", targets: "test,build"},
    {name: "Rust · Windows", slug: "rust-windows", when: "rust", runner: "windows-2025", env: "ci-rust", timeout: 20, group: "rust-win32", targets: "check", config: "clippy", runtime: "test"},
    {name: "Rust · macOS", slug: "rust-macos", when: "rust_darwin", runner: "xcode-27", env: "ci-derang", timeout: 30, deps: ["pnpm", "msbuild-analyzer", "python"], group: "rust-darwin", targets: "check,test,build", dotnet: true},
    {name: "Browser · Linux", slug: "browser", when: "browser", runner: "ubuntu-26.04", env: "ci-browser", timeout: 30, deps: ["playwright"], group: "browser", targets: "check,test,build,pack", batch: "false"},
    {name: "Swift · macOS", slug: "swift", when: "apple", runner: "xcode-27", env: "ci-apple", timeout: 30, deps: ["nx-swift"], group: "apple", targets: "check,test,build", metal: true, checks: true, hk: ["swiftlint", "swift-format", "plutil", "xcprojformatter", "metal"]},
    {name: ".NET · macOS", slug: "dotnet-macos", when: "dotnet", runner: "xcode-27", env: "ci-dotnet-macos", timeout: 30, deps: ["pnpm", "msbuild-analyzer", "vcpkg"], group: "dotnet-darwin", targets: "check,test,build,pack", dotnet: true, cmake: "xcode", metal: true, checks: true},
    {name: "C++ LLVM · macOS", slug: "cpp-llvm", when: "cpp", runner: "xcode-27", env: "ci-cpp", timeout: 30, deps: ["pnpm", "vcpkg"], group: "cpp-darwin", targets: "check,test,build", cmake: "llvm", presets: true},
    {name: "C++ Xcode · macOS", slug: "cpp-xcode", when: "cpp", runner: "xcode-27", env: "ci-cpp", timeout: 45, deps: ["pnpm", "vcpkg"], group: "cpp-darwin", targets: "check,test,build", cmake: "xcode", metal: true, presets: true},
    {name: ".NET SDK · Windows", slug: "dotnet-windows", when: "dotnet", runner: "windows-2025", env: "ci-dotnet", timeout: 30, group: "dotnet-win32", targets: "check,build", dotnet: true}
];

# --- [OPERATIONS] -----------------------------------------------------------------------

# --- [PLAN]

def plan($base; $files; $descriptors):
    triggers as $paths
    | ($base == "" or any($files[]; test($paths.all))) as $workspace
    | ($paths | del(.all)
        | map_values(. as $pattern | select(($workspace | not) and any($files[]; test($pattern))))) as $matched
    | ([$matched[], "(^|/)(README|CHANGELOG|LICENSE)([.]|$)|^docs/"] | join("|")) as $covered
    | ($workspace or any($files[]; test($covered) | not)) as $full
    | (selectors | map_values(any(.[]; $matched[.] != null)) + {lint: ($files != [])}) as $selected
    | {
        $full,
        matrix: [rows[] | select($full or $selected[.when]) | del(.when)
            | .selection = ([.targets, .root_targets, .runtime] | map(strings) | join(","))],
        engines: ([select($full or $selected.unreal) | $descriptors[] | select(.Installed != true)
            | (.EngineAssociation, .EngineVersion) | strings | sub("^\\s+"; "")
            | capture("^(?:UE_)?(?<version>[0-9]+[.][0-9]+)").version] | unique)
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

def native_tasks($nodes; $family; $targets):
    "\($cpp::cpp[0].name):cmake" as $cmake
    | (INDEX($nodes[].data.targets.configure | select(.executor == $cmake); .options.tree)
        | map_values([.configurations[$family].presets[]?.configure])) as $trees
    | .[] | .name as $name
    | $targets[] as $target | .targets[$target] | values
    | (select(.executor != $cmake) | {$name, $target}),
      (select(.executor == $cmake) | $trees[.options.tree] as $enabled
        | .configurations | objects | to_entries[]
        | select((.value.presets | length > 0) and all(.value.presets[]; IN(.configure; $enabled[]?)))
        | {$name, $target, configuration: .key});

def members($group; $engine; $targets; $affected; $family):
    lane($group; $engine) as $lane
    | .graph.nodes as $nodes
    | INDEX($affected[]?; .) as $changed
    | def affected: select($affected == null or $changed[.name]);
    [$nodes[].data | select(.root != "." and qualified($lane))] as $eligible
    | ($eligible | map(select(.targets as $declared | any($targets[]; $declared[.] != null)))
        | select(length > 0) // error("No \($group) projects declare a selected target: \($targets | join(", "))")) as $projects
    | {
        list: [select($family == "") | $projects[] | affected | .name] | join(","),
        runtime: [select($group == "rust-win32")
            | ($eligible | map(select(.targets.test and (.root | startswith("tests/libs/rust/runtime/"))))
                | select(length > 0) // error("No Windows Rust runtime projects declare test"))[]
            | affected | .name] | join(","),
        native: [select($family != "")
            | ([$projects | native_tasks($nodes; $family; $targets)]
                | ($targets - ["check"] - [.[] | select(.configuration) | .target]) as $missing
                | select($missing == []) // error("Missing \($group) CMake \($missing | join(", ")) for \($family)"))
            | map(affected) | group_by(.target, .configuration) | sort_by(.[0].target != "check")[]
            | .[0] as {$target, $configuration}
            | ["--targets=\($target)", "--projects=\(map(.name) | sort | join(","))",
                ($configuration | strings | "--configuration=\(.)")]] | tojson,
        root: [$nodes[].data | select(.root == ".") | affected | .name] | join(",")
    }
    | to_entries[] | "\(.key)=\(.value)";

def host_projects:
    {macOS: "darwin", Windows: "win32", Linux: "linux"}[env.RUNNER_OS] as $platform
    | [.graph.nodes[].data
        | select(.metadata.host == env.TEST_HOST and .targets["test-host"])
        | select((.metadata.platforms // [$platform]) | index($platform))
        | select(env.CONFIGURATION == "" or .targets["test-host"].configurations[env.CONFIGURATION])
        | .name]
    | select(length > 0) // error("No \(env.TEST_HOST) host tests on \($platform) for \(env.CONFIGURATION | select(length > 0) // "default")")
    | "PROJECTS=\(sort | join(","))";
