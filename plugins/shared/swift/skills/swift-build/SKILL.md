---
name: swift-build
description: "Use when building or distributing Swift packages and Xcode projects, covering toolchains, manifests, compiler settings, workspaces, caching, plugins, Metal, and notarization"
---

# [SWIFT_BUILD]

Swift packages and Xcode workspaces for macOS 27, built by `xcodebuild` or `swift build`. Use `swift:swift-testing` for test plans, selection, and runs, `swift:swift-debugging` for sanitizer and optimizer builds, `cpp:cpp-build` for CMake and C-family packages, and `cpp:metal` for shader code.

## [01]-[TOOLCHAIN]

Match `swift-tools-version` to the SwiftPM version that loads the manifest. Xcode uses its embedded SwiftPM even when `TOOLCHAINS` selects an external compiler. Standalone `swift` uses the selected toolchain’s SwiftPM. Set `$toolchain` to the `.xctoolchain` directory.

```bash
export TOOLCHAINS="${ plutil -extract CFBundleIdentifier raw "$toolchain/Info.plist";}"
xcrun swift --version
```

- `EXTERNAL_TOOLCHAINS_DIR` adds a folder of toolchains beside `~/Library/Developer/Toolchains` and `/Library/Developer/Toolchains`
- Snapshot compilers carry assertions and accept experimental features every release compiler refuses, which `-print-supported-features` omits
- `--build-system swiftbuild` is the SwiftPM default, and `native` and `xcode` are deprecated

## [02]-[MANIFEST]

Package-wide defaults require SwiftPM 6.5. In this standalone package, `Core` inherits the defaults and `Views` adds main-actor isolation.

```swift
// swift-tools-version: 6.5
import PackageDescription

let package = Package(
    name: "Charts", platforms: [.macOS(.v27)],
    defaultSwiftSettings: [
        .strictMemorySafety(), .treatAllWarnings(as: .error), .treatWarning("ExplicitSendable", as: .error),
        .treatWarning("NoUseUnstructuredThrowingTask", as: .error), .treatWarning("StrictLanguageFeatures", as: .error),
        .treatWarning("UntypedThrows", as: .error)
    ],
    products: [.library(name: "Views", targets: ["Views"])],
    targets: [
        .target(name: "Core"),
        .target(name: "Views", dependencies: ["Core"], swiftSettings: [.defaults, .defaultIsolation(MainActor.self)])
    ])
```

- Omit `swiftSettings` to inherit the package’s Swift settings. An explicit list replaces them, including `[]`
- `.defaults` inserts the package settings in place. Put conditions on individual settings and avoid relying on duplicate flags to override them
- When products and test targets follow a common pattern, derive both from the module declarations
- C modules named in public Swift signatures publish `.library` products, and one for a `.systemLibrary` holds that target alone with no `type:`
- Publish a `.plugin` product for plugins clients apply. Keep tool executables, macro implementations and private C targets as dependencies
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
|  [10]   | Main-actor default isolation | `.defaultIsolation(MainActor.self)`                                            |
|  [11]   | Soft-deprecated API          | `.unsafeFlags(["-warn-soft-deprecated"])`                                      |
|  [12]   | Slow type checks             | `-Xfrontend -warn-long-expression-type-checking-scopes -Xfrontend <count>`     |

- Features `enabled_in` 6 restate Swift 6 mode, so a manifest names only those of the next mode
- `StrictLanguageFeatures` is the group of an unknown or misspelled feature name, so its error stops a typo that would enable nothing
- `.treatWarning` enables groups that are off by default. `NoUseUnstructuredThrowingTask` diagnoses discarded throwing tasks
- `throws(any Error)` states an open failure explicitly under `UntypedThrows`
- Swift 6.4 refuses string raw values under `LiteralExpressions` (`not supported in a literal expression`) and Swift 6.5 accepts them
- File defaults and explicit isolation such as `nonisolated` or `@MainActor` can override the target’s isolation default
- `-warn-long-expression-type-checking=<ms>` counts milliseconds that move with machine load, where the scope count stays equal everywhere
- `.enableWarning("all")` and `.enableWarning("extra")` give C targets `-Wall -Wextra` beside their warnings-as-errors setting
- SwiftPM names modes up to `.c2x` and `.cxx2b`. For C++2d, set `cxxSettings: [.unsafeFlags(["-std=c++2d"])]`
- Pass `-std=c2y` through `cSettings` for C targets and `-Xcc -std=c2y` through `swiftSettings` for Swift’s Clang importer
- Explicit modules compile an SDK module once per set of dialect, macro, and language options, which `-showBuildTimingSummary` lists as variants

## [04]-[XCCONFIG]

`XCODE_XCCONFIG_FILE` names an xcconfig that `xcodebuild` lays over every target, package targets included, so it owns the settings a manifest cannot state:

```text
COMPILATION_CACHE_CAS_PATH = $(CCHROOT)/CompilationCache.noindex
COMPILATION_CACHE_ENABLE_CACHING = NO
SWIFT_ENABLE_COMPILE_CACHE = YES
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
- Set `SWIFT_ENABLE_COMPILE_CACHE` independently when the selected toolchain supports Swift caching alone. Set `COMPILATION_CACHE_LIMIT_PERCENT` or `COMPILATION_CACHE_LIMIT_SIZE` to keep the cache below its default of half the free disk space
- Test plans leave `codeCoverage` on, which instruments plain builds of their scheme too, so a plan nobody reads coverage from turns it off
- Prefix mapping covers a target's own package and build folders. Map additional roots with `SWIFT_OTHER_PREFIX_MAPPINGS` using stable paths. A temporary test home in a mapping changes the compiler arguments on every run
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
- Give `build-for-testing` a fresh `.xctestproducts` path. Xcode can nest a new bundle inside an existing one and run the old tests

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

At tools version 6.5, `SourceModuleTarget` exposes `headerSearchPaths`, `publicHeadersDirectoryURL`, `swiftCompilationConditions` and `clangPreprocessorDefinitions` directly. SwiftPM deprecates casts to the concrete Swift and Clang target types at that version.

- `context.tool(named:)` searches declared dependencies, then directories the host provides
- Each plugin command counts as one build job regardless of its child processes. Compare source paths and compiler options across commands to find duplicate work. Give each library ownership of its kernels and let consumers load that library
- Read target metadata while planning commands. Read the build settings the host exports from the command’s environment

## [08]-[METAL]

Swift Build compiles `.metal` resources with default flags. Use a build tool plugin for custom flags or another target’s headers. Read the command’s target settings and follow `MetalCompiler.xcspec` when translating them to flags. Lowercase the math mode and function values.

| [INDEX] | [SETTING]                 | [VALUES]                  | [FLAGS]                               |
| :-----: | :------------------------ | :------------------------ | :------------------------------------ |
|  [01]   | `MTL_MATH_MODE`           | `RELAXED`, `SAFE`, `FAST` | `-fmetal-math-mode=<value>`           |
|  [02]   | `MTL_MATH_FP32_FUNCTIONS` | `PRECISE`, `FAST`         | `-fmetal-math-fp32-functions=<value>` |
|  [03]   | `MTL_ENABLE_DEBUG_INFO`   | `YES`                     | `-gline-tables-only`                  |
|  [04]   | `MTL_ENABLE_DEBUG_INFO`   | `INCLUDE_SOURCE`          | `-gline-tables-only -frecord-sources` |
|  [05]   | `MTL_OPTIMIZATION_LEVEL`  | `s`                       | `-Os`                                 |
|  [06]   | Math settings             | `UseLanguageDefault`      | None                                  |

- Exclude the plugin’s `Metal/` folder from target sources. Declare local and generated shaders and all transitive headers as command inputs
- Compile each native kernel in its owning library. Skip kernels a dependency already supplies in its metallib
- Command output `default.metallib` joins the target bundle, loaded via `makeDefaultLibrary(bundle: .module)` or `ShaderLibrary.bundle(.module)`
- `metal --analyze` suppresses compiler warnings, so checks run `-fsyntax-only` and `--analyze` separately under matching `--config` and `-I` flags
- `--config <file>.cfg` holds the flag policy as a clang config file, and flags after it on the command line override it
- `<CFGDIR>` expands to the config file's folder, and `-Xclang -fdepfile-entry=<CFGDIR>/<file>.cfg` lists the policy in each dependency file
- `metal` reads `MACOSX_DEPLOYMENT_TARGET` from its environment and derives triple and language revision, so no command passes `-std=metal*`
- No pragma selects FP32 functions (`math_fp32_functions` is refused), so a library sets `MTL_MATH_FP32_FUNCTIONS` or calls `fast::` or `precise::`
- `#pragma METAL fp math_mode(<mode>)` covers arithmetic in its scope, and functions it calls keep the target's mode
- Key `.air` reuse on the compiler, SDK, effective flags, `MACOSX_DEPLOYMENT_TARGET`, source and headers from the compiler’s dependency file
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
