---
name: build
description: "Use when configuring, building, or packaging Swift packages and Xcode projects, covering toolchain selection, Package.swift settings, compiler features and warning groups, xcconfig layering, workspaces and schemes, build caches and traces, build tool plugins, Metal shader builds, and archive, export, and notarization"
---

# [SWIFT_BUILD]

Swift packages and Xcode workspaces for macOS 27, built by `xcodebuild` or `swift build`. Use `swift:testing` for test plans, selection, and runs, `swift:debugging` for sanitizer and optimizer builds, `cpp:build` for CMake and C-family packages, and `cpp:metal` for shader code.

## [01]-[TOOLCHAIN]

Xcode 27.3 bundles Swift 6.4, and Swift 6.5 comes from a swift.org `.xctoolchain` that `TOOLCHAINS` selects for `swift`, `xcrun`, and `xcodebuild` alike:

```sh
export TOOLCHAINS="${ plutil -extract CFBundleIdentifier raw <toolchain>.xctoolchain/Info.plist;}"
xcrun swift --version
```

- `swift-tools-version: 6.5` manifests fail under Xcode's own Swift 6.4, so every build of one names the 6.5 toolchain
- `EXTERNAL_TOOLCHAINS_DIR` adds a folder of toolchains beside `~/Library/Developer/Toolchains` and `/Library/Developer/Toolchains`
- Snapshot compilers carry assertions and accept experimental features every release compiler refuses, which `-print-supported-features` omits
- `--build-system swiftbuild` is the SwiftPM default, and `native` and `xcode` are deprecated

## [02]-[MANIFEST]

One root manifest declares every module, and target rows are data: a catalog maps each product name to its package, package defaults hold every setting, and suites derive from their subjects:

```swift
// swift-tools-version: 6.5
import PackageDescription

let catalog: [(dependency: Package.Dependency, products: [String])] = [
    (.package(url: "https://github.com/apple/swift-algorithms", from: "1.2.1"), ["Algorithms"]),
    (.package(url: "https://github.com/pointfreeco/swift-custom-dump", from: "1.7.3"), ["CustomDump"])
]

extension Package.Dependency {
    var identity: String {
        switch kind {
        case .sourceControl(_, let location, _), .fileSystem(_, let location): String(location.split(separator: "/").last ?? "")
        case .registry(let id, _): id
        @unknown default: fatalError("Package.Dependency.Kind \(kind) states no package identity")
        }
    }
}

let packageOf = Dictionary(uniqueKeysWithValues: catalog.flatMap { dependency, products in products.map { product in (product, dependency.identity) } })

func dependency(_ name: String) -> Target.Dependency { packageOf[name].map { package in .product(name: name, package: package) } ?? .target(name: name) }
func suite(of subject: Target, _ dependencies: [String]) -> Target {
    .testTarget(name: "\(subject.name)Tests", dependencies: ([subject.name, "CustomDump"] + dependencies).map(dependency), path: subject.path.map { path in "tests/\(path)" })
}

let modules: [(target: Target, suite: [String]?)] = [
    (.target(name: "Core", dependencies: ["Algorithms"].map(dependency), path: "libs/core"), []),
    (.target(name: "Views", dependencies: ["Core"].map(dependency), path: "libs/views", swiftSettings: [.defaults, .defaultIsolation(MainActor.self)]), nil)
]

let package = Package(
    name: "<Package>", platforms: [.macOS(.v27)],
    defaultSwiftSettings: [
        .enableUpcomingFeature("ExistentialAny"), .enableUpcomingFeature("ImmutableWeakCaptures"), .enableUpcomingFeature("InferIsolatedConformances"),
        .enableUpcomingFeature("InternalImportsByDefault"), .enableUpcomingFeature("MemberImportVisibility"), .enableUpcomingFeature("NonisolatedNonsendingByDefault"),
        .enableExperimentalFeature("Lifetimes"), .strictMemorySafety(),
        .treatAllWarnings(as: .error), .treatWarning("ExplicitSendable", as: .error), .treatWarning("StrictLanguageFeatures", as: .error)
    ],
    products: modules.map { module in .library(name: module.target.name, targets: [module.target.name]) }, dependencies: catalog.map(\.dependency),
    targets: modules.map(\.target) + modules.compactMap { module in module.suite.map { suite(of: module.target, $0) } })
```

- Package defaults reach each target that omits a settings array, `[.defaults, <setting>]` adds to them, and `[]` opts a target out
- `.defaults` takes no condition, and a setting stated twice resolves to its last value
- Products derive from module rows, so a new module is one row with its suite's extra dependencies, or `nil` for none
- C modules named in public Swift signatures publish `.library` products, and one for a `.systemLibrary` holds that target alone with no `type:`
- Macro, build-tool, and implementation C targets publish no product; clients reach them through library products depending on them
- Traits enabled by another trait's `enabledTraits` stay out of `traits:`, which names `.defaults` and the traits nothing else turns on
- SwiftPM processes `.xcstrings` and `.xcassets` with no `resources:` row and skips `.xcodeproj` folders, so neither appears in a target row
- Package defaults refuse `.unsafeFlags`, so targets add them beside `.defaults`
- Packages at tools version 6.2 or later keep their targets' `.unsafeFlags` when clients take them by version
- Packages taken by version depend on versioned packages alone, as a path, branch, or revision dependency fails resolution
- Target paths stay inside their package, so a standalone package holds its own suites
- `.anyAppleOS(.v27)` states one minimum for every Apple platform in place of a row per platform
- Mixed Swift and C targets compile both, and `.bridgingHeader("<header>.h", visibility: .internal)` hands C declarations to their Swift files
- Library targets take `.internal` bridging headers alone, so a C interface clients import stays a C target with its module map
- `.macro` targets take `publicHeadersPath` and `cSettings`, and `.testTarget` takes C settings, where a C helper target stood beside each

## [03]-[SETTINGS]

Experimental accessor features (`CoroutineAccessors`) change protocol witness layout against dependencies built without them, so swift-syntax macros crash with SIGBUS and `{ read … }` bodies parse as accessors

`xcrun swiftc -print-supported-features` prints every upcoming and experimental feature a release compiler accepts, upcoming ones with the language mode that turns them on:

| [INDEX] | [NEED]                       | [SETTING]                                                                      |
| :-----: | :--------------------------- | :----------------------------------------------------------------------------- |
|  [01]   | Swift 7 semantics            | `.enableUpcomingFeature` for each feature `enabled_in` 7                       |
|  [02]   | Lifetime syntax              | `.enableExperimentalFeature("Lifetimes")`                                      |
|  [03]   | C arrays as `InlineArray`    | `.enableExperimentalFeature("ModernImportedCArrays")`                          |
|  [04]   | Field moves in `deinit`      | `.enableExperimentalFeature("MutateAndConsumeInDeinit")`                       |
|  [05]   | Arithmetic in raw values     | `.enableExperimentalFeature("LiteralExpressions")`                             |
|  [06]   | Warnings as errors           | `.treatAllWarnings(as: .error)`, `.treatWarning("<Group>", as: .error)`        |
|  [07]   | Typed failures outside tests | `.treatWarning("UntypedThrows", as: .error)` on every target but a suite       |
|  [08]   | C-family warnings            | `cSettings` or `cxxSettings` `.treatAllWarnings(as: .error)`, `.enableWarning` |
|  [09]   | Unsafe constructs marked     | `.strictMemorySafety()`                                                        |
|  [10]   | Every file on the main actor | `.defaultIsolation(MainActor.self)`                                            |
|  [11]   | Soft-deprecated API          | `.unsafeFlags(["-warn-soft-deprecated"])`                                      |
|  [12]   | Slow type checks             | `-Xfrontend -warn-long-expression-type-checking-scopes -Xfrontend <count>`     |

- Features `enabled_in` 6 restate Swift 6 mode, so a manifest names only those of the next mode
- `StrictLanguageFeatures` is the group of an unknown or misspelled feature name, so its error stops a typo that would enable nothing
- `.treatWarning` turns on groups off by default (`UntypedThrows`, `ExplicitSendable`), and `throws(any Error)` states an open failure on purpose
- Swift 6.4 refuses string raw values under `LiteralExpressions` (`not supported in a literal expression`) and Swift 6.5 accepts them
- Target defaults put whole modules on the main actor, and main-actor types of another module state `@MainActor` in place of a split target
- `-warn-long-expression-type-checking=<ms>` counts milliseconds that move with machine load, where the scope count stays equal everywhere
- `.enableWarning("all")` and `.enableWarning("extra")` give C targets `-Wall -Wextra` beside their warnings-as-errors setting
- SwiftPM names modes up to `.c2x` and `.cxx2b`. For C++2d, set `cxxSettings: [.unsafeFlags(["-std=c++2d"])]`
- Pass `-std=c2y` through `cSettings` for C targets and `-Xcc -std=c2y` through `swiftSettings` for Swift’s Clang importer
- Explicit modules compile an SDK module once per set of dialect, macro, and language options, which `-showBuildTimingSummary` lists as variants

## [04]-[XCCONFIG]

`XCODE_XCCONFIG_FILE` names an xcconfig that `xcodebuild` lays over every target, package targets included, so it owns the settings a manifest cannot state:

```text
COMPILATION_CACHE_CAS_PATH = $(CCHROOT)/CompilationCache.noindex
COMPILATION_CACHE_ENABLE_CACHING = YES
SWIFT_ENABLE_PREFIX_MAPPING = YES
SWIFT_ENABLE_PROJECT_PREFIX_MAPPING = YES
SWIFT_OTHER_PREFIX_MAPPINGS = $(WORKSPACE_DIR:dir:standardizepath:dir:standardizepath)=/^checkout
SWIFT_COMPILATION_MODE[config=Release] = wholemodule
ARCHS = arm64
MACOSX_DEPLOYMENT_TARGET = 27.0
SWIFT_OPTIMIZATION_LEVEL[config=Release] = -Osize
MTL_ENABLE_DEBUG_INFO[config=Debug] = INCLUDE_SOURCE
```

- App projects set an app xcconfig as each configuration's file, which `#include`s the shared one, so a row sits in one of them alone
- `[config=<Name>]`, `[sdk=<sdk>]`, `[arch=<arch>]`, and `[target=<Target>]` conditions scope a row, and `[target=]` matches a package target's name
- `ARCHS = arm64` matches macOS 27, which runs on Apple silicon alone, where `ARCHS_STANDARD` still lists `x86_64`
- `SWIFT_WARNINGS_AS_ERRORS_GROUPS = <Group> <Group>` is the typed form of `-Werror <Group>` pairs in `OTHER_SWIFT_FLAGS`
- `SWIFT_APPROACHABLE_CONCURRENCY = YES` turns on the approachable concurrency upcoming features in one row
- `SWIFT_PACKAGE_NAME` set to a package's identity joins an Xcode target to that package's `package` access, as SwiftPM passes it as `-package-name`
- `PRODUCT_BUNDLE_IDENTIFIER = <prefix>.$(PRODUCT_NAME:rfc1034identifier:lower)` derives each app's identifier from its product name
- SwiftPM gives package targets Debug `-Onone` and `-O0`, so the Debug optimization rows belong to the app xcconfig
- `-derivedDataPath` moves Xcode's default compilation cache into that folder, and `$(CCHROOT)` keeps one per user and Xcode version
- Caches prune at half of free disk until `COMPILATION_CACHE_LIMIT_SIZE` or `COMPILATION_CACHE_LIMIT_PERCENT` states another limit
- Test plans leave `codeCoverage` on, which instruments plain builds of their scheme too, so a plan nobody reads coverage from turns it off
- Prefix mapping covers a target's own package and build folders, and `SWIFT_OTHER_PREFIX_MAPPINGS` maps the checkout, so checkouts share outputs
- Workspace settings files turn no caching on
- `CLANG_ANALYZER_OTHER_FLAGS = -analyzer-werror` fails `xcodebuild analyze` on a finding, which otherwise prints once and passes
- Projects in the JSON `project.xcproj` format are formatted by `xcrun xcprojformatter` and read by `apple/xcode-project-format`

## [05]-[WORKSPACE]

Workspaces holding the root package and each app project build every package module once, where separate projects clone and compile packages again:

```sh
xcodebuild build -workspace <workspace> -scheme <Package>-Package -destination 'platform=macOS' -onlyUsePackageVersionsFromResolvedFile
xcodebuild build-for-testing -workspace <workspace> -scheme <Package>-Package -destination 'platform=macOS' -testProductsPath <build>.xctestproducts
```

- `contents.xcworkspacedata` holds one `group:` reference to the package folder and one to each `*.xcodeproj` that depends on it
- Shared `<Package>-Package.xcscheme` under the workspace's `xcshareddata/xcschemes` replaces the generated scheme and names its default test plan
- Scheme build entries and the default plan's `testTargets` restate manifest targets, so a generator derives both and neither takes a hand edit
- Workspace `xcshareddata/swiftpm/Package.resolved` links to the root lock, so `-onlyUsePackageVersionsFromResolvedFile` builds from one lock

## [06]-[SWIFTPM]

`--scratch-path <cache>/swiftpm/<package>/.build` keeps each package's build outside its tree, and products sit at `<scratch>/out/Products/<Configuration>`:

```sh
swift build --package-path <package> --scratch-path <cache>/swiftpm/<package>/.build -c release
swift package --package-path <package> --scratch-path <cache>/swiftpm/<package>/.build --experimental-skip-acquiring-lock dump-package
swift package build-cache configure --global --enable-caching --size-limit <size>
swift build --package-path <package> --trace-events-file <trace>.json --enable-task-backtraces
```

- `--show-bin-path` leaves a swift-driver temporary folder behind each call, so scripts derive the products folder from the scratch path
- `swift build -c release` takes `-O` and reads no xcconfig, so `-Xswiftc -Osize` matches a benchmark to an app built for size
- `--experimental-skip-acquiring-lock` reads a manifest while a build holds the scratch lock
- `build-cache configure --global` writes one cache for every package, and `get-configuration` prints the one a build takes
- Prefix mapping comes on with the cache, so copies of a package at different paths share outputs
- `--enable-build-cache-diagnostic-remarks` prints each hit and miss, which tells a cache that never hits from one that is cold
- `--trace-events-file` writes Trace Event Format JSON of every task, and `--enable-task-backtraces` adds why each one ran

## [07]-[PLUGINS]

Build tool plugins read their target through `SourceModuleTarget`, which states `headerSearchPaths`, `publicHeadersDirectoryURL`, `swiftCompilationConditions`, and `clangPreprocessorDefinitions` for Swift and C targets alike:
- Casts to `SwiftSourceModuleTarget` or `ClangSourceModuleTarget` are deprecated, so under warnings as errors a plugin reads the protocol alone
- `context.tool(named:)` searches declared dependencies, then directories the host provides
- Builds count a plugin's command as one job, so its tool runs one compiler at a time, as a process per core multiplies with every target
- Plugins see no other build setting, so a value a plugin's tool needs reaches it through the target's build-setting environment

## [08]-[METAL]

Swift Build compiles `.metal` files a target holds as resources with default flags, and no manifest setting states custom Metal flags or headers of another target, so those take a build tool plugin. Swift Build runs each plugin command with its target's build-setting environment, and the plugin's tool decodes the `MTL_*` rows as `MetalCompiler.xcspec` maps them, each value in lowercase:

| [INDEX] | [SETTING]                 | [VALUES]                  | [FLAGS]                               |
| :-----: | :------------------------ | :------------------------ | :------------------------------------ |
|  [01]   | `MTL_MATH_MODE`           | `RELAXED`, `SAFE`, `FAST` | `-fmetal-math-mode=<value>`           |
|  [02]   | `MTL_MATH_FP32_FUNCTIONS` | `PRECISE`, `FAST`         | `-fmetal-math-fp32-functions=<value>` |
|  [03]   | `MTL_ENABLE_DEBUG_INFO`   | `YES`                     | `-gline-tables-only`                  |
|  [04]   | `MTL_ENABLE_DEBUG_INFO`   | `INCLUDE_SOURCE`          | `-gline-tables-only -frecord-sources` |
|  [05]   | Any of them               | `UseLanguageDefault`      | None                                  |

- Shaders sit in an excluded `Metal/` folder inside their dispatching module; the plugin compiles it with `.metal` files of direct C dependencies
- Command output `default.metallib` joins the target bundle, loaded via `makeDefaultLibrary(bundle: .module)` or `ShaderLibrary.bundle(.module)`
- `metal --analyze` suppresses compiler warnings, so checks run `-fsyntax-only` and `--analyze` separately under matching `--config` and `-I` flags
- `--config <file>.cfg` holds the flag policy as a clang config file, and flags after it on the command line override it
- `<CFGDIR>` expands to the config file's folder, and `-Xclang -fdepfile-entry=<CFGDIR>/<file>.cfg` lists the policy in each dependency file
- `metal` reads `MACOSX_DEPLOYMENT_TARGET` from its environment and derives triple and language revision, so no command passes `-std=metal*`
- No pragma selects FP32 functions (`math_fp32_functions` is refused), so a library sets `MTL_MATH_FP32_FUNCTIONS` or calls `fast::` or `precise::`
- `#pragma METAL fp math_mode(<mode>)` covers arithmetic in its scope, and functions it calls keep the target's mode
- Tools caching `.air` objects key them on the decoded flags and `MACOSX_DEPLOYMENT_TARGET`, so a setting change recompiles
- Line tables enlarge a metallib and slow pipeline creation, so `MTL_ENABLE_DEBUG_INFO` takes a value under `[config=Debug]` alone
- Flags reach `metal` through their owning setting (an `MTL_*` row, a manifest setting, the config file), never an `@file` response file

## [09]-[DISTRIBUTION]

Developer ID releases archive, export, notarize, and staple, then check the image as Gatekeeper reads it:

```sh
xcodebuild archive -workspace <workspace> -scheme <App> -configuration Release -archivePath <app>.xcarchive
xcodebuild -exportArchive -archivePath <app>.xcarchive -exportPath <dir> -exportOptionsPlist <options>.plist
xcrun notarytool submit <app>.dmg --wait --key <key>.p8 --key-id <id> --issuer <issuer>
xcrun stapler staple <app>.dmg
syspolicy_check distribution <app>.dmg
```

- Export options set `method` to `developer-id`, as it defaults to `debugging`, and `signingStyle` follows the archive's signing
- `ditto -c -k --keepParent <archive>/Products/<path>.app <app>.zip` packs an archive's app with no export for local installs
- `notarytool submit --wait` exits nonzero on an `Invalid` result, and `notarytool log <id>` prints each refused file
- Notarization requires `ENABLE_HARDENED_RUNTIME = YES` on every executable the image holds, helpers included
- `syspolicy_check distribution` reports each issue Gatekeeper would refuse before the image leaves the machine
