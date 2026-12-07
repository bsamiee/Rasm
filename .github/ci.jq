include "format";

# --- [CONSTANTS] ------------------------------------------------------------------------

def triggers: {
    all: [
        "^(nx\\.json|\\.gitignore|\\.nxignore|\\.editorconfig|sgconfig\\.yml)",
        "^\\.config/(mise\\.(toml|lock|(macos|linux|windows)\\.toml)|miserc\\.toml|hk\\.pkl)",
        "^\\.github/(actions/|(ci|format)\\.jq$|workflows/ci\\.yml$)",
        "^(libs/typescript/developer/nx|products/developer/nx/workspace|tools/(conformance|ast-grep|oxlint))/"
    ],
    any: [""],
    ts_test: ["^(vitest\\.config\\.|tests/support/typescript/)"],
    node_workspace: ["^(pnpm-(lock|workspace)\\.yaml|tsconfig\\.base\\.json)$"],
    java: ["\\.java$", "^\\.config/(pmd\\.xml$|mise\\.ci-java\\.)"],
    cpp: [
        "\\.(c|cc|cpp|cxx|h|hh|hpp|hxx|m|mm|metal|cmake)$",
        "(^|/)(CMakeLists\\.txt|CMakePresets\\.json|vcpkg(-configuration)?\\.json|\\.clang-(tidy|format)|\\.clangd)$",
        "^\\.config/(cmake/|mise\\.ci-cpp\\.)",
        "^products/developer/nx/cpp/"
    ],
    cpp_test: ["^tests/products/developer/nx/cpp/"],
    dotnet: [
        "\\.(cs|fs|vb|csproj|fsproj|vbproj|slnx?|props|targets)$",
        "(^|/)(global\\.json|[Nn]u[Gg]et\\.[Cc]onfig|manifest\\.yml|packages\\.lock\\.json)$",
        "^\\.config/(ClangSharp|licenses/|mise\\.ci-dotnet)",
        "^(products|tests/products)/developer/nx/dotnet/"
    ],
    rust: [
        "\\.rs$",
        "(^|/)(Cargo\\.(toml|lock)|rust-toolchain\\.toml)$",
        "^\\.cargo/",
        "^\\.config/(clippy|deny|nextest|mise\\.ci-(rust|derang))",
        "^((products|tests/products)/developer/nx/rust|tools/dylint)/"
    ],
    python: [
        "\\.pyi?$",
        "(^|/)(pyproject\\.toml|uv\\.lock|blender_manifest\\.toml)$",
        "^\\.config/(pixi\\.|mise\\.ci-python)",
        "^((products|tests/products)/developer/nx/(python|blender)|tools/refurb)/"
    ],
    ts: [
        "\\.([cm]?[jt]s|css|html|svg)$",
        "(^|/)(package\\.json|pnpm-(lock|workspace)\\.yaml|tsconfig.*\\.json|\\.ox(lint|fmt)rc\\.json)$",
        "^\\.config/(knip|jscpd|oxlintrc|stylelint|mise\\.ci-ts)",
        "^(infra|plugins|(products|tests/products)/developer/nx/(typescript|vite|vitest|playwright|chrome|uxp|claude-code|docker|pulumi|blender|unreal|workspace|graph))/",
        "^products/developer/nx/[^/]+/(executors|generators)(\\.json|/)"
    ],
    browser: [
        "playwright\\.config\\.",
        "\\.media\\.ts$",
        "^(tests/(e2e|products/apps/chrome|libs/typescript/web|products/web)|products/(web|apps/chrome|developer/nx/(playwright|chrome|vite|vitest))|libs/typescript/(web|graphics|developer/vite))/",
        "^\\.config/mise\\.ci-browser"
    ],
    apple: [
        "\\.swift$",
        "(^|/)(Package\\.resolved|Info\\.plist|\\.swiftlint\\.yml|\\.swift-format)$",
        "\\.(xcodeproj|xcworkspace|xcconfig|xctestplan|xcscheme|entitlements|icon|xcassets)(/|$)",
        "^\\.config/(ExportOptions\\.plist|mise\\.ci-apple)",
        "^((products|tests/products)/developer/nx/swift|(libs|tests/libs)/swift|libs/typescript/(macos|ai|adobe|developer/vite|observability|network/rpc|data/search|graphics/harfbuzz)|tests/libs/typescript/(macos|adobe)|products/(macos|apps/adobe))/"
    ],
    unreal: ["\\.(uproject|uplugin)$", "^products/developer/nx/unreal/", "^\\.config/mise\\.ci-unreal"]
};

def selectors: {
    lint: ["all", "any"],
    java: ["all", "java"],
    ts: ["all", "ts_test", "ts"],
    python: ["all", "ts_test", "python"],
    dotnet: ["all", "ts_test", "cpp", "dotnet"],
    cpp: ["all", "ts_test", "cpp", "cpp_test"],
    rust: ["all", "ts_test", "rust"],
    rust_darwin: ["all", "ts_test", "cpp", "dotnet", "rust"],
    browser: ["all", "ts_test", "node_workspace", "browser"],
    apple: ["all", "ts_test", "node_workspace", "cpp", "apple"],
    unreal: ["all", "cpp", "unreal"]
};

def rows: [
    {name: "Lint", when: "lint", runner: "ubuntu-26.04", mise: "ci-lint", hk_remaining: true},
    {name: "Lint Java", when: "java", runner: "ubuntu-26.04", mise: "ci-java", hk: ["javac", "pmd", "google-java-format"]},
    {name: "Linux TS", when: "ts", runner: "ubuntu-26.04", mise: "ci-ts", group: "ts", targets: "build check,test", root_targets: "check--typescript,check--jscpd,check--mise", checks: true, save_pnpm: true},
    {name: "Linux Python", when: "python", runner: "ubuntu-26.04", mise: "ci-python", group: "python", targets: "check,test,build,pack", root_targets: "check--python", uv_cache: true, hk: ["ruff", "ruff-format", "ty-scripts", "vulture"]},
    {name: "Linux .NET", when: "dotnet", runner: "ubuntu-26.04", mise: "ci-dotnet", group: "dotnet-linux", targets: "check,test,build", root_targets: "check--dotnet", dotnet: true, hk: ["dotnet-format", "dotnet-file-apps", "file-names"]},
    {name: "Linux C++", when: "cpp", runner: "ubuntu-26.04", mise: "ci-cpp", group: "cpp-linux", targets: "check,test,build", root_targets: "check--cpp", cmake: "llvm", presets: true, hk: ["clang-format", "clang-format-config", "clang-tidy-config", "cmake-presets", "gersemi", "vcpkg"]},
    {name: "Rust check", when: "rust", runner: "ubuntu-26.04", mise: "ci-rust", group: "rust-linux", targets: "check", root_targets: "check--rust", cargo: "check", hk: ["rustfmt"]},
    {name: "Rust test", when: "rust", runner: "ubuntu-26.04", mise: "ci-rust", group: "rust-linux", targets: "test,build", cargo: "test"},
    {name: "Rust Windows", when: "rust", runner: "windows-2025", mise: "ci-rust", group: "rust-win32", targets: "check", config: "clippy", cargo: "windows"},
    {name: "Rust macOS", when: "rust_darwin", runner: "xcode-27", mise: "ci-derang", group: "rust-darwin", targets: "check,test,build", dotnet: true, cargo: "darwin"},
    {name: "Browser", when: "browser", runner: "ubuntu-26.04", mise: "ci-browser", group: "browser", targets: "check,test,build,pack", batch: "false"},
    {name: "macOS Swift", when: "apple", runner: "xcode-27", mise: "ci-apple", group: "apple", targets: "check,test,build", xcode: true, checks: true, save_pnpm: true, hk: ["swiftlint", "swift-format", "plutil", "xcprojformatter"]},
    {name: "macOS .NET", when: "dotnet", runner: "xcode-27", mise: "ci-dotnet-macos", group: "dotnet-darwin", targets: "check,test,build,pack", dotnet: true, cmake: "xcode", checks: true},
    {name: "macOS C++ LLVM", when: "cpp", runner: "xcode-27", mise: "ci-cpp", group: "cpp-darwin", targets: "check,test,build", cmake: "llvm", presets: true},
    {name: "macOS C++ Xcode build", when: "cpp", runner: "xcode-27", mise: "ci-cpp", group: "cpp-darwin", targets: "test,build", cmake: "xcode", presets: true},
    {name: "macOS C++ Xcode lint", when: "cpp", runner: "xcode-27", mise: "ci-cpp", group: "cpp-darwin", targets: "check", cmake: "xcode"},
    {name: "Windows", when: "dotnet", runner: "windows-2025", mise: "ci-dotnet", group: "dotnet-win32", targets: "check,test,build", dotnet: true, save_pnpm: true}
];

# --- [OPERATIONS] -----------------------------------------------------------------------

# --- [PLAN]

def engines: map(.EngineAssociation | strings | select(test("^[0-9.]+$"))) | unique;

def plan($base; $files; $engines):
    (triggers | map_values(join("|") as $re | [$files[] | select(test($re))])) as $hits
    | ($hits | map_values(. != []) | .all = (.all or $base == "")) as $on
    | (selectors | map_values(map(select($on[.])))) as $fired
    | {
        $base,
        files: ($files | length),
        rows: (rows | length),
        matrix: [rows[] | . as $row | select($fired[.when] != [])
            | .hk = (if .hk_remaining then [rows[] | select(.runner == $row.runner) | .hk[]?] | unique | map("--skip-step \(.)") else .hk // [] | map("--step \(.)") end | join(" "))
            | del(.when, .hk_remaining)],
        selected: [rows[] | select($fired[.when] != []) | {row: "`\(.name)`", runner: "`\(.runner)`", mise: "`\(.mise)`", triggers: ($fired[.when] | map("`\(.)`") | join(" "))}],
        skipped: [rows[] | select($fired[.when] == []) | .name],
        hits: [$hits | to_entries[] | select(.key != "any" and .value != []) | {trigger: "`\(.key)`", files: (.value | length), first_file: "`\(.value[0])`"}],
        engines: (if $fired.unreal != [] then $engines else [] end)
      };

def summary:
    "### [CI_PLAN]", "",
    if .base == "" then "Plan selected all \(.rows) rows without a comparison base:"
    else "Plan selected \(.matrix | length) of \(.rows) rows from \(.files) files changed since [`\(.base[:7])`](\($ENV.GITHUB_SERVER_URL)/\($ENV.GITHUB_REPOSITORY)/compare/\(.base)...\($ENV.GITHUB_SHA))\(if .matrix != [] then ":" else "" end)" end,
    if .selected != [] then "", (.selected | table({})) else empty end,
    if .hits != [] then "", "Changed files per trigger:", "", (.hits | table({files: "-:"})) else empty end,
    if .skipped != [] then "", "Skipped rows: \(.skipped | map("`\(.)`") | join(", "))" else empty end,
    if .engines != [] then "", "Unreal Engine versions on pushes and dispatches: \(.engines | map("`\(.)`") | join(", "))" else empty end;

# --- [PROJECTS]

def members($group; $affected):
    def tech($name): .data.metadata.technologies // [] | index($name) != null;
    def techs($names): .data.metadata.technologies // [] | any(.[]; IN($names[]));
    def host: .data.metadata.host;
    def runs($os): .data.metadata.platforms | . == null or index($os) != null;
    def only($os): .data.metadata.platforms // [] | index($os) != null;
    def suite($ecosystem): .data.root == "tests/products/developer/nx/\($ecosystem)";
    def browser: techs(["playwright", "webdriverio", "webdriver"]) or host == "browser";
    ($affected | INDEX(.)) as $in
    | (reduce (.dependencies | to_entries[] | .key as $from | .value[].target | {$from, to: .}) as $edge ({}; .[$edge.to] += [$edge.from])) as $users
    | ([.nodes[] | select(host == "claude-code" or tech("claude-code")) | .name] | INDEX(.)) as $seeds
    | ($seeds | until(. as $set | all(keys[] | $users[.][]?; $set[.]); reduce (keys[] | $users[.][]?) as $name (.; .[$name] = $name))) as $claude
    | [.nodes[] | select($in[.name])] as $nodes
    | {
        list: [$nodes[] | select(.data.root != ".") | select(
            if $group == "ts" then runs("linux") and ($claude[.name] | not) and (browser | not) and (suite("dotnet") or suite("cpp") or suite("python") or suite("rust") | not) and (host == null or host == "adobe") and techs(["typescript", "vite", "vitest", "chrome", "uxp", "pulumi", "docker", "cloudflare", "npm"]) and (techs(["rust", "python", "blender", "dotnet", "cpp", "unreal"]) | not)
            elif $group == "python" then runs("linux") and (tech("python") or tech("blender")) or suite("python")
            elif $group == "dotnet-linux" then runs("linux") and host == null and tech("dotnet") or suite("dotnet")
            elif $group == "dotnet-darwin" then only("darwin") and host == null and tech("dotnet")
            elif $group == "dotnet-win32" then only("win32") and host != "metal" and tech("dotnet")
            elif $group == "cpp-linux" then runs("linux") and tech("cpp") or suite("cpp")
            elif $group == "cpp-darwin" then runs("darwin") and tech("cpp")
            elif $group == "rust-linux" then runs("linux") and tech("rust") or suite("rust")
            elif $group == "rust-win32" then runs("win32") and tech("rust")
            elif $group == "rust-darwin" then only("darwin") and tech("rust")
            elif $group == "browser" then browser
            elif $group == "apple" then only("darwin") and ($claude[.name] | not) and host == null and techs(["swift", "xcode", "typescript", "vite", "vitest"])
            elif $group == "unreal" then tech("unreal")
            else error("members: unknown group \($group)") end
        ) | .name] | join(","),
        root: [$nodes[] | select(.data.root == ".") | .name] | join(",")
      };

def configurations($projects):
    ($projects | split(",") | INDEX(.)) as $row
    | [.nodes[] | select($row[.name]) | .name as $project | .data.targets | (.build, .test) // empty
        | .defaultConfiguration as $default | .configurations // {} | keys[] | select(. != $default) | {configuration: ., $project}]
    | group_by(.configuration)[]
    | "\(.[0].configuration) \(map(.project) | unique | join(","))";

# --- [TASKS]

def tasks:
    select(. != [])
    | (map(.status) | group_by(.) | map("\(length) `\(.[0])`") | join(", ")) as $statuses
    | "### [NX_TASKS]", "",
      "Nx ran \(length) tasks for \(map(.ms) | add / 1000 | duration) of task time (\($statuses)), failed tasks first, then slowest:", "",
      (sort_by(.code == 0, -.ms) | .[:10] | map({task: "`\(.project):\(.target)\(.configuration // "" | if . != "" then ":\(.)" end)`", status: "`\(.status)`", exit: .code, duration: (.ms / 1000 | duration)}) | table({exit: "-:", duration: "-:"}));
