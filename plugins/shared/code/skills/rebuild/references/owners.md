# [OWNERS]

Owner reads run in order, and each read decides what the next one opens:
1. Version: release a project resolves through its own link or lock row, as stale and differently patched copies sit beside it
2. Patches: local patches of a package with their reasons, as they change behavior its documentation describes
3. Guide: a package's own agent guide (`AGENTS.md`, `llms.txt`) read whole, and each `ai-docs/` topic it links for a job
4. Built-ins: standard library and runtime modules listed before any hand-written parse, process call, path, collection, text, or time code
5. Catalog: ecosystem catalog read whole with its group headings and comments
6. Index: each owner's module, namespace, or framework list read whole
7. Search: each job's words searched across every installed declaration of the ecosystem, ranked by package, store copies read for discovery alone
8. Inventory: each candidate's whole member set written to a file before any member is read by name
9. Member: one member read from its doc comment's first line to its declaration's end

Each read replaces one bad form:

| [INDEX] | [FOUND]                                                                                 | [READ]                                |
| :-----: | :-------------------------------------------------------------------------------------- | :------------------------------------ |
|  [01]   | Member or semantic (concurrency, limit, depth) recalled from memory or an older release | Version, then Member                  |
|  [02]   | Candidates limited to modules a target imports                                          | Index                                 |
|  [03]   | Empty search read as leave to hand-write                                                | Index above it, each group read whole |
|  [04]   | Catalog searched by one word                                                            | Catalog                               |
|  [05]   | Inventory capped, sampled, or listed from symbol names                                  | Inventory                             |
|  [06]   | Package skill standing for an inventory                                                 | Inventory, skill for forms alone      |

Commands name `<project>` for a project folder, `<scratch>` for a session scratch folder, and `<job words>` for a hand-written job's verb, object, and format.

## [01]-[TYPESCRIPT]

Owners: Effect and its runtime platform package, built-ins of the runtime consumers bundle into (Node, Bun under Claude Code hooks, UXP), host declaration files, workspace libraries, then pnpm's catalog:
- Index: Effect's module summaries, run again per subpath the runtime reaches (`ai`, `http`, `process`, `sql`)
- Inventory: every Effect member with renamed exports (`try`, `catch`, `Array`), other packages followed through each `export *` and brace list
- Patches: read `patchedDependencies` at the workspace root or in the file its `include` selects

```bash
jq -r .version <project>/node_modules/<package>/package.json
yq '.patchedDependencies, .include' pnpm-workspace.yaml
yq '.patchedDependencies' '<included file>'
fd -d 1 '^(AGENTS\.md|llms.*\.txt|ai-docs)$' <project>/node_modules/<package>
rg -U -o --no-heading --max-depth 1 -g '*.ts' -g '!index.ts' -r '$1' '\A/\*\*\n(?: \*(?:[^/\n][^\n]*)?\n)*? \* ([A-Z`][^\n]*)' <project>/node_modules/effect/src/<subpath>
rg -oN --glob '*.d.ts' --glob '!**/internal/**' '^export (?:declare )?(?:const|function|class|abstract class|interface|type|namespace|enum) ([\w$]+)|^\s*[\w$]+ as ([\w$]+) \}' -r '$1$2' <project>/node_modules/effect/dist | sed 's|.*/dist/||; s|\.d\.ts:|.|' | sort -u > <scratch>/effect.txt
rg -l -i '<job words>' node_modules/.pnpm --glob '*.d.ts' --glob '!**/internal/**' | sed -E 's|node_modules/.pnpm/[^/]+/node_modules/||' | awk -F/ '{ print ($1 ~ /^@/ ? $1 "/" $2 : $1) }' | sort | uniq -c | sort -rn
yq -o json '[.catalog | to_entries[] | {"s": (.key | head_comment), "k": .key, "v": .value}]' pnpm-workspace.yaml | jq -r 'foreach .[] as $e (""; first($e.s | scan("\\[[^]]+\\]")) // .; "\(.)\t\($e.k): \($e.v)")'
node -p "require('node:module').builtinModules.join('\n')"
```

## [02]-[PYTHON]

Owners: standard library, `expression`, `msgspec`, `anyio`, and dependency groups of the uv root holding a target, as host roots (a Blender root) resolve their own versions, `<uv-root>` naming that root and `<python>` its interpreter:
- Inventory: every module of a package with members and signatures, as `pydoc <package>` alone lists the top module
- Search: `--no-ignore` reaches installed sources and stubs, as `.venv/.gitignore` ignores every file

```bash
uv tree --frozen --project <uv-root> --package <package> --depth 0
<python> -I -c "import sys; print(*sorted(sys.stdlib_module_names), sep='\n')"
<python> -I -c "import pkgutil, importlib, sys; p = importlib.import_module(sys.argv[1]); print(p.__name__, *[m.name for m in pkgutil.walk_packages(getattr(p, '__path__', []), p.__name__ + '.') if '._' not in m.name], sep='\n')" <module> | xargs <python> -I -m pydoc > <scratch>/<module>.txt
sed -n '/^\[dependency-groups\]/,/^\[tool/p' <uv-root>/pyproject.toml
rg -l -i --no-ignore '<job words>' <uv-root>/.venv/lib/python*/site-packages --glob '*.py' --glob '*.pyi' | sed -E 's|.*/site-packages/||' | cut -d/ -f1 | sort | uniq -c | sort -rn
```

## [03]-[CSHARP]

Owners: BCL, `LanguageExt.Core`, Thinktecture, Mapperly, and RhinoCommon, Grasshopper, and Eto for Rhino targets, then the central catalog, `<obj>` naming the project's intermediate folder holding `project.assets.json`:
- Version: the one a project restored, as catalog rows can share pins, use MSBuild properties or apply conditional `Update` items
- Packages: `<packages>` folder NuGet reports, as `NuGet.config` can move it
- Types: every public type, documented or not, as XML documentation lists documented types alone
- Built-ins: BCL members from the reference pack's documentation ids
- Members: each member taking or returning a job's type, read from its inventory, as extension and `Prelude` members sit outside the type
- Catalog: distinguish direct package choices from version pins on transitive dependencies

```bash
jq -r '.libraries | keys[] | select(startswith("<Id>/"))' <obj>/project.assets.json
dotnet nuget locals global-packages --list
ilspycmd --dump-table TypeDef --json <dll> | jq -r '.rows[] | select(.Attributes | test("(^|, )(Public|NestedPublic)")) | .Namespace + "." + .Name'
ilspycmd -p -o <scratch>/ilspy/<Name>/<Version> <dll> && rg -n '^\s*public ' <scratch>/ilspy/<Name>/<Version> > <scratch>/<Name>.txt
d=${ readlink -f "${ type -P dotnet;}";} && rg -oI 'name="[TM]:[^"]+' "${d%/*}/packs/Microsoft.NETCore.App.Ref/<version>/ref/net<major>.0" --glob '*.xml'
rg -w '<Type>' <scratch>/<Name>.txt
rg -n 'Label=|Version=' Directory.Packages.props
rg -l -i '<job words>' <packages> --glob '*.xml' | sed -E 's|^<packages>/||' | cut -d/ -f1 | sort | uniq -c | sort -rn
```

Use `dotnet:codelens` for one namespace's members with signatures and summaries in place.

## [04]-[RUST]

Owners: `core`, `alloc`, and `std` at the pinned nightly, then `[workspace.dependencies]`:
- Version: the workspace pin, as `Cargo.lock` holds more than one version of a crate
- Inventory: every item of a crate with re-exports inlined and workspace features applied, as facade crates declare nothing themselves

```bash
yq -p toml -oy '.workspace.dependencies.<crate>' Cargo.toml
sed -n '/^\[workspace.dependencies\]/,/^\[workspace.lints/p' Cargo.toml
cargo doc --locked --no-deps --target-dir <scratch>/cargo -p <crate>@<version> && rg -o 'href="[^"]+\.html">[^<]+' <scratch>/cargo/doc/<crate_name>/all.html > <scratch>/<crate>.txt
L=${ rustc --print sysroot;}/lib/rustlib/src/rust/library && rg -l -i '<job words>' "$L/core/src" "$L/alloc/src" "$L/std/src" --glob '*.rs'
```

Trait methods sit on each trait's page or source, as `all.html` lists items alone.

## [05]-[SWIFT]

Owners: Swift's standard library and compiler, Foundation, AppKit, Darwin, other SDK frameworks, repository modules and module maps over private frameworks, then root `Package.swift` dependencies, `<checkouts>` naming the `SourcePackages/checkouts` folder of the workspace's Xcode build folder. macOS has no package catalog, and most jobs a Swift file hand-writes sit in the SDK:
- Swift interface: a framework's own, as overlays and Swift-only modules hold API no Clang synthesis prints
- Clang interface: a framework's headers as Swift, submodules included
- Repository modules: each a candidate before new code
- Package dependency: public declarations with modules it re-exports, from the checkout Xcode resolved
- Private framework: exports of the framework a module map links, compared with what its header declares

```bash
SDK=${ xcrun --show-sdk-path;}
rg -ic '<job words>' "$SDK"/System/Library/Frameworks/*/{Headers,Frameworks/*/Headers,Modules/*.swiftmodule} "$SDK"/usr/lib/swift "$SDK"/usr/include | sed -E 's#.*/([^/]+)\.(framework|swiftmodule)/[^:]*:#\1 #; s#.*/usr/include/([^/:]+)[^:]*:#\1 #' | jq -nrR '[inputs / " " | {k: .[0], n: (.[1] | tonumber)}] | group_by(.k)[] | "\(map(.n) | add) \(.[0].k)"' | sort -rn
fd -e swiftinterface arm64e-apple-macos "$SDK/System/Library/Frameworks/<Framework>.framework" "$SDK/usr/lib/swift/<Module>.swiftmodule"
xcrun swift-synthesize-interface -module-name <Framework> -sdk "$SDK" -target "${ uname -m;}-apple-macos${ xcrun --show-sdk-version;}" -include-submodules > <scratch>/<Framework>.swift
swift package dump-package | jq -r '.targets[] | select(.type != "test") | .name + " " + (.path // "")'
rg -n '^\s*(@_exported import|public |open )' <checkouts>/<package>/Sources
dyld_info -exports /System/Library/PrivateFrameworks/<Framework>.framework/<Framework>
```

## [06]-[CPP]

Owners: libc++ of the pinned LLVM, read through its `std` module, then `vcpkg.json` ports at its `builtin-baseline`, and `vcpkg search` lists ports outside it before any hand-written library:

```bash
j=${ clang++ -print-file-name=libc++.modules.json;} s=${ jq -r '.modules[] | select(."logical-name" == "std")."source-path"' "$j";} && rg -L -oIN 'using std::[\w:]+' "${j%/*}/${s%.cppm}" > <scratch>/std.txt
rg -L -l -i '<job words>' "${ clang++ -print-file-name=include/c++/v1;}"
jq '.dependencies, .features' vcpkg.json
vcpkg search <job words>
```

Use `cpp:unreal` for engine members of code running inside Unreal Engine.
