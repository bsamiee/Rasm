# [SWIFT]

SwiftPM packages, Xcode workspace, app projects, Metal compilation, and app signing of Swift projects Nx manages on macOS.

## [01]-[LAYOUT]

Files of the Swift workspace and the one change each owns:

| [INDEX] | [PATH]                                                    | [OWNS]                                                            |
| :-----: | :-------------------------------------------------------- | :---------------------------------------------------------------- |
|  [01]   | `Package.swift`                                           | Every module, app library, suite, remote package, and C setting   |
|  [02]   | `Package.resolved`                                        | Root lock, written by `nx upgrade Rasm-Package` alone             |
|  [03]   | `.config/xcode/xcode.xcconfig`                            | Settings of every Xcode target, package targets included          |
|  [04]   | `.config/xcode/app.xcconfig`                              | App target settings: language, warnings, packaging, signing       |
|  [05]   | `.config/xcode/Rasm.xcworkspace/contents.xcworkspacedata` | Root package and app project references, written by `nx sync`     |
|  [06]   | `.config/xcode/Rasm.xcworkspace/xcshareddata/xcschemes/`  | Scheme `Rasm-Package`, build entries written by `nx sync`         |
|  [07]   | `.config/xcode/Rasm.xcworkspace/xcshareddata/swiftpm/`    | `Package.resolved` symlink to the root lock                       |
|  [08]   | `.config/xcode/Rasm-Package.xctestplan`                   | Test options in `defaultOptions`, `testTargets` written by sync   |
|  [09]   | `.config/xcode/app.entitlements`                          | Hardened-process entitlements every app signs with                |
|  [10]   | `.config/xcode/sparkle-info.plist`                        | Sparkle `Info.plist` keys of Rasad and Relay                      |
|  [11]   | `.config/xcode/sign-server.sh`                            | Embedded server helper signature and its LaunchAgent plist        |
|  [12]   | `.config/metal.cfg`                                       | Metal compiler and analyzer flag policy of every MSL build        |
|  [13]   | `products/**/<App>.xcodeproj/project.xcproj`              | App targets, embedded files, phases, per-app settings, version    |
|  [14]   | `products/**/<App>.xcodeproj/xcshareddata/xcschemes/`     | App launch, test, and archive configurations                      |
|  [15]   | `products/apps/adobe/atelier/Info.plist`                  | Atelier `AutomationServerClaim` and Sparkle keys                  |
|  [16]   | `libs/swift/developer/{MetalShaderPlugin,MetalCompiler}/` | Build tool plugin and driver compiling each target's metallib     |
|  [17]   | `tests/support/swift/{TestSupport,TestingSupport}/`       | Suite fixtures, and Swift Testing traits with view snapshots      |
|  [18]   | `tests/benchmarks/swift/{Package.swift,Package.resolved}` | Package `swift-benchmarks` and its own lock                       |
|  [19]   | `products/developer/nx/swift/analyzer/`                   | Package `NxSwift` building `nx-swift-analyzer`, with its own lock |
|  [20]   | `products/developer/nx/swift/`                            | `@rasm/nx-swift` plugin, executors, and sync generator            |
|  [21]   | `nx.json` `@rasm/nx-swift` options                        | Output path, Metal config, Metal include and header globs         |

Layout rules:
- One root package declares every Swift module, and `libs/swift/<category>/<Target>/` holds each library (`docs/architecture/Swift.md`)
- Apps are library targets at their product folder plus an `.xcodeproj` that links the library product and builds the bundle
- Suites sit at `tests/` plus their subject's path, so `tests/libs/swift/<category>/<Target>/` and `tests/products/macos/relay/`
- C modules keep module maps and API notes in their own folder (`libs/swift/system/DarwinC`, `libs/cpp/graphics/{imaging,shading,vector}`)
- SwiftPM writes under `CACHE_DIR` at `swiftpm/<package>/.build`, and outputs go to `.artifacts/swift/<project>`
- `products/developer/nx/swift/analyzer/.build` holds the published analyzer binary, the one `.build` folder inside the tree

## [02]-[TOOLCHAIN]

Sources of each tool and variable:

| [INDEX] | [SOURCE]                         | [SUPPLIES]                                                                                        |
| :-----: | :------------------------------- | :------------------------------------------------------------------------------------------------ |
|  [01]   | Xcode beta from `xcode-select`   | `swift`, `xcodebuild`, `metal`, `swift format`, `xcprojformatter`, `notarytool`, SDK              |
|  [02]   | Flake slice `workspace` on macOS | `XCODE_XCCONFIG_FILE`, `MACOSX_DEPLOYMENT_TARGET`, `CACHE_DIR`, `ARTIFACTS_DIR`, backtrace values |
|  [03]   | Flake slice `apple`              | `swiftlint`, `app-store-connect`, Sparkle tools (`generate_appcast`), `SDKROOT` from `xcrun`      |
|  [04]   | Flake slice `swift`              | Nothing of its own, it marks shells `default`, `ci-apple`, and `ci-release` as Swift shells       |
|  [05]   | Flake package `editor-tools`     | `clangd`, patched `metal-analyzer`, and `swiftlint`, each with the deployment target set          |
|  [06]   | `TOOLCHAINS`                     | Toolchain bundle selected ahead of Xcode's own, unset in every shell                              |

Nix and SwiftPM ownership:
- Nix supplies no Swift compiler, so Swift, SwiftPM, and the SDK come from the selected Xcode, and `DEVELOPER_DIR` overrides the selection
- `flake.nix` reads `MACOSX_DEPLOYMENT_TARGET` out of `xcode.xcconfig` and exports it, so every compiler, CMake, and SwiftLint follow one value
- `flake.nix` watches `xcode.xcconfig`, so `flakenv` reloads the shell after an edit to it
- `flake.lock` pins SwiftLint, Sparkle tools, and editor tools, and each `Package.resolved` pins Swift packages
- `swift-tools-version` in each manifest equals the Swift release of the selected Xcode, and Swift 6 language mode follows from it
- `nix run .#editor-setup` builds `editor-tools` into `$CACHE_DIR/editor-tools`

## [03]-[MANIFESTS]

Root `Package.swift` declares targets as data under these constants:

| [INDEX] | [CONSTANT]          | [HOLDS]                                                                               |
| :-----: | :------------------ | :------------------------------------------------------------------------------------ |
|  [01]   | `swiftSettings`     | Settings every Swift target takes                                                     |
|  [02]   | `linkerSettings`    | Settings every linking target takes (test, executable, macro, dynamic library)        |
|  [03]   | `cSettings`         | Warning settings of C targets, which `PrivateSPI` repeats in `cxxSettings`            |
|  [04]   | `suiteDependencies` | `TestSupport`, `TestingSupport`, `CustomDump`, `IssueReportingTestSupport`            |
|  [05]   | `catalog`           | One `(.package(...), [products])` row per remote package, grouped by field dividers   |
|  [06]   | `exported`          | `(target, suite)` rows under `[NATIVE]`, `[LIBRARIES]`, `[APPLICATIONS]`, `[SUPPORT]` |
|  [07]   | `darwinExports`     | `DarwinExports`, published as the one `.dynamic` library                              |
|  [08]   | `plugins`           | `MetalShaderPlugin`, a build tool depending on executable `MetalCompiler`             |
|  [09]   | `unexported`        | `PrivateSPI`, `MetalCompiler`, macro `CodingMacros`, and `TestingSupport`             |

Declaration rules:
- Targets name dependencies as strings, and `dependency(_:)` maps a catalog product to `.product(name:package:)` and any other name to a target
- `library(_:_:_:exclude:swift:linker:plugins:)` declares a Swift library with `swiftSettings`, appending target extras
- Suite field `nil` declares no suite, `[]` a suite with `suiteDependencies` alone, and a list the suite's extra dependencies
- `suite(of:_:)` names a suite `<Target>Tests` at `tests/<path>`, so a suite never takes a row of its own
- Products derive from rows: each `exported` target is a `.library` of its name, `DarwinExports` `.dynamic`, each plugin `.plugin`
- Header-only C modules are `.systemLibrary` targets at their module map folder, and `ImagingLayout` compiles `libs/cpp/graphics/imaging`
- Targets with shaders exclude `Metal` and take `plugins: ["MetalShaderPlugin"]`
- App library targets exclude what the app project or another tool builds (`icons`, `server`, `Info.plist`, entry files, helpers)
- `traits:` names `.defaults` and traits nothing else enables, as a trait's own `enabledTraits` turn on the rest

Other manifests:
- `tests/benchmarks/swift/Package.swift` declares one `.executableTarget` per `suites` key at `Benchmarks/<Suite>` plus `BenchmarkSupport`
- Benchmark suites map package names to products (`"Rasm": ["Encoding"]`), and the package reaches root through `path: "../../.."`
- Benchmarks stay a separate package, as scheme `Rasm-Package` builds every executable target of the root package
- `products/developer/nx/swift/analyzer/Package.swift` declares `nx-swift-analyzer` and `AnalyzerTests` over `xcode-project-format`
- Each manifest resolves into the `Package.resolved` beside it, and the workspace lock links to the root one

## [04]-[SETTINGS]

Settings layer from the narrowest owner that reaches every target needing them:

| [INDEX] | [SETTING]                                 | [FILE]                                                     |
| :-----: | :---------------------------------------- | :--------------------------------------------------------- |
|  [01]   | Swift features and warnings, packages     | `swiftSettings` of every manifest                          |
|  [02]   | Swift features and warnings, app targets  | `app.xcconfig` `[WARNINGS]` and `[SWIFT]`                  |
|  [03]   | Linker warnings                           | `linkerSettings` in manifests, `OTHER_LDFLAGS` for apps    |
|  [04]   | C standard and warnings                   | `cLanguageStandard` and `cSettings` in `Package.swift`     |
|  [05]   | Cache, architecture, Release optimization | `xcode.xcconfig`                                           |
|  [06]   | Deployment target                         | `xcode.xcconfig`, restated as `.macOS(.v<N>)` in manifests |
|  [07]   | Metal math and debug info per target      | `xcode.xcconfig` `MTL_*` rows, `[target=<Target>]` scoped  |
|  [08]   | Metal flag policy                         | `.config/metal.cfg`                                        |
|  [09]   | Bundle id, team, signing, Sparkle feed    | `app.xcconfig`                                             |
|  [10]   | One app's plist keys and entitlements     | `build-settings` of its `project.xcproj` target            |
|  [11]   | Test runtime environment                  | `Rasm-Package.xctestplan` `defaultOptions`                 |

Modern settings in force:

| [INDEX] | [SETTING]                                                          | [ENABLES]                                                     |
| :-----: | :----------------------------------------------------------------- | :------------------------------------------------------------ |
|  [01]   | Upcoming features of the next language mode                        | Swift 7 semantics in Swift 6 mode                             |
|  [02]   | Experimental `CoroutineAccessors` and `Lifetimes`                  | `yield` accessors and `@_lifetime` on nonescapable types      |
|  [03]   | `.strictMemorySafety()`, `SWIFT_STRICT_MEMORY_SAFETY`              | Every unsafe construct marked `unsafe`                        |
|  [04]   | `.treatAllWarnings(as: .error)` and `.treatWarning` groups         | `ExplicitSendable`, unstructured throwing tasks as errors     |
|  [05]   | `StrictLanguageFeatures` group as error                            | Misspelled feature names fail instead of enabling nothing     |
|  [06]   | `-warn-soft-deprecated`                                            | Soft-deprecated SDK calls as errors                           |
|  [07]   | `-warn-long-expression-type-checking-scopes 1000`                  | Type-check scopes over 1000 ms as errors                      |
|  [08]   | `.c2x` with `-Xcc -std=c2x`, `-std=c++26` for `PrivateSPI`         | C23 in C targets and Swift's importer, C++26 in ObjC++        |
|  [09]   | `cSettings` `-Wall -Wextra` as errors, `-fatal_warnings` linking   | Every C-family and linker warning fails the build             |
|  [10]   | `SWIFT_APPROACHABLE_CONCURRENCY` in `app.xcconfig`                 | Concurrency features the manifests list by name               |
|  [11]   | `COMPILATION_CACHE_ENABLE_CACHING`, `COMPILATION_CACHE_LIMIT_SIZE` | Compilation cache for every target, capped in the file        |
|  [12]   | `ARCHS = arm64`                                                    | Apple silicon builds alone, where `ARCHS_STANDARD` adds Intel |
|  [13]   | `ENABLE_ENHANCED_SECURITY`, hardened runtime, `app.entitlements`   | Hardened heap, read-only dyld, platform restrictions          |
|  [14]   | `ENABLE_POINTER_AUTHENTICATION = NO`                               | Plain `arm64`, as arm64e stays closed to third-party apps     |
|  [15]   | Test plan `testInteropMode` strict, timeouts, `swiftTestingOnly`   | Swift Testing alone, parallel, with time limits               |
|  [16]   | Test plan `MTL_DEBUG_LAYER`, `MTL_SHADER_VALIDATION_*`             | Metal API and shader validation aborting on a fault           |

Rules the files cannot show:
- Swift settings repeat in each manifest and `app.xcconfig`, and a change edits every copy in one commit
- Root `swiftSettings` alone add `-Xcc -std=c2x`, as only the root package holds C targets
- `app.xcconfig` holds `SWIFT_VERSION` and Debug `-Onone` and `-O0` rows, as SwiftPM gives package targets both already
- `XCODE_XCCONFIG_FILE` lays `xcode.xcconfig` over package targets, and `app.xcconfig` includes it for apps opened outside the shell
- `ALWAYS_SEARCH_USER_PATHS`, `MTL_MATH_MODE`, and `MTL_MATH_FP32_FUNCTIONS` rows depart from xcspec defaults and stay
- `PRODUCT_BUNDLE_IDENTIFIER` derives from `PRODUCT_NAME` in `app.xcconfig`, so projects state no bundle id
- Remote packages take prerelease lower bounds where the newest release is one (Sparkle)

## [05]-[TARGETS]

`@rasm/nx-swift` infers projects on macOS from `Package.swift`, `*.xcodeproj/project.xcproj`, and `*.xcworkspace/contents.xcworkspacedata`:

| [INDEX] | [PROJECT]                   | [ROOT]                           | [TARGETS]                                                          |
| :-----: | :-------------------------- | :------------------------------- | :----------------------------------------------------------------- |
|  [01]   | `Rasm-Package`              | `.config/xcode/Rasm.xcworkspace` | `build`, `check`, `test`, `analyze`, `upgrade`, `clean`            |
|  [02]   | `Relay`, `Rasad`, `Atelier` | App folder                       | `codegen`, `build`, `check`, `install`, `pack`, `upgrade`, `clean` |
|  [03]   | `swift-benchmarks`          | `tests/benchmarks/swift`         | `build`, `check`, `bench`, `upgrade`, `clean`                      |
|  [04]   | `NxSwift`                   | Analyzer package folder          | `build`, `check`, `test`, `upgrade`, `clean`                       |
|  [05]   | C modules                   | Module folder                    | `check` and `fix` through `clang-tidy`                             |
|  [06]   | Swift modules               | Target folder                    | None, as graph nodes for `nx affected`                             |

Inference rules:
- Packages a workspace scheme builds get no `swift build` or `swift test` target, so root modules build and test through `Rasm-Package`
- Xcode targets pass `-onlyUsePackageVersionsFromResolvedFile`, `-skipMacroValidation`, `-skipPackagePluginValidation`, and this Mac's arch
- `nx-swift-analyzer` reads containers, schemes, test plans, archive feeds, and `MARKETING_VERSION` for the plugin
- Plugin builds `nx-swift-analyzer` from source with `swift build` while its package sits in the tree, and runs the shipped binary otherwise
- Sync generator `package-schemes` writes scheme build entries, default plan `testTargets`, and workspace `FileRef` rows from manifests
- Files an app project embeds from another project's outputs (`.artifacts/vite/...`, `libDarwinExports.dylib`) add an implicit dependency
- `project.pbxproj` without a `project.xcproj` beside it fails the graph
- `NX_SWIFT_REQUIRE_PROJECT_GRAPH=true` turns a missing toolchain or analyzer into a graph error in place of a warning

Commands:
- `nx build Rasm-Package` / `nx test Rasm-Package` -> builds or tests every root module, `-c asan` or `-c tsan` adding sanitizers
- `nx test Rasm-Package -- '-only-testing:<Target>/<Suite>/<test>()'` -> runs one test
- `nx check Rasm-Package` / `nx analyze Rasm-Package` -> runs `xcodebuild analyze` or the Metal static analyzer over every shader group
- `nx build <App> -c release` / `nx install <App>` -> archives the app, or archives and installs it, `-c debug` installing a Debug build
- `nx bench swift-benchmarks` -> runs gated benchmarks, `-c update`, `-c smoke`, and `-c stacks` selecting the other modes
- `nx upgrade Rasm-Package` -> moves catalog lower bounds to the newest tags, prereleases included, and runs `swift package update`
- `nx clean Rasm-Package -c cache` -> also deletes the package's scratch folder and Xcode's cloned packages

## [06]-[TESTING]

Suites, fixtures, and runs:
- Suites use Swift Testing alone, as the plan's strict interop mode refuses XCTest
- `TestSupport` holds framework-free fixtures a release benchmark can link, and `TestingSupport` the Swift Testing traits and view snapshots
- Suites needing a Metal 4 GPU take trait `.metal4` from `TestingSupport`
- Test plan `Rasm-Package` holds one configuration, as each configuration reruns every test
- Sanitizers run as `test` configurations `asan` (Address and Undefined Behavior) and `tsan` through `xcodebuild` switches, never as plans
- Results go to `.artifacts/swift/Rasm-Package/results/<scheme>-<plan>[-<configuration>].xcresult`

Benchmarks:
- Suites are `package-benchmark` executables at `tests/benchmarks/swift/Benchmarks/<Suite>/`, with profiles in `BenchmarkSupport`
- `bench` exports histogram samples and gates each suite against committed baselines through the `@rasm/nx` benchmark gate
- Executable targets without `BenchmarkPlugin` become `bench` configurations of mode `executable`, named by target without `Host`

## [07]-[PUBLISHING]

Apps are release projects, and Swift library products are never published:
- `MARKETING_VERSION` in each `project.xcproj` `build-settings` is the version, and `CURRENT_PROJECT_VERSION` reads it
- Version actions write `MARKETING_VERSION` through `nx-swift-analyzer version`, and read the current one from the Sparkle appcast
- Apps sign with `CODE_SIGN_STYLE = Manual` and identity `Apple Development` under team `DEVELOPMENT_TEAM` of `app.xcconfig`
- `sign-server.sh` signs the embedded server as `<bundle id>.<binary>` with `allow-jit`, adding `get-task-allow` outside deployment builds
- `sign-server.sh` writes the server's LaunchAgent plist from its URL in `plugins/shared/tool/.mcp.json`, constrained to the team
- `build -c release` archives into `.artifacts/swift/<App>/archives/<scheme>/`
- `pack` zips the archived app, and `-c release` exports Developer ID, builds a `.dmg`, signs, notarizes, staples, and runs `syspolicy_check`
- Notarization needs `ASC_API_KEY_P8`, `ASC_API_KEY_ID`, and `ASC_API_ISSUER_ID` from Doppler config `release`
- `pack` writes Developer ID export options itself, so no `ExportOptions.plist` exists
- `SPARKLE_FEED_URL` and `SPARKLE_PUBLIC_KEY` in `app.xcconfig` fill `SUFeedURL` and `SUPublicEDKey`, and `infra` reads the feed URL there
- `nx-release-publish` syncs the feed bucket with `rclone` and writes the appcast with `generate_appcast` and `SPARKLE_ED_PRIVATE_KEY`
- `install` copies the archived app to its install path, keeps its dSYM in `.artifacts/swift/<App>/dSYMs`, and restarts its LaunchAgents
- `codegen` writes `AppIcon.icon` into `.artifacts/swift/<App>/` from the project's `icons/mark.svg`
- SwiftPM executables get `install` into `~/.local/bin`, and those holding an `Info.plist` also get `pack`

## [08]-[CHANGES]

Each sequence leaves the tree correct:

Add a Swift library:
1. Create `libs/swift/<category>/<Target>/` with its sources
2. Add `library("<Target>", "<path>", [<dependencies>])` to `exported` under `[LIBRARIES]`, with its suite field
3. Create `tests/libs/swift/<category>/<Target>/` when the suite field is a list
4. Run `nx sync`, which adds the target to scheme `Rasm-Package` and its suite to the test plan

Add a C module:
1. Place the module map and API notes in the module's folder
2. Add a `.systemLibrary` row for headers alone, or a `.target` with `cSettings: cSettings` for compiled sources, under `[NATIVE]`
3. Run `nx sync`

Add a remote package:
1. Add `(.package(url: "<url>", from: "<newest tag>"), [<products>])` to `catalog` under its field divider
2. Name each product in target dependency lists
3. Run `nx upgrade Rasm-Package` to resolve it into `Package.resolved`

Add an app:
1. Add its library target to `exported` under `[APPLICATIONS]` at `products/<category>/<app>`, excluding files only the app builds
2. Write `<App>.xcodeproj/project.xcproj` with `app.xcconfig` for both configurations and a `packages` row pointing at the root
3. Link the library product in `package-product-members`, and set `CODE_SIGN_ENTITLEMENTS` and `INFOPLIST_FILE` to `.config/xcode` files
4. Add a shared scheme under `<App>.xcodeproj/xcshareddata/xcschemes/` with launch and archive configurations
5. Run `nx sync`, which adds the project to the workspace

Change a setting:
1. Find its owner in `[04]-[SETTINGS]`
2. For Swift language settings, edit every manifest and `app.xcconfig` in one commit
3. For the deployment target, edit `xcode.xcconfig` and `.macOS(.v<N>)` of each manifest, then let `flakenv` reload

Upgrade:
1. Run `nx upgrade Rasm-Package`, `nx upgrade swift-benchmarks`, and `nx upgrade NxSwift`
2. Run `nx upgrade <App>` for each app, which relinks its lock and resolves through `xcodebuild`

Add a benchmark suite:
1. Create `tests/benchmarks/swift/Benchmarks/<Suite>Benchmarks/`
2. Add `"<Suite>Benchmarks": ["Rasm": [<products>]]` to `suites`
3. Run `nx bench swift-benchmarks -c update` to record its baseline

## [09]-[TRAPS]

Cases that cost sessions time:
- `swift build` or `swift test` at the root -> compiles every module again without `xcode.xcconfig`, so run Nx targets of `Rasm-Package`
- App `.xcodeproj` opened alone -> clones and compiles every package again, so open `.config/xcode/Rasm.xcworkspace`
- `xcodebuild` outside the Nix shell -> package targets lose cache, arch, and Metal rows, so run inside `flakenv exec`
- Concurrent `xcodebuild` runs on one workspace -> later ones stop at a locked build database, so let Nx run Xcode targets one at a time
- Scheme entries, plan `testTargets`, or workspace `FileRef` edited by hand -> `nx sync` rewrites them, so edit `Package.swift`
- Compilation cache misses -> keys hold the build folder path, so hits need the same DerivedData path
- `LiteralExpressions` enabled -> it refuses string raw values (`case key = "<Key>"`), so it stays off
- C headers parsed as `gnu11` in Swift -> Swift's importer ignores `cLanguageStandard`, so `-Xcc -std=c2x` stays beside it
- C++26 in a manifest -> `CXXLanguageStandard` stops at `.cxx2b`, so `-std=c++26` stays in `unsafeFlags`
- Metal flags in a response file or `Inputs.xcfilelist` -> refused, so flags go through `MTL_*` rows or `metal.cfg`
- `-std=metal*` added -> `metal` derives the revision from `MACOSX_DEPLOYMENT_TARGET`, so no command passes it
- Release metallib line tables -> larger library, slower pipelines, `metal-validate` refusal, so line tables stay `[config=Debug]`
- `MTL_MATH_MODE` or `MTL_MATH_FP32_FUNCTIONS` row deleted -> xcspec defaults give fast math, so both stay `UseLanguageDefault`
- Sanitizer test plans copying the default plan -> sanitizers stay `test` configurations
- `swift build --show-bin-path` in scripts -> each call leaves a swift-driver temporary folder, so derive products from the scratch path
- `.build` inside a package folder other than the analyzer's -> output of a run without `--scratch-path`, so delete it
- `Package.resolved` edited by hand, or the workspace lock replaced by a file -> run `nx upgrade`, which keeps the symlink
- `.product(name:package:)` written in a target -> add the product to its `catalog` row and name it as a string
- Soft-deprecation or type-check scope errors -> replace the call with its successor or split the expression, never suppress
- `project.pbxproj` written -> projects are JSON `project.xcproj`, which `xcrun xcprojformatter` formats
- `LM_SKIP_METADATA_EXTRACTION` set -> hides `WindowControl` App Intents from metadata, so it stays unset
- Bundle id or Debug optimization set in a project -> `app.xcconfig` derives the id and holds Debug rows
