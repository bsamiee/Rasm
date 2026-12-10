include "format";
import "c-family" as $family {search: "./../.config"};

# --- [CONSTANTS] ------------------------------------------------------------------------

def triggers: {
    all: [
        "^(nx\\.json|\\.gitignore|\\.nxignore|\\.editorconfig|sgconfig\\.yml)",
        "^\\.config/(mise/(config\\.((macos|linux|windows)\\.)?toml|mise\\.lock)|miserc\\.toml|hk\\.pkl|c-family\\.json)",
        "^\\.github/(actions/|(ci|format)\\.jq$|workflows/ci\\.yml$)",
        "^(libs/typescript/developer/nx|products/developer/nx/workspace|tools/(conformance|ast-grep|oxlint))/"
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
    {name: "Lint", when: "lint", runner: "ubuntu-26.04", mise: "ci-lint", hk: {kind: "skip-step"}},
    {name: "Lint Java", when: "java", runner: "ubuntu-26.04", mise: "ci-java", hk: {kind: "step", steps: ["javac", "pmd", "google-java-format"]}},
    {name: "Linux TS", when: "ts", runner: "ubuntu-26.04", mise: "ci-ts", group: "ts", targets: "build check,test", root_targets: "check--typescript,check--jscpd,check--mise", checks: true, save_pnpm: true, hk: {kind: "nx", steps: ["oxlint", "tsc"]}},
    {name: "Linux Python", when: "python", runner: "ubuntu-26.04", mise: "ci-python", group: "python", targets: "check,test,build,pack", root_targets: "check--python", uv_cache: true, hk: {kind: "step", steps: ["ruff", "ruff-format", "ty-scripts", "vulture"]}},
    {name: "Linux .NET", when: "dotnet", runner: "ubuntu-26.04", mise: "ci-dotnet", group: "dotnet-linux", targets: "check,test,build", root_targets: "check--dotnet", dotnet: true, hk: {kind: "step", steps: ["dotnet-format", "dotnet-file-apps", "file-names"]}},
    {name: "Linux C++", when: "cpp", runner: "ubuntu-26.04", mise: "ci-cpp", group: "cpp-linux", targets: "check,test,build", root_targets: "check--cpp", cmake: "llvm", presets: true, hk: {kind: "step", steps: ["clang-format", "clang-format-config", "clang-tidy-config", "cmake-presets", "gersemi", "vcpkg"]}},
    {name: "Rust check", when: "rust", runner: "ubuntu-26.04", mise: "ci-rust", group: "rust-linux", targets: "check", root_targets: "check--rust", cargo: "check", hk: {kind: "step", steps: ["rustfmt"]}},
    {name: "Rust test", when: "rust", runner: "ubuntu-26.04", mise: "ci-rust", group: "rust-linux", targets: "test,build", cargo: "test"},
    {name: "Rust Windows", when: "rust", runner: "windows-2025", mise: "ci-rust", group: "rust-win32", targets: "check", config: "clippy", cargo: "windows"},
    {name: "Rust macOS", when: "rust_darwin", runner: "xcode-27", mise: "ci-derang", group: "rust-darwin", targets: "check,test,build", dotnet: true, cargo: "darwin"},
    {name: "Browser", when: "browser", runner: "ubuntu-26.04", mise: "ci-browser", group: "browser", targets: "check,test,build,pack", batch: "false"},
    {name: "macOS Swift", when: "apple", runner: "xcode-27", mise: "ci-apple", group: "apple", targets: "check,test,build", xcode: true, checks: true, save_pnpm: true, hk: {kind: "step", steps: ["swiftlint", "swift-format", "plutil", "xcprojformatter"]}},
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
    (triggers | map_values(join("|") as $re | [$files[] | select(test($re))] | select(length > 0))) as $hits
    | (selectors | map_values([("all" | select($hits.all or $base == "")), (.[] | select($hits[.]))] | select(length > 0))) as $fired
    | {
        $base,
        files: ($files | length),
        rows: (rows | length),
        matrix: [rows[] | . as $row | select($fired[.when])
            | .hk |= ([select(.kind == "step").steps[], (select(.kind == "skip-step") | [rows[] | select(.runner == $row.runner).hk.steps[]?] | unique[]) | "--\($row.hk.kind) \(.)"] | join(" "))
            | del(.when)],
        selected: [rows[] | select($fired[.when]) | {row: .name, runner, mise, triggers: ($fired[.when] | join("` `"))} | map_values("`\(.)`")],
        skipped: [rows[] | select($fired[.when] | not).name],
        hits: [$hits | del(.any) | to_entries[] | {trigger: "`\(.key)`", files: (.value | length), first_file: "`\(.value[0])`"}],
        engines: ($engines | select($fired.unreal) // [])
      };

def summary($server; $repository; $head):
    "### [CI_PLAN]", "",
    (select(.base == "") | "Plan selected all \(.rows) rows without a comparison base:")
        // "Plan selected \(.matrix | length) of \(.rows) rows from \(.files) files changed since [`\(.base[:7])`](\($server)/\($repository)/compare/\(.base)...\($head))\((.matrix | select(length > 0) | ":") // "")",
    (.selected | select(length > 0) | "", table({})),
    (.hits | select(length > 0) | "", "Changed files per trigger:", "", table({files: "-:"})),
    (.skipped | select(length > 0) | "", "Skipped rows: `\(join("`, `"))`"),
    (.engines | select(length > 0) | "", "Unreal Engine versions on pushes and dispatches: `\(join("`, `"))`");

# --- [PROJECTS]

def members($group; $affected):
    ({
        ts: [{when: {technologies: ["rust", "python", "blender", "dotnet", "cpp", "unreal", "playwright", "webdriverio", "webdriver"]}, then: false}, {when: {root: ["tests/products/developer/nx/dotnet", "tests/products/developer/nx/cpp", "tests/products/developer/nx/python", "tests/products/developer/nx/rust"]}, then: false}, {when: {platforms: [null, "linux"], host: [null, "adobe"], technologies: ["typescript", "vite", "vitest", "chrome", "uxp", "pulumi", "docker", "cloudflare", "npm"]}, then: true}],
        python: [{when: {platforms: [null, "linux"], technologies: ["python", "blender"]}, then: true}, {when: {root: ["tests/products/developer/nx/python"]}, then: true}],
        "dotnet-linux": [{when: {platforms: [null, "linux"], host: [null], technologies: ["dotnet"]}, then: true}, {when: {root: ["tests/products/developer/nx/dotnet"]}, then: true}],
        "dotnet-darwin": [{when: {platforms: ["darwin"], host: [null], technologies: ["dotnet"]}, then: true}],
        "dotnet-win32": [{when: {host: ["metal"]}, then: false}, {when: {platforms: ["win32"], technologies: ["dotnet"]}, then: true}],
        "cpp-linux": [{when: {platforms: [null, "linux"], technologies: ["cpp"]}, then: true}, {when: {root: ["tests/products/developer/nx/cpp"]}, then: true}],
        "cpp-darwin": [{when: {platforms: [null, "darwin"], technologies: ["cpp"]}, then: true}],
        "rust-linux": [{when: {platforms: [null, "linux"], technologies: ["rust"]}, then: true}, {when: {root: ["tests/products/developer/nx/rust"]}, then: true}],
        "rust-win32": [{when: {platforms: [null, "win32"], technologies: ["rust"]}, then: true}],
        "rust-darwin": [{when: {platforms: ["darwin"], technologies: ["rust"]}, then: true}],
        browser: [{when: {technologies: ["playwright", "webdriverio", "webdriver"]}, then: true}, {when: {host: ["browser"]}, then: true}],
        apple: [{when: {platforms: ["darwin"], host: [null], technologies: ["swift", "xcode", "typescript", "vite", "vitest"]}, then: true}],
        unreal: [{when: {technologies: ["unreal"]}, then: true}]
      }[$group] // error({kind: "unknown_group", $group, $__loc__}) | map(.when |= to_entries)) as $rules
    | {
        list: [.nodes[$affected[]] | select(.data.root != ".") | select((.data | .metadata + {root}) as $node | first($rules[] | select(all(.when[]; .value - ($node[.key] | arrays // [.]) != .value))).then) | .name] | join(","),
        root: [.nodes[$affected[]] | select(.data.root == ".").name] | join(",")
      };

def configurations($projects):
    [($projects | split(",")[]) as $project | .nodes[$project].data.targets | (.build, .test)
        | .defaultConfiguration as $default | .configurations | objects | keys_unsorted[] | select(. != $default) | {configuration: ., $project}]
    | group_by(.configuration)[]
    | "\(.[0].configuration) \(map(.project) | unique | join(","))";

# --- [TASKS]

def tasks:
    select(length > 0)
    | (group_by(.status) | map("\(length) `\(.[0].status)`") | join(", ")) as $statuses
    | "### [NX_TASKS]", "",
      "Nx ran \(length) tasks for \(add(.[].ms) / 1000 | duration) of task time (\($statuses)), failed tasks first, then slowest:", "",
      (sort_by(.code == 0, -.ms)[:10] | map({task: "`\([.project, .target, (.configuration | select(length > 0))] | join(":"))`", status: "`\(.status)`", exit: .code, duration: (.ms / 1000 | duration)}) | table({exit: "-:", duration: "-:"}));
