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
|  [08]   | `.config/xcode/Rasm-Package{,-Metal}.xctestplan`          | Default and GPU plans, with GPU membership selected in the Metal plan       |
|  [09]   | `.config/xcode/app.entitlements`                          | Hardened-process entitlements of apps without entitlements of their own     |
|  [10]   | `.config/xcode/sparkle-info.plist`                        | `Info.plist` of Rasad and Relay                                             |
|  [11]   | `.config/xcode/sign-server.sh`                            | Embedded server signature and its LaunchAgent plist                         |
|  [12]   | `.config/metal.cfg`                                       | Metal compiler and analyzer flags of every MSL build                        |
|  [13]   | `.config/metal-textures/`                                 | Texture module inputs shared by the Metal plugin, CMake and Nx              |
|  [14]   | `.config/swiftlint.yml`, `.swift-format`                  | SwiftLint lint and analyzer rules, swift-format layout                      |
|  [15]   | `<App>.xcodeproj/project.xcproj`                          | App target, embedded files, build phases, per-app rows, `MARKETING_VERSION` |
|  [16]   | `<App>.xcodeproj/xcshareddata/xcschemes/<App>.xcscheme`   | Build target and launch configuration of one app                            |
|  [17]   | `products/apps/adobe/atelier/Info.plist`                  | Atelier `AutomationServerClaim` and its Sparkle keys                        |
|  [18]   | `libs/swift/graphics/MetalShaderPlugin/`                  | Build tool plugin planning each target's `default.metallib`                 |
|  [19]   | `libs/swift/graphics/MetalCompiler/`                      | Executable compiling the metallib, reading `MTL_ENABLE_DEBUG_INFO`          |
|  [20]   | `libs/swift/system/InterfaceDigestPlugin/`                | Build tool plugin writing each linked CMake library's interface digest      |
|  [21]   | `libs/swift/graphics/PresetsPlugin/`                      | Swift presets and controls, and C++ limit tables for native plans           |
|  [22]   | `tests/support/swift/{Fixtures,TestSupport}/`             | Test data, and Swift Testing traits with peers, clocks and view rendering   |
|  [23]   | `tests/benchmarks/swift/Package.swift`                    | All benchmark suites, their shared support target and its tests           |
|  [24]   | `libs/swift/macos/DarwinExports/Package.swift`            | Dynamic library package with its C header module and suites                 |
|  [25]   | `products/developer/nx/swift/`                            | `@rasm/nx-swift` plugin, executors, version actions, sync generator         |
|  [26]   | `.config/nx.json` `@rasm/nx-swift` options                | Output path, SwiftLint config, libraries given to suites                    |

Layout rules:
- Use `docs/architecture/Swift.md` for module categories and target folders
- Apps are a library target at their product folder and an `.xcodeproj` that links its library product and builds the bundle
- Nx passes SwiftPM the compiler’s host triple with the manifest’s macOS version so linked dependencies and tools use the package deployment target
- SwiftPM scratch goes to `$CACHE_DIR/swiftpm/<package path>/.build` for every package
- Benchmark builds with traits write a sibling scratch, `.build-AllocationCounting` for counted runs
- On macOS the runner sets `SDKROOT=macosx` for `swift`. This keeps the toolchain selected on `PATH` and leaves the host’s local headers out of Metal’s include search
- SwiftPM shares its `build-cache`. Xcode caches Swift compilation in `$(CCHROOT)/CompilationCache.noindex` with a limit of 5% of free space
- Schemes share `$CACHE_DIR/xcode/<workspace>/DerivedData`. Products stay in `$CACHE_DIR/xcode/<project>/Products` and Nx publishes to `.artifacts/swift/<project>`
- Nx puts `swift/SourcePackages` in the `UserDirectories` cache. On macOS an absolute `XDG_CACHE_HOME` overrides `~/Library/Caches`

## [02]-[TOOLCHAIN]

Sources of each tool and variable:

| [INDEX] | [SOURCE]                        | [SUPPLIES]                                                                                                        |
| :-----: | :------------------------------ | :---------------------------------------------------------------------------------------------------------------- |
|  [01]   | Xcode `xcode-select` selects    | `xcodebuild` and the SwiftPM it embeds, `metal`, `xcprojformatter`, `notarytool`, SDK                             |
|  [02]   | Forge `swift` row of `swift`    | Swift toolchain bundle `TOOLCHAINS` and `EXTERNAL_TOOLCHAINS_DIR` select, host libraries patched                  |
|  [03]   | Environments `base` and `swift` | `CACHE_DIR`, `ARTIFACTS_DIR`, `SWIFT_BACKTRACE`, `NODE_SEA_EXECUTABLE`                                            |
|  [04]   | Environment `native-build`      | `XCODE_XCCONFIG_FILE`, `LIBCXX_HEADERS`; Forge `cpp` row: `SDKROOT`, `Package.swift`'s `MACOSX_DEPLOYMENT_TARGET` |
|  [05]   | Environment `apple`             | Forge's patched `swiftlint` and `metal-analyzer`, `app-store-connect`, `rclone`, Sparkle tools                    |
|  [06]   | Shell `default` `editorTools`   | `clangd`, Forge's patched `metal-analyzer` and `swiftlint`, run with the shell environment                        |

On macOS the default shell includes `apple`, a shell of its own with Swift, C++ and TypeScript tools.
- `swift`, `swift format`, and compilers `xcodebuild` runs come from the toolchain bundle, and other Swift tools go in environment `apple`
- `flake.lock` pins SwiftLint, Sparkle tools, `app-store-connect`, and `metal-analyzer` through Forge
- Shell `default` links its `editorTools` at `.cache/editor-tools` on activation, where editors outside any shell run them
- Swift and .NET environments link native generators at `.cache/listing-tools` for Xcode and editors that start without the shell's `PATH`

Xcode and SwiftPM ownership:
- Select the newest Xcode, including betas, for its SDK and embedded SwiftPM. Match `swift-tools-version` to the SwiftPM that loads each manifest
- Xcode loads the root manifest with its embedded SwiftPM, including when an external toolchain compiles the sources
- Standalone SwiftPM loads the benchmark and `DarwinExports` manifests with the selected toolchain bundle
- Each `Package.resolved` pins Swift packages, and no Nix input reaches them
- Forge's `cpp` row reads `MACOSX_DEPLOYMENT_TARGET` from `Package.swift` for compilers, CMake, `metal`, and SwiftLint

## [03]-[MANIFESTS]

The root manifest groups Swift libraries, their suites and the `CDarwin` system library in `exported`. Each `module.modulemap` below `libs/cpp` supplies a native target’s name, its `use` dependencies and the frameworks it links. SwiftPM compiles C, Objective-C and C++ sources outside `processor/` and adds Objective-C++ sources when the map links a framework. CMake owns the other implementations. The shader and preset plugins read the Metal and JSON files. Modules with no SwiftPM sources become system libraries. Pass modules whose implementations come entirely from external libraries to `layouts(importing:)`.

Declaration rules:
- Targets name dependencies as strings, and `dependency(_:)` maps a `catalog` product to `.product(name:package:)` and any other name to a target
- Targets declare every module their sources import and every native module their shaders include, as `MetalShaderPlugin` reads direct dependencies
- A library takes its module name from its directory unless it specifies `name:`. Pass `swift: librarySwiftSettings + [<setting>]` to extend its settings
- Suite field `nil` declares no suite. Use `[]` to link the target under test and `suiteDependencies`, or list extra dependencies
- `Suite([<dependencies>], metal: [<dependencies>])` adds a Metal suite with its own extra dependencies
- `suites(of:at:_:)` derives `<Target>Tests` at `tests/` or a stated folder and `<Target>MetalTests` in `Metal/`, linking `Metal`
- Products derive from rows: `exported` and `nativeTargets` targets become `.library` and plugins `.plugin`
- Packages importing only native layouts from system libraries add `NativeHeaders`. Compiled products include it
- Clients naming `SystemPowerMessage` directly add the `CDarwin` product and import `CDarwin.IOMessage`
- `library` disables package access for targets under `products/`
- Shader targets take `shaders: true`. The manifest excludes a local `Metal/` folder from SwiftPM so the plugin compiles its shaders once
- `interfaces:` names the modules whose CMake library a target loads. `InterfaceDigestPlugin` writes `interfaceDigestFor<module>` from their headers. Call the library’s `_interface_verify` with this digest before any other function of that image. Denoising, Expressions and Materials hand out a table of functions through `_interface_read`, while Meshes and Simulation export theirs directly
- Build plugins compile for the host below the package's `platforms`, so macOS 27 APIs such as `FilePath.stat()` are unavailable in their sources
- All three build plugins find our headers and scripts from their own source, so other packages can apply them. Those packages define the conditions `library` derives here: `INTERFACE_DIGEST_<module>` for `interfaces:`, `PRESETS_<module>` for `presets:` and `METAL_SHADER_LIBRARY` for `shaders:`
- `PresetsPlugin` generates `limits.cpp` for compiled Clang targets from the same header annotations as [CMake](Cpp.md#03-manifests). A target whose only C++ source comes from the plugin declares `.linkedLibrary("c++")`. SwiftPM chooses the runtime from the sources it discovered before the plugin ran
- `presets:` names the modules whose records a target extends, each in one target alone. Fixed looks from JSON become `<record>.<look>` and `<record>.presets`
- Annotated records conform to `NativeRecord` unless they contain pointers, in which case they conform to `ListedRecord`. On bitwise-copyable records, `<record>.parameter(\.<member>)` reads the declared range, unit and meaning
- `record.refusals` reports out-of-range values. Pass `record.held` to a native plan to constrain them to the declared ranges
- Use `Record.held(number, at: \.member)` before a calculation that depends on the member’s range. For example, `imaging_convolution.held(share, at: \.share)` returns the same floating-point type as `share`. Pass the original number to `Record.refusals(of:at:)` for the diagnostic
- App library targets exclude what the app project or another tool builds (`icons`, the TypeScript `plugins` and `server` packages, `Info.plist`, entry files, helpers)
- Remote requirements take `from:` or `.upToNextMinor(from:)`, the forms `upgrade` moves, and `exact:` and `revision:` pins stay where they are
- Pins at `revision:` hold an upstream fix no tag carries, and return to `from:` at the first tag holding it
- `traits:` names `.defaults` and each trait no other trait enables through its own `enabledTraits`
- Manifests state no SwiftPM default: `.xcodeproj` folders, `.xcstrings` and `.xcassets` resources, and empty dependency lists take no row

Packages outside root:
- Root depends on no package by path, and packages outside it reach root through `.package(path:)`
- SwiftPM names a path package by its folder, so manifests derive `workspaceIdentity` from the checkout folder, less a final `.git`
- `DarwinExports` links root product `VisionRecognition` into the dynamic library `@rasm/darwin` loads
- `DarwinExports` holds its Swift target at the package root, which excludes `include/`, the root of its Clang module, and `Tests/`
- `DarwinExports` sets its own Release `-Osize`, as `swift build` reads no xcconfig
- `DarwinExportsVisionTests` links `Vision` and holds each case running recognition, and `DarwinExportsTests` holds every other case
- Both suites declare their own fixtures, as `swift build` compiles a test target another suite depends on

Benchmark package:
- `swift-benchmarks` compiles `BenchmarkSupport` from `Support/` once for all executables in `Benchmarks/<Suite>`
- Each suite declares the products it imports. Only `MetalBenchmarks` requires a Metal host to run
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
|  [05]   | Compilation cache, prefix mapping, Release size               | `xcode.xcconfig`                                                 |
|  [06]   | Deployment target of Xcode targets                            | `xcode.xcconfig`                                                 |
|  [07]   | Deployment target of SwiftPM packages                         | `.macOS(.v<N>)` of each manifest                                 |
|  [08]   | Metal debug information in Xcode builds                       | `xcode.xcconfig` `MTL_ENABLE_DEBUG_INFO`                         |
|  [09]   | Metal compiler and analyzer flags                             | `.config/metal.cfg`, then the target’s `Metal/**/*.cfg`          |
|  [10]   | Debug optimization, bundle id, signing, Sparkle               | `app.xcconfig`                                                   |
|  [11]   | Plist keys and entitlements path of one app                   | Project or target `build-settings` of its `project.xcproj`       |
|  [12]   | Version of one app                                            | Project `build-settings` `MARKETING_VERSION` of `project.xcproj` |
|  [13]   | Test runtime environment and execution                        | `defaultOptions` in each `.xctestplan`                           |
|  [14]   | Metal paths Nx and hk read                                    | `.config/nx.json` `@rasm/nx-metal` options                       |

SwiftPM and app equivalents for shared settings:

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

`Package.swift` raises the expression scope limit from 1,000 to 10,000 for suites and `TestSupport` to accommodate code generated by `#expect` and `#require`. Pass comparisons directly to either macro. Standalone `DarwinExports` suites keep the 1,000 limit.

Swift imports and compiled layout targets share the include root that `Package.swift` derives from the package directory. App targets inherit `HEADER_SEARCH_PATHS` from `app.xcconfig`. Link each new category of `libs/cpp` under `NativeHeaders/include/`. SwiftPM publishes the directory as a header search path and excludes it from source discovery. Apps in other packages set `.unsafeFlags(["-Xcc", "-std=c2y"])` in `swiftSettings`, as the importer reads C11 by default and SwiftPM passes on no dialect. Native graphics targets take `layoutSettings`. Their headers use Clang’s nullability extension to share annotated declarations with Swift, so these targets opt out of the diagnostic for the extension itself. Clang still diagnoses missing and contradictory annotations.

Those targets compile the plans CMake compiles too, so `LIBCXX_HEADERS` gives them the same libc++ headers over the system library, as `xcode.cmake` does. They read their headers as text. A module of C++26 headers loses names one header takes through another, and calls hexadecimal floats an extension.

The root package, DarwinExports, benchmarks and standalone package clients each pass `-Xfrontend -no-parallel-scan` to their Swift targets. SwiftPM applies these flags per target. Concurrent Clang dependency queries can abort while writing to the same in-process module cache. Independent targets and compilation jobs still run in parallel.

Swift Build generates Foundation calls with future deprecations in resource accessors. The manifest omits `-warn-soft-deprecated` for declared resources, asset and string catalogs at a target’s root, and Metal library outputs. Other targets, including suites and headless benchmarks without resources, enable the flag.

Package, build, and test settings in force:

| [INDEX] | [SETTING]                                        | [FILE]                    | [ENABLES]                                                |
| :-----: | :----------------------------------------------- | :------------------------ | :------------------------------------------------------- |
|  [01]   | `.defaultIsolation(MainActor.self)`              | `Package.swift`           | Main-actor default for `Relay`                           |
|  [02]   | `-std=c2y`, `-Xcc -std=c2y`, `-std=c++2d`        | `Package.swift`           | C2y for C and Swift imports, C++2d for C++ and ObjC++    |
|  [03]   | Trait `Experimental`                             | `Package.swift`           | OpenTelemetry conventions still in development           |
|  [04]   | `COMPILATION_CACHE_*`, `*_PREFIX_MAPPING*`       | `xcode.xcconfig`          | Cache location and path mappings when enabled            |
|  [05]   | `CLANG_DISABLE_CXX_MODULES = NO`                 | `xcode.xcconfig`          | Clang modules in Objective-C++ as in C and Objective-C   |
|  [06]   | `SWIFT_OPTIMIZATION_LEVEL[config=Release]`       | `xcode.xcconfig`          | Size-optimized Release builds of every Xcode target      |
|  [07]   | `SWIFT_COMPILATION_MODE`, `SWIFT_CROSS_MODULE_*` | `xcode` and `app` configs | Whole-module external and Release, cross-module apps     |
|  [08]   | `MTL_ENABLE_DEBUG_INFO[config=Debug]`            | `xcode.xcconfig`          | Line tables and sources in Debug metallibs alone         |
|  [09]   | `ENABLE_ENHANCED_SECURITY`, `app.entitlements`   | `app.xcconfig`            | Hardened heap, read-only dyld, platform restrictions     |
|  [10]   | `ENABLE_POINTER_AUTHENTICATION = NO`             | `app.xcconfig`            | Plain `arm64`, as Sparkle's binary holds no arm64e slice |
|  [11]   | `project.xcproj` in place of `project.pbxproj`   | App projects              | Project files `xcprojformatter` formats and Nx reads     |
|  [12]   | `testInteropMode`                                | Both test plans           | Strict Swift Testing and XCTest interoperability         |
|  [13]   | `defaultTestExecutionTimeAllowance`              | Both test plans           | 60 seconds for a test, where Xcode allows 600            |
|  [14]   | `codeCoverage` off                               | Both test plans           | Plain builds without the coverage plans turn on          |
|  [15]   | `MTL_DEBUG_LAYER`, `MTL_SHADER_VALIDATION_*`     | Metal host plan           | Shader faults abort opted-in pipelines                   |
|  [16]   | Alpha analyzer checkers, `-analyzer-werror`      | `.config/metal.cfg`       | Every MSL analyzer finding fails the check               |
|  [17]   | `CLANG_ANALYZER_OTHER_FLAGS`                     | `xcode.xcconfig`          | Analyzer findings fail the check, which warm runs repeat |

- No configuration sets `ARCHS`. Every target builds Xcode's standard architectures for the selected SDK

`Rasm-Package-Metal.xctestplan` enables shader validation for pipelines that opt in. `PipelineLibrary` sets `MTL4PipelineOptions.shaderValidation` to `.enabled` before compilation. Read `shaderValidation` on the compiled pipeline for the effective state.

Layering rules:
- Manifests whose targets reach C modules (root, `DarwinExports`, `swift-benchmarks`) and `app.xcconfig` add `-Xcc -std=c2y` for the Clang importer
- When a layout contains only C or Objective-C sources, link `c++` for the generated `limits.cpp`. SwiftPM infers that dependency from checked-in `.cc`, `.cpp`, `.cxx` or `.mm` sources
- `app.xcconfig` holds `SWIFT_VERSION` and the Debug `-Onone` and `-O0` rows, as SwiftPM sets them for package targets
- `XCODE_XCCONFIG_FILE` lays `xcode.xcconfig` over every target, package targets included, above project settings
- `app.xcconfig` includes `xcode.xcconfig`, so apps opened outside the shell build with the same rows
- `PRODUCT_BUNDLE_IDENTIFIER` derives from `PRODUCT_NAME` in `app.xcconfig`. Extensions use `<App>.<Extension>`, giving `app.rasm.<app>.<extension>`

Metal compilation:
- `MetalShaderPlugin` declares local, generated, and directly owned native shader inputs in a build command that produces `default.metallib`
- A nested `CMakeLists.txt` starts a separate shader directory. A parent can include its shaders with `file(GLOB_RECURSE … "*.metal")`. The plugin and Nx resolve `${native_include_root}` in those patterns and in exported header paths
- `MetalShaderPlugin` excludes native kernels already compiled into a Swift dependency's metallib. It knows such a dependency by the condition `METAL_SHADER_LIBRARY`, which `shaders: true` defines
- Swift dependencies that supply a `Metal/` directory contribute that directory and the public headers of their native dependencies. Declare any other shader imports directly so the compiler can share cached objects across Xcode and SwiftPM
- `Effects` names `ViewportLayout` directly so the plugin compiles the viewport kernels into `EffectLibrary.bundle`. The `Viewport` target loads those kernels from that bundle
- `MetalShaderPlugin` generates `shaderInterfaceDigest` from the imported native module headers in a separate SwiftPM command. The compiler stamps the same `layout_<digest>` into the metallib
- Shaders of another package that uses `MetalShaderPlugin` include `graphics/...` and `view.h` as ours do, and compile with our `metal.cfg` unless that package holds `.config/metal.cfg`
- Pass `ShaderBundle(.module, digest: shaderInterfaceDigest)` as `bundle:`. `PipelineLibrary` refuses a metallib built from other headers
- A bundle can ship `default.mtl4archive` beside `default.metallib`. `PipelineLibrary` searches it before the renderer’s cache, except during shader validation or pipeline script capture
- `PipelineLibrary(library:digest:)` uses the library’s device. Omit the digest for a library without a `layout_` function
- SwiftPM tracks the whole build command. Metal reads the public and interface header search paths of CMake dependencies. Private host headers must not change every shader's compiler arguments
- Xcode and SwiftPM can build different libraries in parallel. Builds of one library with the same settings wait on its lock and share its objects
- `MetalCompiler` keeps `metal-air` under `METAL_AIR_CACHE_DIR` or the Darwin user cache, with a folder per toolchain, SDK build, deployment target, compiler flags and target
- `metal -MD -MP` records each shader’s inputs during compilation. Their contents determine the AIR object name
- Added files can shadow earlier includes. `metal -M -MG` rescans those dependencies and shaders that read removed files
- Each compiled object updates the dependency list so an interrupted build resumes with the missing objects
- Debug records line tables and sources in both builds. Release omits them by default. Xcode overrides both through `MTL_ENABLE_DEBUG_INFO`
- SwiftPM and Nx read every `.cfg` under the target’s `Metal/` folder in path order after `metal.cfg`. Effects sets `-Os` in `Metal/compile.cfg`
- `metal.cfg` selects the Metal language revision and arithmetic defaults. The deployment target selects the minimum OS

### [04.1]-[SHADER_INPUTS]

- Within the package, `AuthoredRecord.followed(by:alignment:)` pads the first record to the next boundary and shifts the appended record’s field offsets with its bytes. The default is `RecordArena.alignment`. For consecutive print plates, pass `MemoryLayout<imaging_print_plate>.alignment` so the shader reads the next plate at its native stride
- Give each function in a stitched pipeline its own `FunctionLinkage.Chain.Step`. A string literal names a step with no constants. Use `.init(name, constants: values)` to specialize a step by constant index, even when another step calls the same function with different values. The chain’s `advance` function moves to the next record between calls
- A `.demand` surface with `.resize` gravity can draw a smaller preview when a newer value arrives during a slow frame. Encode into `SurfaceDrawing.target` and use its frame’s `context.pixelLength` for distances. The last value draws at full resolution. `EffectBudget.export` keeps every frame at full size
- `Noise.period` sets the loop duration in seconds. See [Looping noise](../libs/swift/ui/Effects/Effects.docc/Designs.md#015-looping_noise) for a repeating film background

## [05]-[TARGETS]

`@rasm/nx-swift` infers projects from `Package.swift`, `*.xcodeproj/project.xcproj`, and `*.xcworkspace/contents.xcworkspacedata`:

| [INDEX] | [PROJECT]             | [ROOT]                           | [TARGETS]                                                          |
| :-----: | :-------------------- | :------------------------------- | :----------------------------------------------------------------- |
|  [01]   | `Rasm-Package`        | `.config/xcode/Rasm.xcworkspace` | `build`, `check`, `build-for-testing`, `test`, `upgrade`, `clean`  |
|  [02]   | App projects          | App folder                       | `codegen`, `build`, `check`, `install`, `archive`, `pack`, `clean` |
|  [03]   | Suites with a host    | Suite folder                     | `test-host`, with `metadata.host` `metal` or `vision`              |
|  [04]   | `swift-benchmarks`    | `tests/benchmarks/swift`         | `check`, `test`, `upgrade`, `clean`                                |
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
- Debug builds keep DWARF in the objects. Installs still emit dSYMs. Running `dsymutil` on local test frameworks would try to copy Swift interfaces from the cache's virtual toolchain path
- `Rasm-Package:check` joins that analysis with SwiftLint for each module, including app libraries. Edits reach every dependent module
- App analysis covers its entry points, including `RelayMain.swift` and `RelayWidgetMain.swift`. The package owns analysis of their libraries
- Nx retains compiler records even when compilation fails. Missing inputs prompt incremental analysis, then a rebuild in `DerivedData-analysis` if records are still missing
- Module checks share the recovered log under a lock. A missing compiler invocation after recovery fails the check
- `test` builds and runs the test products of plan `Rasm-Package` in one cached task. It compiles every library and every suite without a host, so one run reports their compiler errors. Suites with a host compile in `build-for-testing` and `test-host`
- `build-for-testing` builds the suites with a host once for them to run. It leaves out portable suites and each library those suites alone import
- Each test build stages a new bundle. Its plan covers only part of the workspace, so `DISABLE_STALE_FILE_REMOVAL=YES` keeps Xcode from deleting other schemes' frameworks and Clang analysis reports. Ordinary builds and analysis still remove stale files
- Build tool plugins count as dependencies of the targets using them, with each file and folder their sources name by a path in the package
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
- C modules in a folder holding `CMakeLists.txt` under `libs/cpp` take their checks from that C++ project
- Manifest executable products get `install` into `~/.local/bin` and `pack` when they have an `Info.plist`
- Suites and benchmarks linking `Metal` or `MetalFX`, and benchmarks depending on a target holding `.metal` sources, take `metadata.host` `metal`
- Other suites and benchmarks linking `Vision` take `metadata.host` `vision`, as Vision selects its own compute device
- `test` skips each suite with a host, through `-skip-testing` or `swift test --skip`, and reads no suite only a hosted plan lists
- `project.pbxproj` without a `project.xcproj` beside it fails the graph
- Packages needing a newer SwiftPM than the selected toolchain stay out of the graph with a warning

Commands:
- `hk check <files...>` -> applies SwiftLint fixes, formats the edited files and reports remaining issues
- `nx build Rasm-Package` -> compiles the library and tool targets of the root package
- `nx test Rasm-Package` -> runs the root test plan, with optional `-c asan` or `-c tsan`
- `nx test Rasm-Package -- '-only-testing:<Target>/<Suite>/<test>()'` -> runs one test
- `nx test Rasm-Package --skip-nx-cache` -> runs again after a selector file outside the task's inputs changed under the same path
- `nx test-host <Target>MetalTests` -> runs GPU cases uncached through plan `Rasm-Package-Metal`
- `nx test-host DarwinExportsVisionTests` -> runs text and document recognition uncached
- Runs of a test plan end after 600 seconds, as one blocked test holds its whole suite, and sanitizer runs end by the allowance of each test
- When a test process ends early, Nx runs each test it was running once more, alone, to name the one that ended it. The run still fails
- `nx check <module>` -> uses the shared Xcode analysis and runs SwiftLint on the selected module
- `nx check Rasm-Package` -> analyzes the package and all its Swift modules in one graph. A separate build first duplicates work
- `nx build <App>` / `nx archive <App>` -> builds the launch configuration, or archives into `.artifacts/swift/<App>/archives/<scheme>/`
- `nx install <App>` -> stages an app and symbols using intermediates in `.artifacts/swift/<App>/installation/<scheme>/<configuration>`
- `nx install <App> -c debug` -> stages an unstripped Debug app
- `nx build <benchmark target>` -> builds one suite in Release. Checking its package compiles every suite, including the shader-backed graph in `InterfaceBenchmarks`
- `nx bench <benchmark target>` -> compares one suite with the merge base of HEAD. Use `docs/benchmarks/swift.md` for benchmark configurations
- `nx upgrade Rasm-Package` -> moves catalog lower bounds to the newest tags, prereleases included, and runs `swift package update`
- Its upgrade then relinks the workspace lock to the root lock and resolves through `xcodebuild`
- `nx clean Rasm-Package` -> clears SwiftPM build artifacts except checkouts and runs one `xcodebuild clean` across workspace schemes
- `nx clean <project> -c cache` -> also resets each SwiftPM scratch, and on `Rasm-Package` deletes the Xcode cache folders

## [06]-[TESTING]

Suites, fixtures, and runs:
- Suites use Swift Testing alone, as the plan's strict interop mode refuses XCTest
- `Package.swift` exports `Fixtures` without `Testing` so tests and benchmarks can share data. `TestSupport` stays internal
- `.temporaryFolder` and `.socketFolder` give each case its own folder, available through `try TemporaryFolder.current`
- `CaseResource.provide` owns setup and cleanup. The `Scoped` trait exposes the resource through `current` for the case's lifetime
- `TestClock` advances registered sleeps and `ImmediateClock` skips them. `HeldClock` calls `pause` only for a positive remaining delay
- `ManualExecutor.runUntilIdle()` drains queued jobs. `release()` forwards pending and future jobs to the global executor
- `withService` starts the body when the service signals readiness and throws `ServiceEndedEarly` if the service returns first
- Use `LinePeer` to talk to the service over a real connection
- GPU cases go in `<Target>MetalTests`, which plan `Rasm-Package-Metal` lists and the default plan leaves out
- Plans list whole targets
- `suiteArtifacts` in `.config/nx.json` builds a CMake library before a suite and passes its folder in a variable, `MATERIALS_LIBRARY` for `MaterialsMetalTests`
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
- Nx publishes from `$CACHE_DIR/xcode/<project>/Results` to `.artifacts/swift/<project>/results/<scheme>-<plan>[-<suite>][-<configuration>]/`
- Open `1.xcresult` for the original run. When a test process ends early, Nx names the interrupted test from that bundle and runs the remaining tests one at a time into `2.xcresult`, then once more into `3.xcresult`
- A first run that ends early without naming a test runs again whole, one test at a time. The task fails with every recorded failure even when the remaining tests pass
- Use `docs/benchmarks/swift.md` for Swift benchmarks

## [07]-[PUBLISHING]

Use `swift:swift-build` for SwiftPM rules on packages clients take by version.

Apps are release projects:
- `MARKETING_VERSION` in project `build-settings` of each `project.xcproj` is the version, and `CURRENT_PROJECT_VERSION` reads it
- Version actions write `MARKETING_VERSION` into project `build-settings`, and read the current version from the Sparkle appcast
- Apps sign with `CODE_SIGN_STYLE = Manual` and the SDK's `Apple Development` identity under `DEVELOPMENT_TEAM` of `app.xcconfig`
- `sign-server.sh` signs the embedded server with its LaunchAgent label, `<bundle id>.server`, and `allow-jit`, adding `get-task-allow` outside deployment builds
- The LaunchAgent reads its address from the `.mcp.json` listed in the script phase. Its signing constraint uses the app’s development team. `SERVER_EXIT_TIMEOUT` in `app.xcconfig` sets the shutdown interval in seconds
- `pack` zips the archived app. With `-c release`, it exports with Developer ID, signs and notarizes the `.dmg`, then staples the ticket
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
2. Add `library("<path>", [<dependencies>])` to `exported` under its category, with suite field `nil`, `[]`, or a list
3. Create the suite folder at `tests/` joined with the target's path when the suite field is not `nil`
4. Run `nx sync`, which adds the target to scheme `Rasm-Package`, its suite to the test plan, and the workspace references

Add shaders to a target:
1. Place `.metal` sources in the target's `Metal/` folder
2. Add `shaders: true` to its `library(...)` call
3. Put compiler flags it alone needs in `Metal/compile.cfg`
4. Run `nx sync`

Add an effect from another package:
1. Give the target `Effects` as a dependency, `exclude: ["Metal"]` and `plugins: [.plugin(name: "MetalShaderPlugin", package: "Rasm")]`
2. Write the effect in one file of `Metal/`: `#include "view.h"`, a record, its function `drawn(record, site)`, `INSTANTIATE_EFFECT(record)` for textures and `INSTANTIATE_VIEW(record)` for views
3. State the record as a Swift struct of the same name and layout, and return `EffectDraw(record, in: ShaderBundle(.module, digest: shaderInterfaceDigest))` from a `DrawnEffect`
4. Take a `Varying` where a field may drive a number, and pass its `members(at:)` as `members:`
5. Keep its members `Codable`, so a `Design` stores it with no registration, and put `@DefaultedCodable` before the type. Follow [Designs](../libs/swift/ui/Effects/Effects.docc/Designs.md)

Add a C module:
1. For a native package under `libs/cpp`, follow [the C++ module rules](architecture/Cpp.md#03-entry_files). A new source, shader or preset in the package needs no manifest entry
2. For a private SwiftPM module, add it to `internalTargets` under `[NATIVE]`. A compiled target uses `include/` or its `publicHeadersPath`. A system library takes the folder holding its map
3. Declare the module as a direct dependency of each Swift target that imports its types, and in `presets:` of the one extending its records
4. Run `nx sync`

Add an app:
1. Add its library target at `products/<category>/<app>` to `exported` under `[APPLICATIONS]`
2. Exclude files only the app builds from that target
3. Write `<App>.xcodeproj/project.xcproj` with `app.xcconfig` for both configurations and a `packages` row pointing at the root
4. Link the library product in `package-product-members`. Set `CODE_SIGN_ENTITLEMENTS` and `INFOPLIST_FILE` at the narrowest shared scope
5. Set `MARKETING_VERSION` in project `build-settings`
6. Add the app icon master and its resources row, following `docs/Icons.md`
7. Add a shared scheme under `<App>.xcodeproj/xcshareddata/xcschemes/` with a Debug launch action. Archives inherit the project's Release configuration
8. Run `nx sync`, which adds the project to the workspace

Remove an app:
1. Remove its library target, project and workspace `FileRef` together. Nx reads each referenced project before it can run the sync generator
2. Run `nx sync` to refresh the package scheme and default test plan

Add an app extension:
1. Add a library target at `products/<category>/<app>/<Extension>` to `exported`, excluding it from the app target
2. Keep extension views, providers, and shared values in that library, with its `@main` file and `Info.plist` excluded beside them
3. Add an `app-extension` target named after the library, setting `PRODUCT_NAME` to `<App>.<Extension>`, `ENABLE_APP_SANDBOX`, and `SKIP_INSTALL`
4. Add that target to `dependencies` and its product to a named `copy` phase at `plugins-directory`, as Xcode refuses unnamed phases
5. Share files through an app group named `$(TeamIdentifierPrefix)<bundle id>` in one shared entitlements file, needing no provisioning profile
6. Set `LM_SKIP_METADATA_EXTRACTION[target=<Library>] = NO` when it holds App Intents

Add a dependency:
1. Add `(.package(url: "<url>", from: "<newest tag>"), [<products>])` to `catalog` under its field divider
2. Name each product as a string in target dependency lists
3. Run `nx upgrade Rasm-Package` to resolve it into `Package.resolved`
4. Run `nx upgrade` on `DarwinExports` and `swift-benchmarks` to resolve the root dependencies in each standalone lockfile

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
- Create a suite under `Benchmarks/<Suite>Benchmarks/` and list its products in `suite` in `tests/benchmarks/swift/Package.swift`
- For Metal cases, add a `Workload` to its family under `Benchmarks/MetalBenchmarks/`. `MetalBenchmarks.swift` registers each list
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
- Wrong dialect in a compiled Clang target -> apply `cSettings` to C and Objective-C and `cxxSettings` to C++ and Objective-C++
- Clang warning in a C-family target -> fix the source, as `disabledClangWarnings` holds groups that flag correct code alone
- Objective-C++ in `MacOSSPI` uses Clang modules. Xcode reads `CLANG_DISABLE_CXX_MODULES = NO` from the workspace. The package enables `-fcxx-modules` for SwiftPM clients outside the workspace so Clang uses the module cache that SwiftPM supplies.
- Metal accepts only one `--config` -> pass the shared configuration there and each target response file through `@file`
- Settings needed by both SwiftPM and Xcode -> use the package or target Metal configuration. SwiftPM does not load the Xcode overrides
- `MTL_ENABLE_DEBUG_INFO` outside `[config=Debug]` -> keep line tables Debug-scoped, as Release metallibs stay small and validate
- `ALWAYS_SEARCH_USER_PATHS` row deleted as a default -> keep it, as its xcspec default differs
- `SILProfiler` assertion while emitting a module -> keep `codeCoverage` off in each plan
- `build-for-testing` passes while a library or suite does not compile -> run `test`, as the hosted plan reaches part of the package
- Build fails without an `error:` line -> search its output for `Stack dump:`, as the compiler crashed on the file named below it
- Suite fails with `reference to type … broken by a context change` -> call the app delegate as `any NSApplicationDelegate`, as naming its class makes the compiler load each type AppKit's protocol mentions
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
