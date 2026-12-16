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
|  [09]   | `.config/xcode/app.entitlements`                          | Hardened-process entitlements every app signs with                          |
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
|  [20]   | `tests/support/swift/TestSupport/`                        | Suite fixtures, Swift Testing traits, and offscreen view rendering          |
|  [21]   | `tests/benchmarks/swift/{headless,metal}/Package.swift`   | Benchmark packages, each resolving into its own `Package.resolved`          |
|  [22]   | `products/developer/nx/swift/`                            | `@rasm/nx-swift` plugin, executors, version actions, sync generator         |
|  [23]   | `nx.json` `@rasm/nx-swift` options                        | Output path, target inputs, SwiftLint config, export options                |

Layout rules:
- Use `docs/architecture/Swift.md` for module categories, target folders, and suite placement
- Apps are a library target at their product folder and an `.xcodeproj` that links its library product and builds the bundle
- SwiftPM scratch goes to `$CACHE_DIR/swiftpm/<package path>/.build`, or `<package>/.build` where `package.json` `files` publishes a product
- Benchmark builds with traits write a sibling scratch, `.build-AllocationCounting` for counted runs
- SwiftPM builds share the Xcode CAS, capped at the `COMPILATION_CACHE_LIMIT_SIZE` of the file `XCODE_XCCONFIG_FILE` names
- Nx outputs go to `.artifacts/swift/<project>`, and Xcode builds write `$CACHE_DIR/xcode/{DerivedData,Analysis,SourcePackages,CAS,Installation}`

## [02]-[TOOLCHAIN]

Sources of each tool and variable:

| [INDEX] | [SOURCE]                        | [SUPPLIES]                                                                                       |
| :-----: | :------------------------------ | :----------------------------------------------------------------------------------------------- |
|  [01]   | Xcode `xcode-select` selects    | `xcodebuild` and the SwiftPM it embeds, `metal`, `xcprojformatter`, `notarytool`, SDK            |
|  [02]   | Forge `swift` row of `swift`    | Swift toolchain bundle `TOOLCHAINS` and `EXTERNAL_TOOLCHAINS_DIR` select, host libraries patched |
|  [03]   | Flake slices `base` and `swift` | `CACHE_DIR`, `ARTIFACTS_DIR`, `SWIFT_BACKTRACE`, `NX_SWIFT_REQUIRE_PROJECT_GRAPH`                |
|  [04]   | Slice `native-build` on macOS   | `XCODE_XCCONFIG_FILE`; Forge `cpp` row: `SDKROOT`, `Package.swift`'s `MACOSX_DEPLOYMENT_TARGET`  |
|  [05]   | Flake slice `apple`             | Forge's patched `swiftlint`, `app-store-connect`, Sparkle tools (`generate_appcast`)             |
|  [06]   | Flake slice `release`           | `rclone` and Sparkle tools for `nx-release-publish`                                              |
|  [07]   | Shell `default` `editorTools`   | `clangd`, Forge's patched `metal-analyzer` and `swiftlint`, run with the shell environment       |

On macOS the default shell includes `apple`. The same slice supplies `ci-apple` with Swift, C++, TypeScript and the WebAssembly tools the embedded servers need.
- `swift`, `swift format`, and compilers `xcodebuild` runs come from the toolchain bundle, and other Swift tools go in slice `apple`
- `flake.lock` pins SwiftLint, Sparkle tools, `app-store-connect`, and `metal-analyzer` through Forge
- Shell `default` links its `editorTools` at `.cache/editor-tools` on activation, where editors outside any shell run them

Xcode and SwiftPM ownership:
- Select the newest Xcode release, betas included, with `xcode-select`, as it supplies the SDK and the SwiftPM loading manifests in `xcodebuild`
- Manifests `xcodebuild` loads (root and its local packages) name the SwiftPM release Xcode embeds, as Xcode refuses newer `swift-tools-version` lines
- Manifests SwiftPM alone builds (benchmark packages, `BenchmarkSupport`) name the toolchain bundle's release and state settings as package defaults
- Each `Package.resolved` pins Swift packages, and no Nix input reaches them
- Forge's `cpp` row reads `MACOSX_DEPLOYMENT_TARGET` from `Package.swift` for compilers, CMake, `metal`, and SwiftLint

## [03]-[MANIFESTS]

Root `Package.swift` declares targets as data under these constants:

| [INDEX] | [CONSTANT]              | [HOLDS]                                                                                                                                                  |
| :-----: | :---------------------- | :------------------------------------------------------------------------------------------------------------------------------------------------------- |
|  [01]   | `cLanguageStandard`     | C standard of C targets and of the Clang importer                                                                                                        |
|  [02]   | `languageSwiftSettings` | Swift features and diagnostic settings every Swift target takes                                                                                          |
|  [03]   | `suiteSwiftSettings`    | `languageSwiftSettings` and `-warn-soft-deprecated`, for suites and `TestSupport`                                                                        |
|  [04]   | `resourceSwiftSettings` | `languageSwiftSettings` and `UntypedThrows` as error, for targets with resource accessors                                                                |
|  [05]   | `swiftSettings`         | `resourceSwiftSettings` and `-warn-soft-deprecated`, for every other Swift target                                                                        |
|  [06]   | `linkerSettings`        | Linker settings of every linking target (suite, executable, macro, dynamic library)                                                                      |
|  [07]   | `silencedWarnings`      | Clang groups `-Weverything` drops: old-standard compat, padding, selector clashes, unbuilt `-I` paths, `default` labels a `switch` over every case omits |
|  [08]   | `cSettings`             | `-Weverything` as errors without `silencedWarnings`, for C and Objective-C sources                                                                       |
|  [09]   | `cxxSettings`           | `cSettings` warnings for C++ and Objective-C++ sources                                                                                                   |
|  [10]   | `suiteDependencies`     | Fixtures, traits, and assertion packages every suite links                                                                                               |
|  [11]   | `catalog`               | One `(.package(...), [products])` row per remote package, grouped by field dividers                                                                      |
|  [12]   | `exported`              | `(target, suite)` rows under `[LIBRARIES]` and `[APPLICATIONS]`                                                                                          |
|  [13]   | `darwinExportsSuite`    | `DarwinExportsTests` exercising standalone packages `DarwinExports` and `VisionRecognition`                                                              |
|  [14]   | `plugins`               | `MetalShaderPlugin`, depending on executable `MetalCompiler`, and `InterfaceDigestPlugin`                                                                |
|  [15]   | `unexported`            | Rows under `[NATIVE]`, `[PLUGINS_AND_MACROS]`, and `[SUPPORT]`, which publish no product                                                                 |

Declaration rules:
- Targets name dependencies as strings, and `dependency(_:)` maps a `catalog` product to `.product(name:package:)` and any other name to a target
- Targets extending settings pass `swift: <settings constant> + [<setting>]`
- Suite field `nil` declares no suite, `[]` a suite with `suiteDependencies` alone, and a list the suite's extra dependencies
- `suite(of:_:)` names a suite `<Target>Tests` at `tests/` joined with the subject's path, so a suite never takes a row of its own
- Products derive from rows: `exported` targets become `.library`, plugins `.plugin`, and `DarwinExports`/`VisionRecognition` stand alone
- Shader targets hold a `Metal/` folder, exclude `Metal`, and take `plugins: ["MetalShaderPlugin"]`
- Targets loading a CMake shared library through a system module take `InterfaceDigestPlugin`, which writes its digest (`denoisingInterfaceDigest`)
- App library targets exclude what the app project or another tool builds (`icons`, `server`, `Info.plist`, entry files, helpers)
- Remote requirements take `from:` or `.upToNextMinor(from:)`, the forms `upgrade` moves, and `exact:` and `revision:` pins stay where they are
- Pins at `revision:` hold an upstream fix no tag carries, and return to `from:` at the first tag holding it
- `traits:` names `.defaults` and each trait no other trait enables through its own `enabledTraits`
- Manifests state no SwiftPM default: `.xcodeproj` folders, `.xcstrings` and `.xcassets` resources, and empty dependency lists take no row

Benchmark manifests:
- `tests/support/swift/BenchmarkSupport` shares measurement code across benchmark packages
- Benchmark packages reach root through `.package(path:)` and name its products under `workspaceIdentity`, the checkout folder name
- `swift-headless-benchmarks` and `swift-metal-benchmarks` declare one `BenchmarkPlugin` executable per `suites` key at `Benchmarks/<Suite>`
- Benchmark manifests declare each remote package whose products a suite names (`swift-tagged`)
- Benchmark manifests state settings in `defaultSwiftSettings` and `defaultLinkerSettings`, and targets add rows as `[.defaults, <row>]`
- Benchmarks stay outside the root package, as scheme `Rasm-Package` builds every executable target of the root package

## [04]-[SETTINGS]

Each setting has one owning file:

| [INDEX] | [SETTING]                                                     | [FILE]                                                           |
| :-----: | :------------------------------------------------------------ | :--------------------------------------------------------------- |
|  [01]   | Swift features and warnings of packages                       | Manifest `swiftSettings`, or `defaultSwiftSettings` at tools 6.5 |
|  [02]   | Swift features and warnings of app targets                    | `app.xcconfig` `[WARNINGS]` and `[SWIFT]`                        |
|  [03]   | Linker warnings                                               | `linkerSettings` in manifests, `OTHER_LDFLAGS` for apps          |
|  [04]   | C and C++ standards, C-family warnings                        | `Package.swift` `cLanguageStandard`, `cSettings`, `cxxSettings`  |
|  [05]   | Compilation cache, prefix mapping, architecture, Release size | `xcode.xcconfig`                                                 |
|  [06]   | Deployment target                                             | `xcode.xcconfig`, which manifest `.macOS(.v<N>)` follows         |
|  [07]   | Metal math and debug info, per target                         | `xcode.xcconfig` `MTL_*` rows, `[target=<Target>]` scoped        |
|  [08]   | Metal compiler and analyzer flags                             | `.config/metal.cfg`                                              |
|  [09]   | Debug optimization, bundle id, signing, Sparkle               | `app.xcconfig`                                                   |
|  [10]   | Plist keys and entitlements path of one app                   | Target `build-settings` of its `project.xcproj`                  |
|  [11]   | Version of one app                                            | Project `build-settings` `MARKETING_VERSION` of `project.xcproj` |
|  [12]   | Test runtime environment and execution                        | `Rasm-Package.xctestplan` `defaultOptions`                       |
|  [13]   | Metal paths Nx and hk read                                    | `nx.json` `@rasm/nx-metal` options                               |

Swift and linker settings in force, each set in manifests and mirrored by its `app.xcconfig` row:

| [INDEX] | [MANIFEST]                                   | [APP_XCCONFIG]                                       | [ENABLES]                         |
| :-----: | :------------------------------------------- | :--------------------------------------------------- | :-------------------------------- |
|  [01]   | `ExistentialAny`                             | `SWIFT_UPCOMING_FEATURE_EXISTENTIAL_ANY`             | `any` on each existential type    |
|  [02]   | `ImmutableWeakCaptures`                      | `OTHER_SWIFT_FLAGS`                                  | Immutable `weak` captures         |
|  [03]   | `InternalImportsByDefault`                   | `SWIFT_UPCOMING_FEATURE_INTERNAL_IMPORTS_BY_DEFAULT` | `internal` imports by default     |
|  [04]   | `MemberImportVisibility`                     | `SWIFT_UPCOMING_FEATURE_MEMBER_IMPORT_VISIBILITY`    | Members of imported modules alone |
|  [05]   | `InferIsolatedConformances`                  | `SWIFT_APPROACHABLE_CONCURRENCY`                     | Isolated conformances inferred    |
|  [06]   | `NonisolatedNonsendingByDefault`             | `SWIFT_APPROACHABLE_CONCURRENCY`                     | Async calls on the caller's actor |
|  [07]   | `Lifetimes`                                  | `OTHER_SWIFT_FLAGS`                                  | Experimental `@_lifetime`         |
|  [08]   | `LiteralExpressions`                         | `OTHER_SWIFT_FLAGS`                                  | Arithmetic in raw values          |
|  [09]   | `.strictMemorySafety()`                      | `SWIFT_STRICT_MEMORY_SAFETY`                         | Unsafe constructs marked `unsafe` |
|  [10]   | `.treatAllWarnings(as: .error)`              | `SWIFT_TREAT_WARNINGS_AS_ERRORS`                     | Every Swift warning fails         |
|  [11]   | `.treatWarning(<group>, as: .error)`         | `SWIFT_WARNINGS_AS_ERRORS_GROUPS`                    | Off-by-default groups as errors   |
|  [12]   | `-warn-soft-deprecated`                      | `OTHER_SWIFT_FLAGS`                                  | Future SDK deprecation warnings   |
|  [13]   | `-warn-long-expression-type-checking-scopes` | `OTHER_SWIFT_FLAGS`                                  | Slow type-check scopes fail       |
|  [14]   | `-fatal_warnings`                            | `OTHER_LDFLAGS`                                      | Every linker warning fails        |
|  [15]   | C `.treatAllWarnings(as: .error)`            | `GCC_TREAT_WARNINGS_AS_ERRORS`                       | Every C-family warning fails      |

Groups `ExplicitSendable`, `NoUseUnstructuredThrowingTask`, and `StrictLanguageFeatures` fail in every Swift target, and `UntypedThrows` fails in every target except suites and `TestSupport`, where Swift Testing code throws untyped.

Targets with Swift Build resource accessors omit `-warn-soft-deprecated`, since the generated Foundation calls trigger future deprecations.

Package, build, and test settings in force:

| [INDEX] | [SETTING]                                         | [FILE]                    | [ENABLES]                                              |
| :-----: | :------------------------------------------------ | :------------------------ | :----------------------------------------------------- |
|  [01]   | `.defaultIsolation(MainActor.self)`               | `Package.swift`           | Main-actor default isolation of app library `Relay`    |
|  [02]   | `.c2x`, `-Xcc -std=c2x`, `-std=c++26`             | `Package.swift`           | Newest C in C and the importer, C++26 in ObjC++        |
|  [03]   | Prerelease lower bounds, `Experimental` traits    | `Package.swift`           | Beta packages (`Sparkle`), experimental APIs           |
|  [04]   | `COMPILATION_CACHE_*`, `*_ENABLE_*PREFIX_MAPPING` | `xcode.xcconfig`          | Capped, relocatable compilation cache                  |
|  [05]   | `CLANG_DISABLE_CXX_MODULES = NO`                  | `xcode.xcconfig`          | Clang modules in Objective-C++ as in C and Objective-C |
|  [06]   | `ARCHS = arm64`                                   | `xcode.xcconfig`          | Apple silicon alone, where `ARCHS_STANDARD` adds Intel |
|  [07]   | `SWIFT_OPTIMIZATION_LEVEL[config=Release]`        | `xcode.xcconfig`          | Size-optimized Release builds of every target          |
|  [08]   | `SWIFT_COMPILATION_MODE`, `SWIFT_CROSS_MODULE_*`  | `app.xcconfig`            | Whole-module and cross-module Release app builds       |
|  [09]   | `MTL_ENABLE_DEBUG_INFO[config=Debug]`             | `xcode.xcconfig`          | Line tables and sources in Debug metallibs alone       |
|  [10]   | `ENABLE_ENHANCED_SECURITY`, `app.entitlements`    | `app.xcconfig`            | Hardened heap, read-only dyld, platform restrictions   |
|  [11]   | `ENABLE_POINTER_AUTHENTICATION = NO`              | `app.xcconfig`            | Plain `arm64`, as arm64e stays closed to outside apps  |
|  [12]   | `project.xcproj` in place of `project.pbxproj`    | App projects              | Project files `xcprojformatter` formats and Nx reads   |
|  [13]   | `testInteropMode`                                 | `Rasm-Package.xctestplan` | Strict Swift Testing and XCTest interoperability       |
|  [14]   | `testTimeoutsEnabled`                             | `Rasm-Package.xctestplan` | Time limits on every test                              |
|  [15]   | `MTL_DEBUG_LAYER`, `MTL_SHADER_VALIDATION_*`      | `Rasm-Package.xctestplan` | Metal API and Rasm shader checks abort on faults       |
|  [16]   | Alpha analyzer checkers, `-analyzer-werror`       | `.config/metal.cfg`       | Every MSL analyzer finding fails the check             |

Layering rules:
- Swift and linker settings repeat in each manifest and `app.xcconfig`, and a change edits every copy in one commit
- Manifests whose targets reach C modules (root, `DarwinExports`, benchmark packages) and `app.xcconfig` add `-Xcc -std=c2x` for the Clang importer
- `app.xcconfig` holds `SWIFT_VERSION` and the Debug `-Onone` and `-O0` rows, as SwiftPM sets them for package targets
- `XCODE_XCCONFIG_FILE` lays `xcode.xcconfig` over every target, package targets included, above project settings
- `app.xcconfig` includes `xcode.xcconfig`, so apps opened outside the shell build with the same rows
- `PRODUCT_BUNDLE_IDENTIFIER` derives from `PRODUCT_NAME` in `app.xcconfig`, so projects state no bundle id

Metal compilation:
- `MetalShaderPlugin` compiles a target's `Metal/` folder with the `.metal` files of its direct C dependencies into `default.metallib`
- `MetalShaderPlugin` passes `<package>/.config/metal.cfg` through `--config`, which its `-fdepfile-entry` row makes an input of every shader
- `MetalCompiler` decodes `MTL_MATH_MODE`, `MTL_MATH_FP32_FUNCTIONS`, and `MTL_ENABLE_DEBUG_INFO` from the build environment after `metal.cfg`
- Xcode's own Metal rule compiles no shader, as each `Metal/` folder is excluded, so `MTL_*` rows reach shaders through `MetalCompiler` alone
- `metal` derives the language revision from `MACOSX_DEPLOYMENT_TARGET`, so no flag names a `-std=metal*` revision

## [05]-[TARGETS]

`@rasm/nx-swift` infers projects on macOS from `Package.swift`, `*.xcodeproj/project.xcproj`, and `*.xcworkspace/contents.xcworkspacedata`:

| [INDEX] | [PROJECT]                   | [ROOT]                           | [TARGETS]                                                       |
| :-----: | :-------------------------- | :------------------------------- | :-------------------------------------------------------------- |
|  [01]   | `Rasm-Package`              | `.config/xcode/Rasm.xcworkspace` | `build`, `check`, `test`, `upgrade`, `clean`                    |
|  [02]   | `Relay`, `Rasad`, `Atelier` | App folder                       | `codegen`, `build`, `check`, `install`, `pack`, `clean`         |
|  [03]   | Suites on a shader target   | Suite folder                     | `test-host`, with `metadata.host` `metal`                       |
|  [04]   | Benchmark packages          | Package folder                   | `upgrade`, `clean`                                              |
|  [05]   | Benchmark executables       | Target folder                    | `build`, `bench`, with `metadata.host` `metal` when Metal-bound |
|  [06]   | C and ObjC++ modules        | Module folder                    | `check` and `fix` through `clang-tidy`                          |
|  [07]   | Other modules               | Target folder                    | None, as graph nodes for `nx affected`                          |

Inference rules:
- Root package projects merge into `Rasm-Package`, and packages a workspace scheme builds get no `swift build` or `swift test` target
- Xcode targets pass `-onlyUsePackageVersionsFromResolvedFile`, `-skipMacroValidation`, `-skipPackagePluginValidation`, and this Mac's arch
- App `build` defaults to the scheme's launch configuration, and its `release` configuration archives the archive configuration
- Archived apps are release projects that take `attach`, and apps with a Sparkle feed take `nx-release-publish`
- `xcode-project.ts` reads project files, schemes, test plans, xcconfig layers, `SUFeedURL`, and `MARKETING_VERSION` for the plugin
- Sync generator `package-schemes` writes scheme build entries, default plan `testTargets`, and workspace `FileRef` rows from manifests
- Files an app embeds from another project's outputs (`.artifacts/vite/...`, `libDarwinExports.dylib`) add an implicit dependency
- Package `build` defaults to release where `package.json` `files` publishes a product or a product is a dynamic library, which dependents receive
- Package `build` declares each product file as an output where every product is an executable or dynamic library and no target holds resources
- C modules in a folder holding `CMakeLists.txt` (`libs/cpp/graphics/*`) take their checks from that C++ project
- Manifest executable products get `install` into `~/.local/bin` and `pack` when they have an `Info.plist`
- Suites and benchmarks depending on a target holding `.metal` sources, and benchmarks linking `Metal` or `MetalFX`, take `metadata.host` `metal`
- `project.pbxproj` without a `project.xcproj` beside it fails the graph
- `NX_SWIFT_REQUIRE_PROJECT_GRAPH=true` turns a missing toolchain or `xcodebuild` into a graph error in place of a warning

Commands:
- `hk check --all --step swiftlint --step swift-format` -> lints and checks formatting across Swift sources, including tests and manifests
- `nx build Rasm-Package` -> compiles the root package and its test targets
- `nx test Rasm-Package` -> runs the root test plan, with optional `-c asan` or `-c tsan`
- `nx test Rasm-Package -- '-only-testing:<Target>/<Suite>/<test>()'` -> runs one test
- `nx test-host <Target>Tests` -> runs one suite on a shader target through the default test plan, uncached
- `nx check <container>` -> cleans and analyzes each scheme in `$CACHE_DIR/xcode/Analysis`, then runs `swiftlint analyze` over that compiler log
- `nx build <App>` / `nx build <App> -c release` -> builds the launch configuration, or archives into `.artifacts/swift/<App>/archives/<scheme>/`
- `nx install <App>` -> installs the build in `$CACHE_DIR/xcode/Installation/<scheme>/<configuration>`, `-c debug` an unstripped Debug build
- `nx bench <benchmark target>` -> runs one gated suite, `-c stacks` recording allocation stacks
- `nx upgrade Rasm-Package` -> moves catalog lower bounds to the newest tags, prereleases included, and runs `swift package update`
- Its upgrade then relinks the workspace lock to the root lock, resolves through `xcodebuild`, and runs both clean commands
- `nx clean Rasm-Package` -> runs `swift package clean` and one `xcodebuild clean` for the workspace, which removes the build folders of every scheme
- `nx clean <project> -c cache` -> also resets each SwiftPM scratch, and on `Rasm-Package` deletes the Xcode cache folders

## [06]-[TESTING]

Suites, fixtures, and runs:
- Suites use Swift Testing alone, as the plan's strict interop mode refuses XCTest
- `TestSupport` holds fixtures, traits (`.temporaryDirectory`, `.socketDirectory`, `.metal(_:)`), and offscreen view rendering
- Suites needing a Metal 4 GPU take trait `.metal4`
- Suites depending directly on a shader target run in `Rasm-Package` `test` and as their own `test-host` project through `-only-testing`
- Test plan `Rasm-Package` holds one configuration, as each configuration reruns every test
- Sanitizers run as `test` configurations `asan` (Address and Undefined Behavior) and `tsan` through `xcodebuild` switches
- Results go to `.artifacts/swift/<project>/results/<scheme>-<plan>[-<configuration>].xcresult`

Benchmarks:
- Suites are `package-benchmark` executables at `Benchmarks/<Suite>/` of a benchmark package
- `bench` exports histogram samples and gates each suite against committed baselines through the `@rasm/nx` benchmark gate
- Executable targets without `BenchmarkPlugin` become projects whose `bench` runs them in release, ungated

## [07]-[PUBLISHING]

Apps are release projects, and Swift library products stay unpublished:
- `MARKETING_VERSION` in project `build-settings` of each `project.xcproj` is the version, and `CURRENT_PROJECT_VERSION` reads it
- Version actions write `MARKETING_VERSION` into project `build-settings`, and read the current version from the Sparkle appcast
- Apps sign with `CODE_SIGN_STYLE = Manual` and the SDK's `Apple Development` identity under `DEVELOPMENT_TEAM` of `app.xcconfig`
- `sign-server.sh` signs the embedded server as `<bundle id>.<binary>` with `allow-jit`, adding `get-task-allow` outside deployment builds
- `sign-server.sh` writes the server's LaunchAgent plist from its URL in `plugins/shared/tool/.mcp.json`, constrained to the team
- `pack` zips the archived app, and `-c release` exports Developer ID, builds a `.dmg`, notarizes, staples, and runs `syspolicy_check`
- `pack` writes Developer ID export options itself, so option `exportOptions` stays unset and no `ExportOptions.plist` exists
- Notarization reads `ASC_API_KEY_P8`, `ASC_API_KEY_ID`, and `ASC_API_ISSUER_ID` from Doppler config `release`
- `SPARKLE_FEED_URL` and `SPARKLE_PUBLIC_KEY` in `app.xcconfig` fill `SUFeedURL` and `SUPublicEDKey`, and `infra` reads the feed URL there
- `nx-release-publish` syncs the rclone remote `SPARKLE_REMOTE` and writes the appcast with `generate_appcast` and `SPARKLE_ED_PRIVATE_KEY`
- `infra` sets `SPARKLE_REMOTE`, `RCLONE_S3_PROVIDER`, and `RCLONE_S3_ENDPOINT` on environment `release`, and Doppler holds the R2 keys
- `install` copies the app to its `INSTALL_PATH`, keeps its dSYM in `.artifacts/swift/<App>/dSYMs`, and opens it in the background
- `install` restarts each LaunchAgent the app registers through `SMAppService`, and lists running apps that need a restart

## [08]-[CHANGES]

Add a library:
1. Create `libs/swift/<category>/<Target>/` with its sources
2. Add `library("<Target>", "<path>", [<dependencies>])` to `exported` under `[LIBRARIES]`, with suite field `nil`, `[]`, or a list
3. Create the suite folder at `tests/` joined with the target's path when the suite field is not `nil`
4. Run `nx sync`, which adds the target to scheme `Rasm-Package`, its suite to the test plan, and the workspace references

Add shaders to a target:
1. Place `.metal` sources in the target's `Metal/` folder
2. Add `exclude: ["Metal"]` and `plugins: ["MetalShaderPlugin"]` to its `library(...)` call
3. Scope math or debug rows to it in `xcode.xcconfig` as `MTL_<SETTING>[target=<Target>]` where it departs from `UseLanguageDefault`
4. Run `nx sync`, and each suite depending directly on the shader target becomes a `test-host` project

Add a C module:
1. Place the module map and API notes in the module's folder
2. Add a `.systemLibrary` row for headers alone, or a `.target` taking `cSettings` and `cxxSettings` for compiled sources, under `[NATIVE]`
3. Run `nx sync`

Add an app:
1. Add its library target to `exported` under `[APPLICATIONS]` at `products/<category>/<app>`, excluding files only the app builds
2. Write `<App>.xcodeproj/project.xcproj` with `app.xcconfig` for both configurations and a `packages` row pointing at the root
3. Link the library product in `package-product-members`, and set `CODE_SIGN_ENTITLEMENTS` and `INFOPLIST_FILE` in target `build-settings`
4. Set `MARKETING_VERSION` in project `build-settings`
5. Add the app icon master and its resources row, following `docs/Icons.md`
6. Add a shared scheme under `<App>.xcodeproj/xcshareddata/xcschemes/` with launch and archive configurations
7. Run `nx sync`, which adds the project to the workspace

Add a dependency:
1. Add `(.package(url: "<url>", from: "<newest tag>"), [<products>])` to `catalog` under its field divider
2. Name each product as a string in target dependency lists
3. Run `nx upgrade Rasm-Package` to resolve it into `Package.resolved`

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

Add a benchmark suite:
1. Create `Benchmarks/<Suite>Benchmarks/` in `tests/benchmarks/swift/metal` for code linking Metal, else in `headless`
2. Add the suite's local products under `workspaceIdentity` in the benchmark package
3. Run `nx bench <Suite>Benchmarks -c update` to record its baseline

## [09]-[TRAPS]

Cases that cost sessions time:
- `swift build` or `swift test` at the root -> run Nx targets of `Rasm-Package`, as SwiftPM compiles every module again without `xcode.xcconfig`
- App `.xcodeproj` opened alone -> open `.config/xcode/Rasm.xcworkspace`, as a lone project clones and compiles every package again
- `xcodebuild` outside the Nix shell -> run inside `flakenv exec`, as package targets lose cache, arch, and Metal rows
- Concurrent `xcodebuild` runs on one workspace -> Nx targets take `lockf` locks beside SourcePackages and each DerivedData folder
- Large ignored folder (`assets`, `.cache/{pnpm,uv,xcode}`) -> link it to one outside the checkout, as Xcode indexes every real folder at each start
- `.cache` or `.cache/cargo` linked -> keep them real, as Nx caches no output under a link and Cargo test folders leave the checkout with its shell
- Scheme entries, plan `testTargets`, or workspace `FileRef` edited by hand -> edit `Package.swift` and run `nx sync`
- Compilation cache missing across DerivedData paths -> keep `{SWIFT,CLANG}_ENABLE_*PREFIX_MAPPING = YES` in `xcode.xcconfig` so CAS stays relocatable
- C headers parsed as `gnu11` in Swift -> keep `-Xcc -std=c2x` in each manifest reaching C modules and in `app.xcconfig`
- `unsupported operator in a literal expression` on a raw value -> write the folded literal, as `InferSendableFromCaptures` blocks operators there
- C++ standard set through `cxxLanguageStandard` -> keep `-std=c++26` in `MacOSSPI` `unsafeFlags`
- Clang warning in a C-family target -> fix the source, as `silencedWarnings` holds groups that flag correct code alone
- `argument unused during compilation: '-fmodules-cache-path'` on Objective-C++ -> keep `CLANG_DISABLE_CXX_MODULES = NO`
- Metal flags in a response file or an input list -> set an `MTL_*` row or a `metal.cfg` line
- `[target=<Name>]` row with no effect -> name the SwiftPM target (`Effects`), never a product or path
- Shaders built by `swift build` -> compile under `metal.cfg` alone, so check `MTL_*` effects through Xcode targets
- `MTL_ENABLE_DEBUG_INFO` outside `[config=Debug]` -> keep line tables Debug-scoped, as Release metallibs stay small and validate
- `ALWAYS_SEARCH_USER_PATHS`, `MTL_MATH_MODE`, or `MTL_MATH_FP32_FUNCTIONS` row deleted as a default -> keep each, as xcspec defaults differ
- Sanitizer test plan copying the default plan -> run `test -c asan` or `-c tsan`
- `swift build --show-bin-path` in scripts -> derive products from the scratch path, as each call leaves a swift-driver temporary folder
- `.build` in a package folder whose `package.json` `files` publishes no product -> delete it, as a run without `--scratch-path` wrote it
- `Package.resolved` edited by hand, or the workspace lock replaced by a file -> run `nx upgrade`, which keeps the symlink
- `.product(name:package:)` written in a target -> add the product to its `catalog` row and name it as a string
- Soft-deprecation or type-check scope errors -> replace the call with its successor or split the expression, keeping both flags
- `project.pbxproj` written -> write `project.xcproj` and format it with `xcrun xcprojformatter`
- `LM_SKIP_METADATA_EXTRACTION = YES` without a target override -> keep `LM_SKIP_METADATA_EXTRACTION[target=WindowControl] = NO` for App Intents
- Bundle id or Debug optimization set in a project -> delete the row, as `app.xcconfig` derives the id and holds Debug rows
