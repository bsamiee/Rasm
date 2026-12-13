---
name: build
description: "Use when configuring, building, or packaging Swift packages, Xcode workspaces, app projects, or Metal shaders a package compiles, covering Package.swift settings, xcconfig layering, test plans, compilation caching, build tool plugins, and archive, export, and notarization"
---

# [SWIFT_BUILD]

Swift 6.4 packages and Xcode 27 workspaces for macOS 27, built by `xcodebuild` or `swift build`. Use `swift:testing` for test selection and runs, `swift:debugging` for sanitizer and optimizer runs, `cpp:build` for CMake and C-family packages, and `cpp:metal` for shader code.

## [01]-[MANIFEST]

One root manifest declares every module, and target rows are data: a catalog maps each product name to its package, and suites derive from their subjects:

```swift
// swift-tools-version: 6.4
import PackageDescription

let swiftSettings: [SwiftSetting] = [
    .enableUpcomingFeature("ExistentialAny"), .enableUpcomingFeature("ImmutableWeakCaptures"), .enableUpcomingFeature("InferIsolatedConformances"),
    .enableUpcomingFeature("InternalImportsByDefault"), .enableUpcomingFeature("MemberImportVisibility"), .enableUpcomingFeature("NonisolatedNonsendingByDefault"),
    .enableExperimentalFeature("CoroutineAccessors"), .enableExperimentalFeature("Lifetimes"), .strictMemorySafety(),
    .unsafeFlags(["-warn-soft-deprecated", "-Xfrontend", "-warn-long-expression-type-checking-scopes", "-Xfrontend", "1000"]),
    .treatAllWarnings(as: .error), .treatWarning("ExplicitSendable", as: .error), .treatWarning("StrictLanguageFeatures", as: .error)
]
let linkerSettings: [LinkerSetting] = [.unsafeFlags(["-Xlinker", "-fatal_warnings"])]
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
    .testTarget(
        name: "\(subject.name)Tests", dependencies: ([subject.name, "CustomDump"] + dependencies).map(dependency), path: subject.path.map { path in "tests/\(path)" },
        swiftSettings: swiftSettings, linkerSettings: linkerSettings)
}

let modules: [(target: Target, suite: [String]?)] = [
    (.target(name: "Core", dependencies: ["Algorithms"].map(dependency), path: "libs/core", swiftSettings: swiftSettings), []),
    (.target(name: "Store", dependencies: ["Core"].map(dependency), path: "libs/store", swiftSettings: swiftSettings), ["Algorithms"])
]

let package = Package(
    name: "<Package>", platforms: [.macOS(.v27)], products: modules.map { module in .library(name: module.target.name, targets: [module.target.name]) },
    dependencies: catalog.map(\.dependency), targets: modules.map(\.target) + modules.compactMap { module in module.suite.map { suite(of: module.target, $0) } })
```

- Settings apply by kind: every Swift target takes the shared `swiftSettings`, and each test, executable, macro, or dynamic library `linkerSettings`
- Products derive from the module rows, so a new module is one row with its suite's extra dependencies, or `nil` for none
- Traits enabled by another trait's `enabledTraits` stay out of `traits:`, which names `.defaults` and the traits nothing else turns on
- SwiftPM processes `.xcstrings` and `.xcassets` with no `resources:` row and skips `.xcodeproj` folders, so neither appears in a target row
- `unsafeFlags` refuses a package as a versioned dependency of another, so a published library keeps them out of the targets its products name
- Tools 6.5 adds `defaultSwiftSettings`, `defaultLinkerSettings`, and the `.defaults` placeholder (SE-0540), which replace the by-kind mapping
- SwiftPM compilation caching with a size limit (SE-0547) arrives with the same toolchain, which `TOOLCHAINS` selects ahead of Xcode's

## [02]-[SETTINGS]

`xcrun swiftc -print-supported-features` prints every upcoming and experimental feature the compiler accepts, upcoming ones with the language mode that turns them on:

| [INDEX] | [NEED]                     | [SETTING]                                                                      |
| :-----: | :------------------------- | :----------------------------------------------------------------------------- |
|  [01]   | Swift 7 semantics          | `.enableUpcomingFeature` for each feature `enabled_in` 7                       |
|  [02]   | Lifetime and yield syntax  | `.enableExperimentalFeature("Lifetimes")`, `("CoroutineAccessors")`            |
|  [03]   | Warnings as errors         | `.treatAllWarnings(as: .error)`, `.treatWarning("<Group>", as: .error)`        |
|  [04]   | C-family warnings          | `cSettings` or `cxxSettings` `.treatAllWarnings(as: .error)`, `.enableWarning` |
|  [05]   | Unsafe constructs marked   | `.strictMemorySafety()`                                                        |
|  [06]   | App code on the main actor | `.defaultIsolation(MainActor.self)`                                            |
|  [07]   | Soft-deprecated API        | `.unsafeFlags(["-warn-soft-deprecated"])`                                      |
|  [08]   | Slow type checks           | `-Xfrontend -warn-long-expression-type-checking-scopes -Xfrontend <ms>`        |

- Features `enabled_in` 6 restate Swift 6 mode, so a manifest names only those of the next mode
- `StrictLanguageFeatures` is the group of an unknown or misspelled feature name, so its error stops a typo that would enable nothing
- `LiteralExpressions` in Swift 6.4 refuses string raw values (`case key = "<Key>"`: not supported in a literal expression), so it stays off
- `.enableWarning("all")` and `.enableWarning("extra")` give C targets `-Wall -Wextra` beside their warnings-as-errors setting
- `CLanguageStandard` tops at `.c2x` and `CXXLanguageStandard` at `.cxx2b`, so a C++26 target sets `cxxSettings: [.unsafeFlags(["-std=c++26"])]`
- Swift's Clang importer reads no `cLanguageStandard`, so `swiftSettings` add `-Xcc -std=c2x` beside it, or headers parse as `gnu11`

## [03]-[XCCONFIG]

`XCODE_XCCONFIG_FILE` names an xcconfig that `xcodebuild` lays over every target, package targets included, so it owns the settings a manifest cannot state:

```text
COMPILATION_CACHE_ENABLE_CACHING = YES
COMPILATION_CACHE_LIMIT_SIZE = 4G
ARCHS = arm64
MACOSX_DEPLOYMENT_TARGET = 27.0
SWIFT_OPTIMIZATION_LEVEL[config=Release] = -Osize
MTL_ENABLE_DEBUG_INFO[config=Debug] = INCLUDE_SOURCE
MTL_MATH_MODE[target=<Target>] = RELAXED
```

- App projects set an app xcconfig as each configuration's file, which `#include`s the shared one, so a row sits in one of them alone
- `[config=<Name>]`, `[sdk=<sdk>]`, `[arch=<arch>]`, and `[target=<Target>]` conditions scope a row, and `[target=]` matches a package target's name
- `ARCHS = arm64` matches macOS 27, which runs on Apple silicon alone, where `ARCHS_STANDARD` still lists `x86_64`
- `SWIFT_WARNINGS_AS_ERRORS_GROUPS = <Group> <Group>` is the typed form of `-Werror <Group>` pairs in `OTHER_SWIFT_FLAGS`
- `SWIFT_APPROACHABLE_CONCURRENCY = YES` turns on the approachable concurrency upcoming features in one row
- `PRODUCT_BUNDLE_IDENTIFIER = <prefix>.$(PRODUCT_NAME:rfc1034identifier:lower)` derives each app's identifier from its product name
- SwiftPM gives package targets Debug `-Onone` and `-O0`, so the Debug optimization rows belong to the app xcconfig
- `COMPILATION_CACHE_LIMIT_SIZE` wins over the `org.swift.swift-build` `CompilationCachingDiskSizeLimit` default, so the cap stays in the file
- Cache keys include the build folder path, so hits need one DerivedData path, and a workspace settings file turns no caching on
- Projects in the JSON `project.xcproj` format are formatted by `xcrun xcprojformatter` and read by `apple/xcode-project-format`

## [04]-[WORKSPACE]

Workspaces holding the root package and each app project build every package module once, where separate projects clone and compile packages again:

```sh
xcodebuild build -workspace <workspace> -scheme <Package>-Package -destination 'platform=macOS' -onlyUsePackageVersionsFromResolvedFile
xcodebuild build-for-testing -workspace <workspace> -scheme <Package>-Package -destination 'platform=macOS' -testProductsPath <build>.xctestproducts
xcodebuild test -workspace <workspace> -scheme <Package>-Package -enableAddressSanitizer YES -enableUndefinedBehaviorSanitizer YES
xcodebuild test -workspace <workspace> -scheme <Package>-Package -enableThreadSanitizer YES
```

- `contents.xcworkspacedata` holds one `group:` reference to the package folder and one to each `*.xcodeproj` that depends on it
- Shared `<Package>-Package.xcscheme` under the workspace's `xcshareddata/xcschemes` replaces the generated scheme and names its default test plan
- Scheme build entries and plan `testTargets` list every target, so a generator derives both from the manifest and neither takes a hand edit
- Test plans hold one configuration, as each configuration reruns every test, and sanitizers stay command switches
- Workspace `xcshareddata/swiftpm/Package.resolved` links to the root lock, so `-onlyUsePackageVersionsFromResolvedFile` builds from one lock
- `@testable import` needs `-enable-testing`, which release builds omit, so `swift build -c release --build-tests` refuses it

## [05]-[SWIFTPM]

`--scratch-path <cache>/swiftpm/<package>/.build` keeps each package's build outside its tree, and products sit at `<scratch>/out/Products/<Configuration>`:

```sh
swift build --package-path <package> --scratch-path <cache>/swiftpm/<package>/.build -c release
swift package --package-path <package> --scratch-path <cache>/swiftpm/<package>/.build --experimental-skip-acquiring-lock dump-package
```

- `--show-bin-path` leaves a swift-driver temporary folder behind each call, so scripts derive the products folder from the scratch path
- `--experimental-skip-acquiring-lock` reads a manifest while a build holds the scratch lock

## [06]-[METAL]

`PackagePlugin` hands a build tool plugin no target build settings. Swift Build runs each plugin command with the target's build-setting environment, so the plugin's tool decodes the `MTL_*` rows as `MetalCompiler.xcspec` maps them, each value in lowercase:

| [INDEX] | [SETTING]                 | [VALUES]                  | [FLAGS]                               |
| :-----: | :------------------------ | :------------------------ | :------------------------------------ |
|  [01]   | `MTL_MATH_MODE`           | `RELAXED`, `SAFE`, `FAST` | `-fmetal-math-mode=<value>`           |
|  [02]   | `MTL_MATH_FP32_FUNCTIONS` | `PRECISE`, `FAST`         | `-fmetal-math-fp32-functions=<value>` |
|  [03]   | `MTL_ENABLE_DEBUG_INFO`   | `YES`                     | `-gline-tables-only`                  |
|  [04]   | `MTL_ENABLE_DEBUG_INFO`   | `INCLUDE_SOURCE`          | `-gline-tables-only -frecord-sources` |
|  [05]   | Any of them               | `UseLanguageDefault`      | None                                  |

- Shaders sit in a `Metal/` folder the target excludes, and the plugin compiles it with the `.metal` files of the target's direct C dependencies
- Command output `default.metallib` joins the target's resource bundle, which `makeDefaultLibrary(bundle: .module)` loads
- `--config <package>/<dir>/metal.cfg` holds the flag policy as a clang config file, and flags after it on the command line override it
- `<CFGDIR>` expands to the config file's folder, and `-Xclang -fdepfile-entry=<CFGDIR>/metal.cfg` lists the policy in each dependency file
- `metal` reads `MACOSX_DEPLOYMENT_TARGET` from its environment and derives triple and language revision, so no command passes `-std=metal*`
- No pragma selects FP32 functions (`math_fp32_functions` is refused), so a library sets `MTL_MATH_FP32_FUNCTIONS` or calls `fast::` or `precise::`
- `#pragma METAL fp math_mode(<mode>)` covers arithmetic in its scope, and functions it calls keep the target's mode
- Tools caching `.air` objects key them on the decoded flags and `MACOSX_DEPLOYMENT_TARGET`, so a setting change recompiles
- Line tables enlarge a metallib and slow pipeline creation, so `MTL_ENABLE_DEBUG_INFO` takes a value under `[config=Debug]` alone
- Flags reach `metal` through their owning setting (an `MTL_*` row, a manifest setting, the config file), never an `@file` response file

## [07]-[DISTRIBUTION]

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
