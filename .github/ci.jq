include "format";
import "c-family" as $family {search: "./../.config"};

# --- [CONSTANTS] ------------------------------------------------------------------------

def triggers: {
    all: [
        "^(nx\\.json|\\.gitignore|\\.nxignore|\\.editorconfig|sgconfig\\.yml|flake\\.(nix|lock))$",
        "^\\.config/(mise/(config\\.((macos|linux|windows)\\.)?toml|mise\\.lock)|miserc\\.toml|hk\\.pkl|c-family\\.json)",
        "^\\.github/(actions/|(ci|format|diagnostics)\\.jq$|workflows/ci\\.yml$)",
        "^(libs/typescript/developer/nx|products/developer/nx/workspace|tools/(conformance|ast-grep))/"
    ],
    any: [""],
    ts_test: ["^(vitest\\.config\\.|tests/support/typescript/)"],
    node_workspace: ["^(pnpm-(lock|workspace)\\.yaml|tsconfig\\.base\\.json)$"],
    java: ["\\.java$", "^\\.config/(pmd\\.xml$|mise/(config|mise)\\.ci-java\\.)"],
    cpp: [
        "\\.(\($family::family[0] | join("|"))|cmake)$",
        "(^|/)(CMakeLists\\.txt|CMakePresets\\.json|vcpkg(-configuration)?\\.json|\\.clang-(tidy|format)|\\.clangd)$",
        "^\\.config/(cmake/|mise/(config|mise)\\.ci-cpp\\.)",
        "^products/developer/nx/cpp/"
    ],
    cpp_test: ["^tests/products/developer/nx/cpp/"],
    dotnet: [
        "\\.(cs|fs|vb|csproj|fsproj|vbproj|slnx?|props|targets)$",
        "(^|/)(global\\.json|[Nn]u[Gg]et\\.[Cc]onfig|manifest\\.yml|packages\\.lock\\.json)$",
        "^\\.config/((patches/)?ClangSharp|licenses/|xcode/(metal\\.cfg|xcode\\.xcconfig)$|mise/(config|mise)\\.ci-dotnet)",
        "^(products|tests/products)/developer/nx/dotnet/"
    ],
    rust: [
        "\\.rs$",
        "(^|/)(Cargo\\.(toml|lock)|rust-toolchain\\.toml)$",
        "^\\.cargo/",
        "^\\.config/(clippy|deny|nextest|mise/(config|mise)\\.ci-(rust|derang))",
        "^((products|tests/products)/developer/nx/rust|tools/dylint)/"
    ],
    python: [
        "\\.pyi?$",
        "(^|/)(pyproject\\.toml|uv\\.lock|blender_manifest\\.toml)$",
        "^\\.config/(pixi\\.|mise/(config|mise)\\.ci-python)",
        "^((products|tests/products)/developer/nx/(python|blender)|tools/refurb)/"
    ],
    ts: [
        "\\.([cm]?[jt]s|css|html|svg)$",
        "(^|/)(package\\.json|pnpm-(lock|workspace)\\.yaml|tsconfig.*\\.json|\\.oxfmtrc\\.json)$",
        "^\\.config/(knip|jscpd|oxlint|stylelint|mise/(config|mise)\\.ci-ts)",
        "^(infra|plugins|(products|tests/products)/developer/nx/(typescript|vite|vitest|playwright|chrome|uxp|claude-code|docker|pulumi|blender|unreal|workspace|graph))/",
        "^products/developer/nx/[^/]+/(executors|generators)(\\.json|/)"
    ],
    browser: [
        "playwright\\.config\\.",
        "\\.media\\.ts$",
        "^(tests/(e2e|products/apps/chrome|libs/typescript/web|products/web)|products/(web|apps/chrome|developer/nx/(playwright|chrome|vite|vitest))|libs/typescript/(data/errors|web|graphics|typography|developer/vite))/",
        "^\\.config/mise/(config|mise)\\.ci-browser"
    ],
    apple: [
        "\\.swift$",
        "(^|/)(Package\\.resolved|Info\\.plist)$",
        "\\.(xcodeproj|xcworkspace|xcconfig|xctestplan|xcscheme|entitlements|icon|xcassets)(/|$)",
        "^\\.config/(xcode/|swift(lint\\.yml|-format\\.json)$|mise/(config|mise)\\.ci-apple)",
        "^((products|tests/products)/developer/nx/swift|(libs|tests/libs)/swift|libs/typescript/(macos|ai|adobe|developer/vite|observability|network/rpc|data/(errors|search)|typography)|tests/libs/typescript/(macos|adobe)|products/(macos|apps/adobe))/"
    ],
    unreal: ["\\.(uproject|uplugin)$", "^products/developer/nx/unreal/", "^\\.config/mise/(config|mise)\\.ci-unreal"]
};

def selectors: {
    lint: ["any"],
    java: ["java"],
    ts: ["ts_test", "ts"],
    python: ["ts_test", "python"],
    dotnet: ["ts_test", "cpp", "dotnet"],
    cpp: ["ts_test", "cpp", "cpp_test"],
    rust: ["ts_test", "rust"],
    rust_darwin: ["ts_test", "cpp", "dotnet", "rust"],
    browser: ["ts_test", "node_workspace", "browser"],
    apple: ["ts_test", "node_workspace", "cpp", "apple"],
    unreal: ["cpp", "unreal"]
};

def rows: [
    {name: "Lint", when: "lint", runner: "ubuntu-26.04", env: "ci-lint", timeout: 10, pnpm: false, deps: ["ast-grep"], hk: {kind: "skip"}},
    {name: "Lint Java", when: "java", runner: "ubuntu-26.04", env: "ci-java", timeout: 10, pnpm: false, deps: [], hk: {kind: "step", steps: ["javac", "pmd", "google-java-format"]}},
    {name: "Linux TS", when: "ts", runner: "ubuntu-26.04", env: "ci-ts", timeout: 30, deps: ["pnpm"], group: "ts", targets: "build check,test", root_targets: "check--typescript,check--jscpd,check--mise", checks: true, save_pnpm: true, hk: {kind: "step", steps: ["stylelint", "stylelint-config"], skip: ["oxlint", "oxlint-config", "tsc"]}},
    {name: "Linux Python", when: "python", runner: "ubuntu-26.04", env: "ci-python", timeout: 30, deps: ["pnpm", "uv"], group: "python", targets: "check,test,build,pack", root_targets: "check--python", uv_cache: true, hk: {kind: "step", steps: ["ruff", "ruff-format", "ty-scripts", "vulture"]}},
    {name: "Linux .NET", when: "dotnet", runner: "ubuntu-26.04", env: "ci-dotnet", timeout: 30, deps: ["pnpm", "msbuild-analyzer"], group: "dotnet-linux", targets: "check,test,build", root_targets: "check--dotnet", dotnet: true, hk: {kind: "step", steps: ["dotnet-format", "dotnet-file-apps", "dotnet-file-app-style", "file-names"]}},
    {name: "Linux C++", when: "cpp", runner: "ubuntu-26.04", env: "ci-cpp", timeout: 30, deps: ["pnpm", "vcpkg"], group: "cpp-linux", targets: "check,test,build", root_targets: "check--cpp", cmake: "llvm", presets: true, hk: {kind: "step", steps: ["clang-format", "clang-format-config", "clang-tidy-config", "cmake-presets", "gersemi", "vcpkg"]}},
    {name: "Rust check", when: "rust", runner: "ubuntu-26.04", env: "ci-rust", timeout: 20, deps: ["pnpm"], group: "rust-linux", targets: "check", root_targets: "check--rust", cargo: "check", hk: {kind: "step", steps: ["rustfmt"]}},
    {name: "Rust test", when: "rust", runner: "ubuntu-26.04", env: "ci-rust", timeout: 30, deps: ["pnpm"], group: "rust-linux", targets: "test,build", cargo: "test"},
    {name: "Rust Windows", when: "rust", runner: "windows-2025", env: "ci-rust", timeout: 20, deps: ["pnpm"], group: "rust-win32", targets: "check", config: "clippy", cargo: "windows"},
    {name: "Rust macOS", when: "rust_darwin", runner: "xcode-27", env: "ci-derang", timeout: 30, deps: ["pnpm", "msbuild-analyzer", "python"], group: "rust-darwin", targets: "check,test,build", dotnet: true, cargo: "darwin"},
    {name: "Browser", when: "browser", runner: "ubuntu-26.04", env: "ci-browser", timeout: 30, deps: ["pnpm", "playwright"], group: "browser", targets: "check,test,build,pack", batch: "false"},
    {name: "macOS Swift", when: "apple", runner: "xcode-27", env: "ci-apple", timeout: 30, deps: ["pnpm", "nx-swift"], group: "apple", targets: "check,test,build", xcode: true, checks: true, save_pnpm: true, hk: {kind: "step", steps: ["swiftlint", "swift-format", "plutil", "xcprojformatter"]}},
    {name: "macOS .NET", when: "dotnet", runner: "xcode-27", env: "ci-dotnet-macos", timeout: 30, deps: ["pnpm", "msbuild-analyzer", "vcpkg"], group: "dotnet-darwin", targets: "check,test,build,pack", dotnet: true, cmake: "xcode", checks: true},
    {name: "macOS C++ LLVM", when: "cpp", runner: "xcode-27", env: "ci-cpp", timeout: 30, deps: ["pnpm", "vcpkg"], group: "cpp-darwin", targets: "check,test,build", cmake: "llvm", presets: true},
    {name: "macOS C++ Xcode", when: "cpp", runner: "xcode-27", env: "ci-cpp", timeout: 45, deps: ["pnpm", "vcpkg"], group: "cpp-darwin", targets: "check,test,build", cmake: "xcode", presets: true},
    {name: "Windows", when: "dotnet", runner: "windows-2025", env: "ci-dotnet", timeout: 30, deps: ["pnpm", "msbuild-analyzer"], group: "dotnet-win32", targets: "check,test,build", dotnet: true, save_pnpm: true}
];

# --- [OPERATIONS] -----------------------------------------------------------------------

# --- [PLAN]

def plan($base; $files; $uprojects):
    (triggers | map_values(join("|") as $re | [$files[] | select(test($re))] | select(length > 0))) as $hits
    | (selectors | map_values([("all" | select($hits.all or $base == "")), (.[] | select($hits[.]))] | select(length > 0))) as $fired
    | (rows | group_by(.runner) | map({key: .[0].runner, value: ([.[].hk? | (.steps[]?, .skip[]?)] | unique)}) | from_entries) as $skip_by_runner
    | [rows[] | select($fired[.when])] as $selected
    | [$selected[] | . as $row
        | .hk |= (
            if . == null then null
            elif .kind == "skip" then "--skip-step \($skip_by_runner[$row.runner] | join(" "))"
            else "--step \(.steps | join(" "))"
            end
          )
        | del(.when)] as $built
    | {
        $base,
        files: ($files | length),
        matrix: [$built[] | select(.runner != "windows-2025")],
        windows: [$built[] | select(.runner == "windows-2025")],
        selected: [$selected[] | {row: .name, runner, env, triggers: ($fired[.when] | join("` `"))} | map_values("`\(.)`")],
        skipped: [(rows - $selected)[].name],
        hits: [$hits | del(.any) | to_entries[] | {trigger: "`\(.key)`", files: (.value | length), first_file: "`\(.value[0])`"}],
        engines: ([select($fired.unreal) | $uprojects[].EngineAssociation | select(tonumber?)] | unique)
      };

def summary($repository; $head):
    "### [CI_PLAN]", "",
    (select(.base == "") | "Plan selected all \(rows | length) rows without a comparison base:")
        // (["Plan selected \(.selected | length) of \(rows | length) rows from \(.files) files changed since [`\(.base[:7])`](\($repository)/compare/\(.base)...\($head))", (select(.selected != []) | ":")] | join("")),
    (.selected | select(length > 0) | "", table({})),
    (.hits | select(length > 0) | "", "Changed files per trigger:", "", table({files: "-:"})),
    ({"Skipped rows": .skipped, "Unreal Engine versions on pushes and dispatches": .engines} | to_entries[] | select(.value != []) | "", "\(.key): `\(.value | join("`, `"))`");

# --- [PROJECTS]

def members($group; $affected):
    ({
        ts: [{when: {technologies: ["rust", "python", "blender", "dotnet", "cpp", "unreal", "playwright", "webdriverio", "webdriver"]}, then: false}, {when: {root: ["dotnet", "cpp", "python", "rust"]}, then: false}, {when: {technologies: ["typescript", "vite", "vitest", "chrome", "uxp", "pulumi", "docker", "cloudflare", "npm"], platforms: [null, "linux"], host: [null, "adobe"]}}],
        python: [{when: {technologies: ["python", "blender"], platforms: [null, "linux"]}}, {when: {root: ["python"]}}],
        "dotnet-linux": [{when: {technologies: ["dotnet"], platforms: [null, "linux"], host: [null]}}, {when: {root: ["dotnet"]}}],
        "dotnet-darwin": [{when: {technologies: ["dotnet"], platforms: ["darwin"], host: [null]}}],
        "dotnet-win32": [{when: {host: ["metal"]}, then: false}, {when: {technologies: ["dotnet"], platforms: ["win32"]}}],
        "cpp-linux": [{when: {technologies: ["cpp"], platforms: [null, "linux"]}}, {when: {root: ["cpp"]}}],
        "cpp-darwin": [{when: {technologies: ["cpp"], platforms: ["darwin"]}}],
        "rust-linux": [{when: {technologies: ["rust"], platforms: [null, "linux"]}}, {when: {root: ["rust"]}}],
        "rust-win32": [{when: {technologies: ["rust"], platforms: ["win32"]}}],
        "rust-darwin": [{when: {technologies: ["rust"], platforms: ["darwin"]}}],
        browser: [{when: {technologies: ["playwright", "webdriverio", "webdriver"]}}, {when: {host: ["browser"]}}],
        apple: [{when: {technologies: ["swift", "xcode", "typescript", "vite", "vitest"], platforms: ["darwin"], host: [null]}}],
        unreal: [{when: {technologies: ["unreal"]}}]
      }[$group] // error({kind: "unknown_group", $group, $__loc__}) | map(.when.root[]? |= "tests/products/developer/nx/" + . | .when |= to_entries)) as $rules
    | reduce (.nodes[$affected[]].data | .metadata + {name, root}) as $node ({list: [], root: []};
        (first((.root | select($node.root == ".")), (.list | select(first($rules[] | select(all(.when[]; IN($node[.key] | .[]? // .; .value[])))).then != false))) | .[length]) = $node.name)
    | map_values(join(","));

def configurations($projects):
    [.nodes[($projects / ",")[]].data
        | {name, configuration: (.targets["build", "test"] | (.configurations | objects | keys_unsorted) - [.defaultConfiguration] | .[])}]
    | group_by(.configuration)[]
    | "\(.[0].configuration) \(map(.name) | unique | join(","))";

# --- [TASKS]

def tasks:
    select(length > 0)
    | "### [NX_TASKS]", "",
      "Nx ran \(length) tasks for \([0, .[].ms] | add / 1000 | duration) of task time (\(group_by(.status) | map("\(length) `\(.[0].status)`") | join(", "))), failed tasks first, then slowest:", "",
      (sort_by(.code == 0, -.ms)[:10] | map({task: "`\([.project, .target, .configuration | strings] | join(":"))`", status: "`\(.status)`", exit: .code, duration: (.ms / 1000 | duration)}) | table({exit: "-:", duration: "-:"}));
