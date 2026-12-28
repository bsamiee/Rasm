# [SWIFT]

SwiftPM packages, the Xcode workspace and app projects, Metal compilation, app signing and delivery, and the Nx targets built from them.

## [01]-[LAYOUT]

Files of the Swift workspace and the change each owns:

| [INDEX] | [PATH]                                                    | [OWNS]                                                                      |
| :-----: | :-------------------------------------------------------- | :-------------------------------------------------------------------------- |
|  [01]   | `Package.swift`                                           | Modules, app library targets, suites, plugins, remote packages, settings    |
|  [02]   | `Package.resolved`                                        | Root lock, written by `nx upgrade` alone                                    |
|  [03]   | `.config/xcode/xcode.xcconfig`                            | Rows every Xcode target takes, package targets included                     |
|  [04]   | `.config/xcode/app.xcconfig`                              | App target rows: Swift, warnings, linking, packaging, signing, Sparkle      |
|  [05]   | `.config/xcode/Rasm.xcworkspace/contents.xcworkspacedata` | Root package and app project references, written by `nx sync`               |
|  [06]   | `.config/xcode/Rasm.xcworkspace/xcshareddata/xcschemes/`  | Scheme `Rasm-Package`, build entries written by `nx sync`                   |
|  [07]   | `.config/xcode/Rasm.xcworkspace/xcshareddata/swiftpm/`    | Workspace `Package.resolved`, a symlink to the root lock                    |
|  [08]   | `.config/xcode/Rasm-Package.xctestplan`                   | Test options in `defaultOptions`, `testTargets` written by `nx sync`        |
|  [09]   | `.config/xcode/app.entitlements`                          | Hardened-process entitlements of apps without entitlements of their own     |
|  [10]   | `.config/xcode/sparkle-info.plist`                        | `Info.plist` of Rasad and Relay                                             |
|  [11]   | `.config/xcode/sign-server.sh`                            | Embedded server signature and its LaunchAgent plist                         |
|  [12]   | `.config/metal.cfg`                                       | Metal compiler and analyzer flags of every MSL build                        |
|  [13]   | `.config/swiftlint.yml`, `.swift-format`                  | SwiftLint lint and analyzer rules, swift-format layout                      |
|  [14]   | `<App>.xcodeproj/project.xcproj`                          | App target, embedded files, build phases, per-app rows, `MARKETING_VERSION` |
|  [15]   | `<App>.xcodeproj/xcshareddata/xcschemes/<App>.xcscheme`   | Launch and archive configurations of one app                                |
|  [16]   | `products/apps/adobe/atelier/Info.plist`                  | Atelier `AutomationServerClaim` and its Sparkle keys                        |
|  [17]   | `libs/swift/graphics/MetalShaderPlugin/`                  | Build tool plugin planning each target's `default.metallib`                 |
|  [18]   | `libs/swift/graphics/MetalCompiler/`                      | Executable compiling the metallib and decoding `MTL_*` rows                 |
|  [19]   | `libs/swift/system/InterfaceDigestPlugin/`                | Build tool plugin writing each linked CMake library's interface digest      |
|  [20]   | `libs/swift/graphics/PresetsPlugin/`                      | Build tool plugin writing the looks and controls of native records as Swift |
|  [21]   | `tests/support/swift/{Fixtures,TestSupport}/`             | Test data, and Swift Testing traits with peers, clocks and view rendering   |
|  [22]   | `tests/benchmarks/swift/{headless,metal}/Package.swift`   | Benchmark packages, each resolving into its own `Package.resolved`          |
|  [23]   | `libs/swift/macos/DarwinExports/Package.swift`            | Dynamic library package with its C header module and suites                 |
|  [24]   | `products/developer/nx/swift/`                            | `@rasm/nx-swift` plugin, executors, version actions, sync generator         |
|  [25]   | `.config/nx.json` `@rasm/nx-swift` options                | Output path and SwiftLint config                                            |

Layout rules:
- Use `docs/architecture/Swift.md` for module categories and target folders
- Apps are a library target at their product folder and an `.xcodeproj` that links its library product and builds the bundle
- Nx passes SwiftPM the compiler’s host triple with the manifest’s macOS version so linked dependencies and tools use the package deployment target
- SwiftPM scratch goes to `$CACHE_DIR/swiftpm/<package path>/.build` for every package
- Benchmark builds with traits write a sibling scratch, `.build-AllocationCounting` for counted runs
- SwiftPM uses its shared `build-cache`. Xcode compilation caching is off. Each project keeps its incremental build state in DerivedData
- Xcode keeps DerivedData and test products under `$CACHE_DIR/xcode/<project>/{DerivedData,Products}`. Nx publishes outputs in `.artifacts/swift/<project>`
- Nx resolves `swift/SourcePackages` under the cache directory from `UserDirectories`. On macOS an absolute `XDG_CACHE_HOME` takes precedence over `~/Library/Caches`

## [02]-[TOOLCHAIN]

Sources of each tool and variable:

| [INDEX] | [SOURCE]                        | [SUPPLIES]                                                                                       |
| :-----: | :------------------------------ | :----------------------------------------------------------------------------------------------- |
|  [01]   | Xcode `xcode-select` selects    | `xcodebuild` and the SwiftPM it embeds, `metal`, `xcprojformatter`, `notarytool`, SDK            |
|  [02]   | Forge `swift` row of `swift`    | Swift toolchain bundle `TOOLCHAINS` and `EXTERNAL_TOOLCHAINS_DIR` select, host libraries patched |
|  [03]   | Environments `base` and `swift` | `CACHE_DIR`, `ARTIFACTS_DIR`, `SWIFT_BACKTRACE`, `NODE_SEA_EXECUTABLE`                           |
|  [04]   | Environment `native-build`      | `XCODE_XCCONFIG_FILE`, `LIBCXX_HEADERS`; Forge `cpp` row: `SDKROOT`, `Package.swift`'s `MACOSX_DEPLOYMENT_TARGET`  |
|  [05]   | Environment `apple`             | Forge's patched `swiftlint` and `metal-analyzer`, `app-store-connect`, `rclone`, Sparkle tools   |
|  [06]   | Shell `default` `editorTools`   | `clangd`, Forge's patched `metal-analyzer` and `swiftlint`, run with the shell environment       |

On macOS the default shell includes `apple`, a shell of its own with Swift, C++ and TypeScript tools.
- `swift`, `swift format`, and compilers `xcodebuild` runs come from the toolchain bundle, and other Swift tools go in environment `apple`
- `flake.lock` pins SwiftLint, Sparkle tools, `app-store-connect`, and `metal-analyzer` through Forge
- Shell `default` links its `editorTools` at `.cache/editor-tools` on activation, where editors outside any shell run them

Xcode and SwiftPM ownership:
- Select the newest Xcode, including betas, for its SDK and embedded SwiftPM. Match `swift-tools-version` to the SwiftPM that loads each manifest
- Xcode loads the root manifest with its embedded SwiftPM, including when an external toolchain compiles the sources
- Standalone SwiftPM loads the benchmark, support, and `DarwinExports` manifests with the selected toolchain bundle
- Each `Package.resolved` pins Swift packages, and no Nix input reaches them
- Forge's `cpp` row reads `MACOSX_DEPLOYMENT_TARGET` from `Package.swift` for compilers, CMake, `metal`, and SwiftLint

## [03]-[MANIFESTS]

Root `Package.swift` declares targets as data under these constants:

| [INDEX] | [CONSTANT]              | [HOLDS]                                                                                   |
| :-----: | :---------------------- | :---------------------------------------------------------------------------------------- |
|  [01]   | `cDialect`              | C standard of C targets and of the Clang importer                                         |
|  [02]   | `languageSwiftSettings` | Shared Swift features, diagnostics and Clang importer flags                               |
|  [03]   | `suiteSwiftSettings`    | `languageSwiftSettings` and the expression scope limit for suites and `TestSupport`       |
|  [04]   | `resourceSwiftSettings` | `languageSwiftSettings`, the library expression scope limit and `UntypedThrows` as an error |
|  [05]   | `swiftSettings`         | `resourceSwiftSettings` and `-warn-soft-deprecated` for targets without resource accessors |
|  [06]   | `linkerSettings`        | Linker settings of every linking target (suite, executable, macro, dynamic library)       |
|  [07]   | `disabledClangWarnings` | Clang groups `-Weverything` leaves out                                                    |
|  [08]   | `cSettings`             | `-Weverything` as errors without `disabledClangWarnings`, for C and Objective-C sources   |
|  [09]   | `cxxSettings`           | `cSettings` warnings for C++ and Objective-C++ sources                                    |
|  [10]   | `layoutSettings`        | `cxxSettings` of the native graphics targets, over the libc++ headers of the CMake builds |
|  [11]   | `suiteDependencies`     | Fixtures, traits, and assertion packages every suite links                                |
|  [12]   | `catalog`               | Remote dependencies with their products, grouped by capability                            |
|  [13]   | `exported`              | `(target, suite)` rows grouped by field                                                   |
|  [14]   | `suites(of:at:_:)`      | Test targets of exported modules, GPU cases in a target of their own                      |
|  [15]   | `layouts`               | C modules published as products                                                           |
|  [16]   | `plugins`               | `MetalShaderPlugin` with its executable `MetalCompiler`, and plugins writing Swift source |
|  [17]   | `internalTargets`       | Build tools, native targets and test support without a published product                  |

Declaration rules:
- Targets name dependencies as strings, and `dependency(_:)` maps a `catalog` product to `.product(name:package:)` and any other name to a target
- Targets declare every module their sources import and every native module their shaders include, as `MetalShaderPlugin` reads direct dependencies
- Targets extending settings pass `swift: <settings constant> + [<setting>]`
- Suite field `nil` declares no suite. Use `[]` to link the target under test and `suiteDependencies`, or list extra dependencies
- `Suite([<dependencies>], metal: [<dependencies>])` adds a Metal suite with its own extra dependencies
- `suites(of:at:_:)` derives `<Target>Tests` at `tests/` or a stated folder and `<Target>MetalTests` in `Metal/`, linking `Metal`
- Products derive from rows: `exported` and `layouts` targets become `.library` and plugins `.plugin`
- App library targets pass `packageAccess: false`
- Shader targets take `plugins: ["MetalShaderPlugin"]`. A target with shaders of its own holds them in `Metal/` and excludes `Metal`
- `InterfaceDigestPlugin` computes each dynamic library’s expected digest from its public headers and the local includes they reach. Pass it to the resolver before reading the function table
- `PresetsPlugin` gives a target the looks its C modules state in JSON, as `<record>.<look>` and the list `<record>.presets`. A module comes from the lowest target that depends on it
- On a C++ target the plugin writes `limits.cpp`, the ranges its headers state, which its plans refuse by
- It also gives each annotated C record without a pointer `NativeRecord` of `Rendering`, and one with a pointer `ListedRecord`. `<record>.parameter(\.<member>)` holds the range, unit and meaning its header states
- Lowering a record holds its numbers to those ranges, and `refusals` of a record, an effect or a chain names each one that was outside. A native plan refuses them, so an effect hands it `record.held`
- App library targets exclude what the app project or another tool builds (`icons`, `server`, `Info.plist`, entry files, helpers)
- Remote requirements take `from:` or `.upToNextMinor(from:)`, the forms `upgrade` moves, and `exact:` and `revision:` pins stay where they are
- Pins at `revision:` hold an upstream fix no tag carries, and return to `from:` at the first tag holding it
- `traits:` names `.defaults` and each trait no other trait enables through its own `enabledTraits`
- Manifests state no SwiftPM default: `.xcodeproj` folders, `.xcstrings` and `.xcassets` resources, and empty dependency lists take no row

Packages outside root:
- Root depends on no package by path, and packages outside it reach root through `.package(path:)`
- SwiftPM names a path package by its folder, so manifests derive `workspaceIdentity` from the checkout folder, less a final `.git`
- `DarwinExports` links root product `VisionRecognition` into the dynamic library `@rasm/darwin` loads
- `DarwinExports` holds its Swift target in `Exports/` and its Clang module in `include/`, so neither root encloses the other
- `DarwinExports` sets its own Release `-Osize`, as `swift build` reads no xcconfig
- `DarwinExportsVisionTests` links `Vision` and holds each case running recognition, and `DarwinExportsTests` holds every other case
- Both suites declare their own fixtures, as `swift build` compiles a test target another suite depends on

Benchmark manifests:
- `tests/support/swift/BenchmarkSupport` shares measurement code across benchmark packages
- `swift-headless-benchmarks` declares one `BenchmarkPlugin` executable per `suites` entry. All Metal suites share `MetalBenchmarks`
- Benchmark executables sit at `Benchmarks/<Suite>`
- Benchmark manifests declare each remote package whose products a suite names
- Omitted target settings inherit package defaults. Insert them into an explicit list with `.defaults`
- Explicit target settings without `.defaults` replace inherited settings, including with an empty list
- Benchmarks stay outside the root package, as scheme `Rasm-Package` builds every executable target of the root package

## [04]-[SETTINGS]

Each setting has one owning file:

| [INDEX] | [SETTING]                                                     | [FILE]                                                           |
| :-----: | :------------------------------------------------------------ | :--------------------------------------------------------------- |
|  [01]   | Swift features and warnings of packages                       | Manifest `swiftSettings`, or `defaultSwiftSettings` at tools 6.5 |
|  [02]   | Swift features and warnings of app targets                    | `app.xcconfig` `[WARNINGS]` and `[SWIFT]`                        |
|  [03]   | Linker warnings                                               | `linkerSettings` in manifests, `OTHER_LDFLAGS` for apps          |
|  [04]   | C and C++ standards, C-family warnings                        | `Package.swift` `cDialect`, `cSettings`, `cxxSettings`           |
|  [05]   | Compilation cache, prefix mapping, architecture, Release size | `xcode.xcconfig`                                                 |
|  [06]   | Deployment target of Xcode targets                            | `xcode.xcconfig`                                                 |
|  [07]   | Deployment target of SwiftPM packages                         | `.macOS(.v<N>)` of each manifest                                 |
|  [08]   | Metal math, optimization and debug info                       | `xcode.xcconfig` `MTL_*` rows, `[target=<Target>]` scoped        |
|  [09]   | Metal compiler and analyzer flags                             | `.config/metal.cfg`                                              |
|  [10]   | Debug optimization, bundle id, signing, Sparkle               | `app.xcconfig`                                                   |
|  [11]   | Plist keys and entitlements path of one app                   | Target `build-settings` of its `project.xcproj`                  |
|  [12]   | Version of one app                                            | Project `build-settings` `MARKETING_VERSION` of `project.xcproj` |
|  [13]   | Test runtime environment and execution                        | `defaultOptions` in each `.xctestplan`                          |
|  [14]   | Metal paths Nx and hk read                                    | `.config/nx.json` `@rasm/nx-metal` options                       |

Swift and linker settings in force, each set in manifests and mirrored by its `app.xcconfig` row:

| [INDEX] | [MANIFEST]                                   | [APP_XCCONFIG]                                       | [ENABLES]                         |
| :-----: | :------------------------------------------- | :--------------------------------------------------- | :-------------------------------- |
|  [01]   | `ExistentialAny`                             | `SWIFT_UPCOMING_FEATURE_EXISTENTIAL_ANY`             | `any` on each existential type    |
|  [02]   | `ImmutableWeakCaptures`                      | `OTHER_SWIFT_FLAGS`                                  | Immutable `weak` captures         |
|  [03]   | `InternalImportsByDefault`                   | `SWIFT_UPCOMING_FEATURE_INTERNAL_IMPORTS_BY_DEFAULT` | `internal` imports by default     |
|  [04]   | `MemberImportVisibility`                     | `SWIFT_UPCOMING_FEATURE_MEMBER_IMPORT_VISIBILITY`    | Members of imported modules alone |
|  [05]   | `InferIsolatedConformances`                  | `SWIFT_APPROACHABLE_CONCURRENCY`                     | Isolated conformances inferred    |
|  [06]   | `NonisolatedNonsendingByDefault`             | `SWIFT_APPROACHABLE_CONCURRENCY`                     | Async calls on the caller's actor |
|  [07]   | `Lifetimes`                                  | `OTHER_SWIFT_FLAGS`                                  | Lifetime dependencies             |
|  [08]   | `LiteralExpressions`                         | `OTHER_SWIFT_FLAGS`                                  | Arithmetic in raw values          |
|  [09]   | `.strictMemorySafety()`                      | `SWIFT_STRICT_MEMORY_SAFETY`                         | Unsafe constructs marked `unsafe` |
|  [10]   | `.treatAllWarnings(as: .error)`              | `SWIFT_TREAT_WARNINGS_AS_ERRORS`                     | Every Swift warning fails         |
|  [11]   | `.treatWarning(<group>, as: .error)`         | `SWIFT_WARNINGS_AS_ERRORS_GROUPS`                    | Off-by-default groups as errors   |
|  [12]   | `-warn-soft-deprecated`                      | `OTHER_SWIFT_FLAGS`                                  | Future SDK deprecation warnings   |
|  [13]   | `-warn-long-expression-type-checking-scopes` | `OTHER_SWIFT_FLAGS`                                  | Slow type-check scopes fail       |
|  [14]   | `-fatal_warnings`                            | `OTHER_LDFLAGS`                                      | Every linker warning fails        |
|  [15]   | C `.treatAllWarnings(as: .error)`            | `GCC_TREAT_WARNINGS_AS_ERRORS`                       | Every C-family warning fails      |

`languageSwiftSettings` treats `ExplicitSendable`, `NoUseUnstructuredThrowingTask` and `StrictLanguageFeatures` as errors. Suites and `TestSupport` omit `UntypedThrows` because Swift Testing code throws untyped.

The root package raises the expression scope limit from 1,000 to 10,000 for suites and `TestSupport` to cover the code `#expect` and `#require` generate. Both macros take a comparison as written. The standalone `DarwinExports` suites keep the 1,000 limit.

The Swift importer and the compiled layout targets resolve headers from the same include root. `Package.swift` derives it from the package directory. App targets inherit the corresponding `HEADER_SEARCH_PATHS` from `app.xcconfig`. The native graphics targets take `layoutSettings`. Their headers use Clang’s nullability extension to share annotated declarations with Swift, so these targets opt out of the diagnostic for the extension itself. Clang still diagnoses missing and contradictory annotations.

Those targets compile the plans CMake compiles too, so `LIBCXX_HEADERS` gives them the same libc++ headers over the system library, as `xcode.cmake` does. They read their headers as text. A module of C++26 headers loses names one header takes through another, and calls hexadecimal floats an extension.

The package passes `-no-parallel-scan` to the Swift frontend. Each invocation scans its Clang dependencies serially because concurrent module queries can abort while writing to the in-process module cache. Independent targets and compilation jobs still run in parallel.

Root targets with Swift Build resource accessors omit `-warn-soft-deprecated` because the generated Foundation calls trigger future deprecations. `TestSupport` and suites without declared resources add the flag to `suiteSwiftSettings`.

Package, build, and test settings in force:

| [INDEX] | [SETTING]                                        | [FILE]                    | [ENABLES]                                                |
| :-----: | :----------------------------------------------- | :------------------------ | :------------------------------------------------------- |
|  [01]   | `.defaultIsolation(MainActor.self)`              | `Package.swift`           | Main-actor default for `Inspector` and `Relay`           |
|  [02]   | `-std=c2y`, `-Xcc -std=c2y`, `-std=c++2d`        | `Package.swift`           | C2y for C and Swift imports, C++2d for C++ and ObjC++     |
|  [03]   | Trait `Experimental`                             | `Package.swift`           | OpenTelemetry conventions still in development           |
|  [04]   | `COMPILATION_CACHE_*`, `*_PREFIX_MAPPING*`       | `xcode.xcconfig`          | Cache location and path mappings when enabled             |
|  [05]   | `CLANG_DISABLE_CXX_MODULES = NO`                 | `xcode.xcconfig`          | Clang modules in Objective-C++ as in C and Objective-C   |
|  [06]   | `ARCHS = arm64`                                  | `xcode.xcconfig`          | Apple silicon alone, where `ARCHS_STANDARD` adds Intel   |
|  [07]   | `SWIFT_OPTIMIZATION_LEVEL[config=Release]`       | `xcode.xcconfig`          | Size-optimized Release builds of every Xcode target      |
|  [08]   | `SWIFT_COMPILATION_MODE`, `SWIFT_CROSS_MODULE_*` | `xcode` and `app` configs | Whole-module external and Release, cross-module apps     |
|  [09]   | `MTL_ENABLE_DEBUG_INFO[config=Debug]`            | `xcode.xcconfig`          | Line tables and sources in Debug metallibs alone         |
|  [10]   | `ENABLE_ENHANCED_SECURITY`, `app.entitlements`   | `app.xcconfig`            | Hardened heap, read-only dyld, platform restrictions     |
|  [11]   | `ENABLE_POINTER_AUTHENTICATION = NO`             | `app.xcconfig`            | Plain `arm64`, as arm64e stays closed to outside apps    |
|  [12]   | `project.xcproj` in place of `project.pbxproj`   | App projects              | Project files `xcprojformatter` formats and Nx reads     |
|  [13]   | `testInteropMode`                                | Both test plans           | Strict Swift Testing and XCTest interoperability         |
|  [14]   | `defaultTestExecutionTimeAllowance`              | Both test plans           | 60 seconds for a test, where Xcode allows 600            |
|  [15]   | `codeCoverage` off                               | Both test plans           | Plain builds without the coverage plans turn on          |
|  [16]   | `MTL_DEBUG_LAYER`, `MTL_SHADER_VALIDATION_*`     | Metal host plan           | Shader faults abort opted-in pipelines                   |
|  [17]   | Alpha analyzer checkers, `-analyzer-werror`      | `.config/metal.cfg`       | Every MSL analyzer finding fails the check               |
|  [18]   | `CLANG_ANALYZER_OTHER_FLAGS`                     | `xcode.xcconfig`          | Analyzer findings fail the check, which warm runs repeat |

`Rasm-Package-Metal.xctestplan` enables shader validation for pipelines that opt in. `PipelineLibrary` sets `MTL4PipelineOptions.shaderValidation` to `.enabled` before compilation. Read `shaderValidation` on the compiled pipeline for the effective state.

Layering rules:
- Swift and linker settings repeat in each manifest and `app.xcconfig`, and a change edits every copy in one commit
- Manifests whose targets reach C modules (root, `DarwinExports`, benchmark packages) and `app.xcconfig` add `-Xcc -std=c2y` for the Clang importer
- `app.xcconfig` holds `SWIFT_VERSION` and the Debug `-Onone` and `-O0` rows, as SwiftPM sets them for package targets
- `XCODE_XCCONFIG_FILE` lays `xcode.xcconfig` over every target, package targets included, above project settings
- `app.xcconfig` includes `xcode.xcconfig`, so apps opened outside the shell build with the same rows
- `PRODUCT_BUNDLE_IDENTIFIER` derives from `PRODUCT_NAME` in `app.xcconfig`. Extensions use `<App>.<Extension>`, giving `app.rasm.<app>.<extension>`

Metal compilation:
- `MetalShaderPlugin` declares local, generated, and directly owned native shader inputs in a build command that produces `default.metallib`
- `MetalShaderPlugin` excludes native kernels already compiled into a Swift dependency's metallib. It knows such a dependency by its `Metal/` folder or its use of `shaderInterfaceDigest`
- `MetalShaderPlugin` digests imported native module headers, stamps `layout_<digest>` into the metallib, and writes `shaderInterfaceDigest`
- Shaders of another package that uses `MetalShaderPlugin` include `graphics/...` and `view.h` as ours do, and compile with our `metal.cfg` unless that package holds `.config/metal.cfg`
- Pass `ShaderBundle(.module, digest: shaderInterfaceDigest)` as `bundle:`. `PipelineLibrary` refuses a metallib built from other headers
- State the digest of a library loaded elsewhere in `PipelineLibrary(device:library:digest:)`, or none for one without a `layout_` function
- SwiftPM tracks declared inputs to the whole build command. Compiler dependency files narrow recompilation within it to affected AIR objects
- `MetalCompiler` compiles shader units concurrently under a shared slot lock capped at half the active processor count
- `MetalCompiler` shares a precompiled `textures.pcm` module and content-addressed AIR cache across checkouts under the first available location among `METAL_AIR_CACHE_DIR`, `CCHROOT` and the temporary directory
- `MetalCompiler` applies `MTL_*` overrides after `metal.cfg`. Debug source recording reaches both AIR compilation and metallib linking
- `MTL_OPTIMIZATION_LEVEL[target=*_Effects] = s` selects `-Os` for the Effects shaders
- Exclude `Metal/` from target sources so the build command owns the shader library
- Metal selects its language revision from the deployment target

## [05]-[TARGETS]

`@rasm/nx-swift` infers projects from `Package.swift`, `*.xcodeproj/project.xcproj`, and `*.xcworkspace/contents.xcworkspacedata`:

| [INDEX] | [PROJECT]             | [ROOT]                           | [TARGETS]                                                          |
| :-----: | :-------------------- | :------------------------------- | :----------------------------------------------------------------- |
|  [01]   | `Rasm-Package`        | `.config/xcode/Rasm.xcworkspace` | `build`, `check`, `build-for-testing`, `test`, `upgrade`, `clean`  |
|  [02]   | App projects          | App folder                       | `codegen`, `build`, `check`, `install`, `archive`, `pack`, `clean` |
|  [03]   | Suites with a host    | Suite folder                     | `test-host`, with `metadata.host` `metal` or `vision`              |
|  [04]   | Benchmark packages    | Package folder                   | `check`, `upgrade`, `clean`                                        |
|  [05]   | Benchmark executables | Target folder                    | `build`, `bench`, with `metadata.host` `metal` when Metal-bound    |
|  [06]   | C and ObjC++ modules  | Module folder                    | `check` and `fix` through `clang-tidy`                             |
|  [07]   | Swift modules         | Module folder                    | `check` through `swiftlint analyze`                                |
|  [08]   | `DarwinExports`       | Package folder                   | `build`, `check`, `test`, `upgrade`, `clean`                       |
|  [09]   | Other modules         | Target folder                    | None, as graph nodes for `nx affected`                             |

Inference rules:
- Root package projects merge into `Rasm-Package`, and packages a workspace scheme builds get no `swift build` or `swift test` target
- Xcode targets pass `-onlyUsePackageVersionsFromResolvedFile`, `-skipMacroValidation`, `-skipPackagePluginValidation`, and this Mac's arch
- App `build` defaults to the scheme's launch configuration, and `release` builds Release without archiving
- `archive` writes each scheme's `.xcarchive` for `pack` to consume
- Executors lock each DerivedData, package checkout and test product path named in the `xcodebuild` invocation
- Xcode and benchmark `build` run uncached, as their products stay in the incremental state of `xcodebuild` and SwiftPM
- `check` analyzes in the DerivedData of `build`, where `Logs/<configuration>.log` keeps the newest compiler invocation of each module for SwiftLint
- Xcode prints compiler calls only during compilation. `-showBuildSettingsForIndex` omits package modules
- `Rasm-Package:check` joins that analysis with SwiftLint for each module, including app libraries. Edits reach every dependent module
- Analyze only sources the app target compiles itself (`RelayMain.swift`). Xcode copies and signs all embedded files for this analysis
- Module checks take one slot each, as SwiftLint analyzes a module in one thread that caches gigabytes of syntax trees
- SwiftLint merges compiler records after each successful run. Missing inputs prompt incremental analysis, then a full run in private DerivedData
- Incomplete compiler records after the full run fail the check
- `test` builds and runs its test products in one cached task, and `build-for-testing` builds them once for the suites with a host
- Build tool plugins count as dependencies of the targets using them, with each file their sources name by a path in the package
- Targets holding `.metal` sources hash the version of `metal`
- Paths in script phases, build rules, and their file lists count as inputs of the app
- Archived apps are release projects that take `attach`, and apps with a Sparkle feed take `nx-release-publish`
- Hosts without Xcode infer no Apple project, as `swift package dump-package` alone names the modules an app reaches
- `xcode-project.ts` reads project files, schemes, test plans, xcconfig layers, `SUFeedURL`, and `MARKETING_VERSION` for the plugin
- Sync generator `package-schemes` writes scheme build entries, default plan `testTargets`, and workspace `FileRef` rows from manifests
- Scheme entries build test support alone for testing, as a suite's dependencies bring in what it tests
- Targets of `Rasm-Package` name that generator, so a Mac updates its files ahead of each target reading them
- Embedding `.artifacts/vite/...` or `libDarwinExports.dylib` adds an implicit dependency on its producer
- Producers run `build` and `codegen` before the app runs `build`, `install` or `archive`
- Package `build` defaults to release where `package.json` `files` publishes a product or a product is a dynamic library, which dependents receive
- Package `build` caches each product file with its dSYM, bundles, and frameworks where every product is an executable or dynamic library
- Other packages build uncached, and their `check` caches the diagnostics of that build, or of a debug build with suites where a package has any
- C modules in a folder holding `CMakeLists.txt` (`libs/cpp/graphics/*`) take their checks from that C++ project
- Manifest executable products get `install` into `~/.local/bin` and `pack` when they have an `Info.plist`
- Suites and benchmarks linking `Metal` or `MetalFX`, and benchmarks depending on a target holding `.metal` sources, take `metadata.host` `metal`
- Other suites and benchmarks linking `Vision` take `metadata.host` `vision`, as Vision selects its own compute device
- `test` skips each suite with a host, through `-skip-testing` or `swift test --skip`, and reads no suite only a hosted plan lists
- `project.pbxproj` without a `project.xcproj` beside it fails the graph
- Packages needing a newer SwiftPM than the selected toolchain stay out of the graph with a warning

Commands:
- `hk check --all --glob '**/*.swift'` -> applies SwiftLint fixes, formats Swift files and reports remaining issues
- `nx build Rasm-Package` -> compiles the library and tool targets of the root package
- `nx test Rasm-Package` -> runs the root test plan, with optional `-c asan` or `-c tsan`
- `nx test Rasm-Package -- '-only-testing:<Target>/<Suite>/<test>()'` -> runs one test
- `nx test-host <Target>MetalTests` -> runs GPU cases uncached through plan `Rasm-Package-Metal`
- `nx test-host DarwinExportsVisionTests` -> runs text and document recognition uncached
- Runs of a test plan end after 600 seconds, as one blocked test holds its whole suite, and sanitizer runs end by the allowance of each test
- Runs whose test process ends early start again with each test alone, which names the test, fails the check and keeps every other result
- `nx check <container>` -> analyzes each scheme, then runs the `check` of each Swift module
- `nx build <App>` / `nx archive <App>` -> builds the launch configuration, or archives into `.artifacts/swift/<App>/archives/<scheme>/`
- `nx install <App>` -> stages an app and symbols using intermediates in `.artifacts/swift/<App>/installation/<scheme>/<configuration>`
- `nx install <App> -c debug` -> stages an unstripped Debug app
- `nx bench <benchmark target>` -> compares one suite with the merge base of HEAD. Use `docs/benchmarks/swift.md` for benchmark configurations
- `nx upgrade Rasm-Package` -> moves catalog lower bounds to the newest tags, prereleases included, and runs `swift package update`
- Its upgrade then relinks the workspace lock to the root lock and resolves through `xcodebuild`
- `nx clean Rasm-Package` -> clears SwiftPM build artifacts except checkouts and runs one `xcodebuild clean` across workspace schemes
- `nx clean <project> -c cache` -> also resets each SwiftPM scratch, and on `Rasm-Package` deletes the Xcode cache folders

## [06]-[TESTING]

Suites, fixtures, and runs:
- Suites use Swift Testing alone, as the plan's strict interop mode refuses XCTest
- The root package exports `Fixtures` without a `Testing` dependency so benchmarks can use the same data as tests. `TestSupport` stays internal
- `.temporaryFolder` and `.socketFolder` give each case its own folder, available through `try TemporaryFolder.current`
- `CaseResource.provide` owns setup and cleanup. The `Scoped` trait exposes the resource through `current` for the case's lifetime
- `TestClock` advances registered sleeps and `ImmediateClock` skips them. `HeldClock` calls `pause` only for a positive remaining delay
- `ManualExecutor.runUntilIdle()` drains queued jobs. `release()` forwards pending and future jobs to the global executor
- `withService` starts the body when the service signals readiness and throws `ServiceEndedEarly` if the service returns first
- Use `LinePeer` to talk to the service over a real connection
- GPU cases go in `<Target>MetalTests`, which plan `Rasm-Package-Metal` lists and the default plan leaves out
- Plans list whole targets
- Use `.gpu` for a Metal 4 device and `.gpu(_:isMet:)` for another requirement. Cases fail on a device without it
- Cases in one process share the device and queue through `try GPU.current`. Build arguments and expected values without acquiring a device
- `MachineLock` serializes each `.gpu` case across processes, including each argument of a parameterized test
- After a crash, the next holder awaits an empty GPU command unless the Mac restarted
- Establish shader loop bounds on the CPU before submission
- Run cases that can hang or crash in a child with `await #expect(processExitsWith: .success) { try await GPU.provide(.metal4) { gpu in … } }`
- Use the `gpu` argument in the child. The parent's task-local `GPU.current` stays in the parent
- Use `Watchdog(limit:).run { … }` inside the child for blocking work. On expiry it records an issue and terminates the process
- Derive rejected inputs from the public bounds. Include the nearest values on both sides and any nonfinite values the operation must reject
- Default cases pass Imaging a `CIContext` with `.useSoftwareRenderer`, as its own contexts take the system device
- Test plan `Rasm-Package` holds one configuration, as each configuration reruns every test
- Sanitizers run as `test` configurations `asan` (Address and Undefined Behavior) and `tsan` via `xcodebuild` switches, allowing 600 seconds per test
- Nx stages results in `$CACHE_DIR/xcode/<project>/Results` and publishes each run in `.artifacts/swift/<project>/results/<scheme>-<plan>[-<suite>][-<configuration>]/`
- Open `1.xcresult` for the original run. After a process crash, numbered bundles keep later attempts alongside it. The original failure still fails the run
- Use `docs/benchmarks/swift.md` for Swift benchmarks

## [07]-[PUBLISHING]

Use `swift:build` for SwiftPM rules on packages clients take by version.

Apps are release projects:
- `MARKETING_VERSION` in project `build-settings` of each `project.xcproj` is the version, and `CURRENT_PROJECT_VERSION` reads it
- Version actions write `MARKETING_VERSION` into project `build-settings`, and read the current version from the Sparkle appcast
- Apps sign with `CODE_SIGN_STYLE = Manual` and the SDK's `Apple Development` identity under `DEVELOPMENT_TEAM` of `app.xcconfig`
- `sign-server.sh` signs the embedded server as `<bundle id>.<binary>` with `allow-jit`, adding `get-task-allow` outside deployment builds
- `sign-server.sh` writes the server's LaunchAgent plist from its URL in the `.mcp.json` its script phase lists, constrained to the team
- `pack` zips the archived app, and `-c release` exports Developer ID, builds a `.dmg`, notarizes, staples, and runs `syspolicy_check`
- `pack` writes Developer ID export options itself, so option `exportOptions` stays unset and no `ExportOptions.plist` exists
- Release packaging requires `ASC_API_KEY_P8`, `ASC_API_KEY_ID`, and `ASC_API_ISSUER_ID` from Doppler config `release`
- `SPARKLE_FEED_URL` and `SPARKLE_PUBLIC_KEY` in `app.xcconfig` fill `SUFeedURL` and `SUPublicEDKey`, and `infra` reads the feed URL there
- `nx-release-publish` syncs the rclone remote `SPARKLE_REMOTE` and writes the appcast with `generate_appcast` and `SPARKLE_ED_PRIVATE_KEY`
- `infra` writes `SPARKLE_REMOTE` and the `RCLONE_S3_*` values of the feed bucket to Doppler config `release`
- [Release](Workflows.md#02-release) signs and notarizes apps on a GitHub macOS runner
- `install` copies the app to its `INSTALL_PATH`, keeps its dSYM in `.artifacts/swift/<App>/dSYMs`, and opens it in the background
- `install` restarts each LaunchAgent the app registers through `SMAppService`, and names each app LaunchServices still runs from the replaced bundle

## [08]-[CHANGES]

Add a library:
1. Create `libs/swift/<category>/<Target>/` with its sources
2. Add `library("<Target>", "<path>", [<dependencies>])` to `exported` under its category, with suite field `nil`, `[]`, or a list
3. Create the suite folder at `tests/` joined with the target's path when the suite field is not `nil`
4. Run `nx sync`, which adds the target to scheme `Rasm-Package`, its suite to the test plan, and the workspace references

Add shaders to a target:
1. Place `.metal` sources in the target's `Metal/` folder
2. Add `exclude: ["Metal"]` and `plugins: ["MetalShaderPlugin"]` to its `library(...)` call
3. Scope math or debug rows to it in `xcode.xcconfig` as `MTL_<SETTING>[target=*_<Module>]` where it departs from `UseLanguageDefault`
4. Run `nx sync`

Add an effect from another package:
1. Give the target `Effects` as a dependency, `exclude: ["Metal"]` and `plugins: [.plugin(name: "MetalShaderPlugin", package: "Rasm")]`
2. Write the effect in one file of `Metal/`: `#include "view.h"`, a record, its function `drawn(record, site)`, `INSTANTIATE_EFFECT(record)` for textures and `INSTANTIATE_VIEW(record)` for views
3. State the record as a Swift struct of the same name and layout, and return `EffectDraw(record, in: ShaderBundle(.module, digest: shaderInterfaceDigest))` from a `DrawnEffect`
4. Take a `Varying` where a field may drive a number, and pass its `members(at:)` as `members:`

Add a C module:
1. For a compiled `.target`, use `include/` or set `publicHeadersPath` to the public header root. Give a `.systemLibrary` the directory that contains its map
2. Use SwiftPM’s generated map for a conventional layout. Write a map at the header root for selective membership, submodules or a system library. Put any `<Module>.apinotes` beside it
3. Add the row to `layouts` where a public Swift signature names its types, else to `internalTargets` under `[NATIVE]`
4. Declare the module as a direct dependency of each target that imports its types
5. Run `nx sync`

Add an app:
1. Add its library target at `products/<category>/<app>` to `exported` under `[APPLICATIONS]` with `packageAccess: false`
2. Exclude files only the app builds from that target
3. Write `<App>.xcodeproj/project.xcproj` with `app.xcconfig` for both configurations and a `packages` row pointing at the root
4. Link the library product in `package-product-members`, and set `CODE_SIGN_ENTITLEMENTS` and `INFOPLIST_FILE` in target `build-settings`
5. Set `MARKETING_VERSION` in project `build-settings`
6. Add the app icon master and its resources row, following `docs/Icons.md`
7. Add a shared scheme under `<App>.xcodeproj/xcshareddata/xcschemes/` with launch and archive configurations
8. Run `nx sync`, which adds the project to the workspace

Add an app extension:
1. Add a library target at `products/<category>/<app>/<Extension>` to `exported` with `packageAccess: false`, excluding it from the app target
2. Keep extension views, providers, and shared values in that library, with its `@main` file and `Info.plist` excluded beside them
3. Add an `app-extension` target named after the library, setting `PRODUCT_NAME` to `<App>.<Extension>`, `ENABLE_APP_SANDBOX`, and `SKIP_INSTALL`
4. Add that target to `dependencies` and its product to a named `copy` phase at `plugins-directory`, as Xcode refuses unnamed phases
5. Share files through an app group named `$(TeamIdentifierPrefix)<bundle id>` in one shared entitlements file, needing no provisioning profile
6. Set `LM_SKIP_METADATA_EXTRACTION[target=<Library>] = NO` when it holds App Intents

Add a dependency:
1. Add `(.package(url: "<url>", from: "<newest tag>"), [<products>])` to `catalog` under its field divider
2. Name each product as a string in target dependency lists
3. Run `nx upgrade Rasm-Package` to resolve it into `Package.resolved`
4. Run `nx upgrade` on `DarwinExports` and both benchmark packages, as their locks hold each package a root module needs and builds refuse an old one

Change a setting:
1. Find its owner in `[04]-[SETTINGS]`, and edit that file alone
2. For a Swift language setting, edit every manifest and `app.xcconfig` in one commit
3. For the deployment target, edit `xcode.xcconfig` and `.macOS(.v<N>)` of each manifest, then let `flakenv` reload

Upgrade:
1. Run `nx upgrade`, which upgrades every project, or `nx upgrade Rasm-Package`, which resolves the workspace every app builds in
2. After an Xcode or toolchain bump, set `swift-tools-version` of each manifest to the SwiftPM release that loads it

Add a suite:
1. Change the target's suite field from `nil` to `[]` or a list of extra dependencies
2. Create the suite folder at `tests/` joined with the target's path
3. Run `nx sync`

Add a Metal suite:
1. Change the target's suite field to `Suite([<dependencies>], metal: [<dependencies>])`
2. Place GPU cases in the `Metal/` folder of the target's suite folder
3. Add `<Target>MetalTests` to `testTargets` of `Rasm-Package-Metal.xctestplan`, then run `nx sync`

Add a suite under `tests/benchmarks/swift/`:
- For headless cases, create `headless/Benchmarks/<Suite>Benchmarks/` and add the executable and its products to `suites` in `headless/Package.swift`
- For Metal cases, add `<Suite>Suite.swift` under `metal/Benchmarks/MetalBenchmarks/` and call `<Suite>Suite.register()` in `MetalBenchmarks.swift`
- Declare any additional Metal dependencies on the `MetalBenchmarks` target in `metal/Package.swift`
- Name the production change and affected metric for each case in `docs/benchmarks/swift.md`

## [09]-[TRAPS]

Cases that cost sessions time:
- `swift build` or `swift test` at the root -> run Nx targets of `Rasm-Package`, as SwiftPM compiles every module again without `xcode.xcconfig`
- App `.xcodeproj` opened alone -> open `.config/xcode/Rasm.xcworkspace`, as a lone project clones and compiles every package again
- `xcodebuild` outside the Nix shell -> run inside `flakenv exec`, as package targets lose cache, arch, and Metal rows
- Cache folder -> `.cache/.build/<tool>`, as Xcode opens every real folder of a package at each start except `.build`, `.git`, and `.swiftpm`
- Large ignored folder outside `.cache` (`assets`) -> link it to one outside the checkout, as Xcode follows no link
- `.cache` or a folder in it linked -> keep them real, as Nx caches no output under a link and Cargo test folders leave the checkout with its shell
- Scheme entries, default plan `testTargets`, or workspace `FileRef` edited by hand -> edit `Package.swift` and run `nx sync`
- Compilation cache missing across checkouts -> keep each `*_PREFIX_MAPPING*` row, as Xcode maps the folders of a target's own package alone
- Modules reaching a macro compiled once per checkout -> expect it, as SwiftPM links each macro with an absolute `PackageFrameworks` rpath
- C headers parsed as `gnu11` in Swift -> keep `-Xcc -std=c2y` in each manifest reaching C modules and in `app.xcconfig`
- `unsupported operator in a literal expression` on a raw value -> write the folded literal, as `InferSendableFromCaptures` blocks operators there
- A compiled Clang target using the wrong dialect -> apply `cSettings` to C and Objective-C and `cxxSettings` to C++ and Objective-C++
- Clang warning in a C-family target -> fix the source, as `disabledClangWarnings` holds groups that flag correct code alone
- `argument unused during compilation: '-fmodules-cache-path'` on Objective-C++ -> keep `CLANG_DISABLE_CXX_MODULES = NO`
- Metal flags in a response file or an input list -> set an `MTL_*` row or a `metal.cfg` line
- Metal settings on `Effects` ignored -> match its SwiftPM resource target with `[target=*_Effects]`
- Shaders built by `swift build` -> compile under `metal.cfg` alone, so check `MTL_*` effects through Xcode targets
- `MTL_ENABLE_DEBUG_INFO` outside `[config=Debug]` -> keep line tables Debug-scoped, as Release metallibs stay small and validate
- `ALWAYS_SEARCH_USER_PATHS`, `MTL_MATH_MODE`, or `MTL_MATH_FP32_FUNCTIONS` row deleted as a default -> keep each, as xcspec defaults differ
- `SILProfiler` assertion while emitting a module -> keep `codeCoverage` off in each plan
- Existing bundle at `-testProductsPath` -> Nx stages `build-for-testing` in a new directory and replaces the bundle after a successful build
- `COMPILATION_CACHE_CAS_PATH` deleted as a default -> keep it, as `-derivedDataPath` moves Xcode's default cache into that folder
- Sanitizer test plan copying the default plan -> run `test -c asan` or `-c tsan`
- `swift build --show-bin-path` in scripts -> derive products from the scratch path, as each call leaves a swift-driver temporary folder
- `.build` in a package folder or the checkout root -> delete it, as a run without `--scratch-path` wrote it
- `Package.resolved` edited by hand, or the workspace lock replaced by a file -> run `nx upgrade`, which keeps the symlink
- `.product(name:package:)` written in a target -> add the product to its `catalog` row and name it as a string
- Soft-deprecated API -> adopt its replacement at the owning call
- Type-check scope error -> bind the ambiguous result at a concrete type or give the closure an explicit result type
- `project.pbxproj` written -> write `project.xcproj` and format it with `xcrun xcprojformatter`
- `LM_SKIP_METADATA_EXTRACTION = YES` without an override -> keep `LM_SKIP_METADATA_EXTRACTION[target=<Library>] = NO` for App Intents targets
- `AppIntentsPackage` listing a statically linked library -> delete it, as Xcode merges the metadata of those libraries and warns of each one listed
- Bundle id or Debug optimization set in a project -> delete the row, as `app.xcconfig` derives the id and holds Debug rows
