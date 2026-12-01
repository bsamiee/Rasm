# [WORKSPACE]

C++ packages, their CMake tree, and the native bindings built from them.

## [01]-[TREE]

Root `CMakeLists.txt` adds every package and suite to one tree:
- Root adds each outermost `CMakeLists.txt` under `libs/cpp/*` and `libs/cpp/*/*`, and leaves a nested one for its member to add or configure apart
- Suites under `tests/libs/cpp/*` and `tests/libs/cpp/*/*` follow the members, with testing enabled in every preset
- `CMAKE_MODULE_PATH` holds `.config/cmake` and `tests/support/cpp`, and `CMAKE_PROJECT_INCLUDE` runs `package.cmake` after each `project()`
- `CMAKE_PREFIX_PATH` holds `.config/cmake`, where `find_package` reads folder `rhino_sdk_cpp/`, the config package of an SDK no vcpkg port provides
- Header file sets take base directory `libs/cpp`, so an include names its file's path there, in the tree and installed alike (`"rhino/runtime/runtime.h"`)
- Include folder `libs/cpp` also serves packages a target links no library of, which the link refuses
- `CMAKE_COMPILE_WARNING_AS_ERROR` and `CMAKE_LINK_WARNING_AS_ERROR` fail each build on any compiler or linker warning, and `CMAKE_LINK_LIBRARIES_ONLY_TARGETS` refuses a link item naming no target
- Preset `tree` makes each CMake diagnostic category a configure error but `uninitialized` and `unusedCli`, as `Catch2Targets.cmake` and the empty `default` tree raise them
- Root configure depends on `.config/cmake/triplets/llvm.cmake`, which the `xcode` and `unreal` triplets include
- Root configure depends on each file under `.config/cmake/ports`, which vcpkg reads outside CMake, so a port edit reaches each tree's Nx inputs
- Port `oidn` builds the Metal device alone, as Rhino's own OIDN of the same release holds the CPU device alone
- `oidn` builds dynamic through `vcpkg_check_linkage(ONLY_DYNAMIC_LIBRARY)`, as .NET loads it by file name and its core loads the device module beside it
- `oidn` takes library name `rasm-oidn` unversioned, so its dylibs take install names no Rhino image holds
- `oidn` installs `librasm-oidn.dylib`, `librasm-oidn_core.dylib`, and `librasm-oidn_device_metal.dylib`
- `OIDN_API_NAMESPACE` stays unset, as ClangSharp writes a namespaced function's Mach-O symbol (`__ZN...`) as its entry point
- .NET resolves that entry point through `dlsym`, which takes the name without its leading underscore
- Rhino's own OIDN images define no weak symbol, so each image binds its `oidn` symbols by install name
- Rules reach C++ through compiler warnings and clang-tidy alone, as ast-grep fails on C++26 forms and on Objective-C++

Packages sit in one folder per vendor or field:

```text
libs/cpp/
├── <vendor>/                     One vendor's SDK, a folder per SDK concept
│   └── <concept>/                C interface, units, and state of one concept
└── <field>/<package>/            One concept of a field, naming no vendor
tests/libs/cpp/
└── <package>/<suite>/
```

- Vendor packages are their vendor folder, as one SDK states every concept they hold, and `libs/cpp/rhino` is `rasm-rhino`
- Packages hold no template folder, `PLACEMENT.txt`, or `.gitkeep`, and a vendor folder keeps `.gitkeep` until its first file
- Vendor packages link field packages, and no field package links a vendor's

`vcpkg.json` is the one manifest of every package:
- `builtin-baseline` pins each port's version, and target `upgrade--vcpkg` moves it with `vcpkg x-update-baseline`
- Features are catalog rows, each holding its port (`highway` under `hwy`) and a description of its role
- Family presets select their rows through `VCPKG_MANIFEST_FEATURES`, `llvm` taking `catch2` and `magic-enum`, `xcode` taking `boost-scope` and `magic-enum` for `rasm-rhino` and `openimagedenoise` for `Rasm.Metal`
- Features install their port in the families selecting them alone, so a row costs no build elsewhere
- `dependencies` stays empty, as vcpkg builds a port there on every configure of every family
- `HWY_DYNAMIC_DISPATCH` indexes its target table in the calling unit, so a dispatch call sits inside its package's `unsafe_buffer_usage` region
- `vcpkg-configuration` names `.config/cmake/triplets` as the overlay triplets and `.config/cmake/ports` as the overlay ports, and hk step `vcpkg` formats the file through `vcpkg format-manifest`
- Overlay port `oidn` builds Open Image Denoise, as vcpkg's registry holds no `oidn` port
- Overlay ports a preset installs are Nx projects named by their port, whose `build--cmake` configures the tree and outputs each file vcpkg lists for the port
- `oidn` builds from the release source archive, which holds the trained weights its tag archive leaves out
- Preset `tree` stages ports under `.cache/vcpkg/<preset>`, as each C++ task configures its preset first and tasks of different presets run at once

## [02]-[FAMILIES]

Families are configure presets of `CMakePresets.json` whose vcpkg triplet `.config/cmake/triplets/<family>.cmake` chainloads `.config/cmake/toolchains/<family>.cmake`, and each preset fixes one configuration:

| [INDEX] | [PRESET]     | [FAMILY] | [CONFIGURATION]  | [ADDS]                                        |
| :-----: | :----------- | :------- | :--------------- | :-------------------------------------------- |
|  [01]   | `default`    | `llvm`   | `Debug`          | `ctest` suites                                |
|  [02]   | `release`    | `llvm`   | `Release`        | Suites, `bench` benchmarks, `TXZ` package     |
|  [03]   | `asan`       | `llvm`   | `RelWithDebInfo` | `address;undefined`, five more UBSan groups   |
|  [04]   | `tsan`       | `llvm`   | `RelWithDebInfo` | Sanitizer `thread`, Darwin and Linux alone    |
|  [05]   | `fuzz`       | `llvm`   | `RelWithDebInfo` | `fuzzer-no-link` and `asan` sanitizers        |
|  [06]   | `lint`       | `llvm`   | `Debug`          | `clang-tidy` launchers, header-set checks     |
|  [07]   | `unreal`     | `unreal` | `Release`        | C++20, a build folder per engine root         |
|  [08]   | `xcode`      | `xcode`  | `RelWithDebInfo` | Package `rhino_sdk_cpp`, consumer tests       |
|  [09]   | `xcode-asan` | `xcode`  | `RelWithDebInfo` | `address;undefined;nullability;local-bounds`  |
|  [10]   | `xcode-lint` | `xcode`  | `Debug`          | `rhino_sdk_cpp`, launchers, header-set checks |

Each family builds what its toolchain serves:
- `llvm` builds portable packages, suites, fuzz targets, and named modules
- `xcode` builds portable packages, OS packages, and `libs/cpp/rhino`
- `unreal` builds the portable packages an Unreal plug-in names in its `.uplugin` `nx.packages`
- Portable packages build in every family, so they hold members each family's library and standard has, and import no named module
- `typegen--cmake` configures each available workflow preset and records its tree, and graphs read the File API reply of each recorded tree
- Projects take as Nx configuration each workflow holding their `project()` with a target or test (`@rasm/nx-cmake`)
- Workflows whose preset sets `CMAKE_<LANG>_CLANG_TIDY` give `check` and `fix` configurations alone, so a member holding header verification alone infers no `build`
- Workspace data holding no recorded tree (a clone, `nx reset`) lists no C++ project until `nx run-many -t typegen--cmake` runs
- Every C++ task runs `cmake --preset` first, so a refused configure fails that task alone and graphs keep the last reply
- Each target defaults to its first workflow holding the project's tests, else its first, and `typegen--cmake` alone takes a workflow building outside the workspace
- Members return before `project()` under `if(CMAKE_DISABLE_FIND_PACKAGE_<P> OR ...)` over each package their calls and linked members require, as configure refuses either
- Suites return before `project()` when the member they link is no target, as the root adds them after every member
- Suites requiring Catch2 return before `project()` where `CMAKE_DISABLE_FIND_PACKAGE_Catch2` is set, so a preset disabling `Catch2` holds no suite
- Targets linking, compiling against, or depending on another project's target draw an Nx edge, static from the list file opening the call (`@rasm/nx-cmake`)
- `tree` sets `CMAKE_DISABLE_FIND_PACKAGE_rhino_sdk_cpp` and `xcode` clears it, so a member requiring the Rhino SDK builds in `xcode` alone and enters macOS graphs alone
- `xcode` and `unreal` set `CMAKE_DISABLE_FIND_PACKAGE_Catch2`, so Catch2 suites build in `llvm` alone, and `xcode` runs the consumer test of a package requiring `rhino_sdk_cpp`
- `xcode` disables Catch2 until Xcode's libc++ accepts Catch2 comparing non-void `std::expected` values, where its `operator==` constraint recurses
- `xcode-asan` builds `librasm-rhino.dylib` for Rhino's own .NET host and takes no test step, as no suite of `xcode` runs package code
- `xcode-asan` leaves out `implicit-conversion` and `float-divide-by-zero`, as inline code of SDK headers compiles into the library
- `tree` sets `CMAKE_CXX_SCAN_FOR_MODULES` off for every family, so named modules build in a target turning `CXX_SCAN_FOR_MODULES` on, in code `llvm` alone builds (suites, fuzz harnesses, tools)
- `tidy` sets `CMAKE_VERIFY_INTERFACE_HEADER_SETS` and `CMAKE_VERIFY_PRIVATE_HEADER_SETS`, and `package.cmake` adds `<target>_verify_header_sets` to `all`, so `lint` and `xcode-lint` compile each header of a member's file sets alone
- Interface headers state source property `LANGUAGE` `C`, so verification compiles each as C17 (`CMAKE_C_STANDARD` of `tree`) and units include it as Objective-C++
- `package.cmake` turns `-Wnullability-extension` off for C and C++ in verification builds alone
- C and C++ call the nullability qualifiers of an interface header an extension, and suites verify interface headers as C++
- `package.cmake` makes each member source depend on the clang-tidy program and `--config-file` its launcher names, so a config or tool change lints every unit again
- Members take `package.cmake`'s warning set as target options, so a member's CMake names no warning flag
- `package.cmake` exports the prefix `rasm_` from each shared member, through the version script `exports.map` it writes on Linux
- `package.cmake` removes `<library>.dSYM` and runs the compiler's `dsymutil` after each shared or module library links on macOS, in every configuration, lint builds aside
- `build--cmake` caches the artifacts CMake's codemodel names, so a cache hit restores no dSYM
- `.clangd` reads database `.artifacts/cmake/lint` for `libs/cpp` and `tests/libs/cpp` and `.artifacts/cmake/xcode` for `libs/cpp/rhino`, whose `.hpp` headers parse as Objective-C++ and whose interface headers parse as C17
- `.clangd` parses Metal files as C++17 and reports none of their diagnostics

## [03]-[TOOLCHAINS]

Toolchain files decide the compiler and standard library of a family's members, and of the vcpkg ports its triplet builds static and release:
- `llvm` runs the first `clang++` on `PATH`, mise's LLVM row, and links that release's libc++ privately on macOS and Linux
- `llvm` links through LLD on Linux and through Xcode's `ld`, which `xcrun --find ld` names, on macOS, as conda-forge's clang otherwise drives its own older ld64
- `llvm` compiles Linux builds with `-glldb`, as Clang's Linux default tunes DWARF for GDB and writes a class definition beside its constructor alone
- `xcode` adds `-fexperimental-library` and libc++'s enforced assertion semantic to `clang.cmake`, and links the system libc++
- `xcode` builds for the host architecture, as the deployment target's macOS runs on arm64 alone
- `unreal` compiles for the engine at `UNREAL_ENGINE_ROOT` as that engine compiles its modules
- Each toolchain includes `.config/cmake/toolchains/clang.cmake`, which gives Objective-C++ the C++ flags and includes `hardening.cmake`
- On macOS, `clang.cmake` takes Apple clang (`/usr/bin/clang`, `/usr/bin/clang++`) where its family names no compiler
- On macOS, `clang.cmake` takes `.config/xcode.xcconfig`'s `MACOSX_DEPLOYMENT_TARGET` where its family names no deployment target
- `clang.cmake` records source paths relative to the source tree (`-ffile-prefix-map`, `-ffile-compilation-dir`), so a dSYM binds a checkout path on every machine
- `clang.cmake` adds `-g` to `Release`, and every preset writes debug info
- `clang.cmake` adds `-gkey-instructions` to `Release` and `RelWithDebInfo` where it takes Apple clang, which leaves it off where LLVM's clang turns it on, and steps skip interleaved instructions
- Toolchain files scope scratch names in `block(SCOPE_FOR VARIABLES PROPAGATE <result>)`, and those holding loops set policy version 4.5, as vcpkg includes them under 3.16
- `.config/cmake/toolchains/hardening.cmake` holds every hardening and sanitizer flag of C and C++ units in every family, `-ffp-contract=off` among them
- Sanitizer builds take `-fno-omit-frame-pointer` for Linux x86_64's AddressSanitizer unwinder and `-fno-optimize-sibling-calls` for each caller in a report's stack
- Hardening defines `_MSVC_STL_HARDENING` on Windows, where `llvm` compiles against the MSVC STL, and a libc++ mode on every other host
- Nx hashes into a project `CMAKE_SYSTEM_ENVIRONMENT_ID` and the toolchains, triplets, and other workspace files its workflows' configures read, as CMake's File API lists them
- Mise `[env]` sets `CMAKE_SYSTEM_ENVIRONMENT_ACTION` to `REFRESH` and `CMAKE_SYSTEM_ENVIRONMENT_ID` to a hash of `SDKROOT` and cmake, ninja, LLVM, vcpkg, and `rhino_sdk_cpp` releases
- Changed identities refresh the tree, as its cache keeps `_INIT` flags, dropped preset variables, and the compiler `find_program` found

## [04]-[RHINO_SDK]

mise installs the newest `rhino_sdk_cpp` tag through row `http:rhino-sdk-cpp` at `RHINO_SDK_CPP_ROOT`, and config package `.config/cmake/rhino_sdk_cpp/` reads it there:
- Every search passes `PATHS ENV RHINO_SDK_CPP_ROOT NO_DEFAULT_PATH`, so no other SDK install mixes in
- `rhino_sdk_cpp-config-version.cmake` reads the version from `Version.h` and accepts a requested version up to it, as Rhino loads plug-ins of its own service release or an older one
- Both files set policy version 4.5, and the config keeps scratch names in `block()`, as `rasm-rhino` installs both and a consumer's configure runs them
- `rhino_sdk_cpp::RhCore`, `::OpenNURBS`, and `::RhMaterialEditor` are the imported targets of `lib/`, and `rasm-rhino` links each
- `rhino_sdk_cpp::RhCore` gives `OBJCXX` units the settings of `Base.xcconfig`, defines of `Debug.xcconfig` under `Debug` and of `Release.xcconfig` elsewhere, and the SDK's precompiled headers
- Each xcconfig file and `Version.h` join `CMAKE_CONFIGURE_DEPENDS`, so an SDK release configures the tree again
- Preset `tidy` sets `CMAKE_DISABLE_PRECOMPILE_HEADERS`
- No Apple framework target exists, as `rasm-rhino` names Metal protocol types alone

## [05]-[RASM_RHINO]

Package `rasm-rhino` builds `librasm-rhino.dylib` in namespace `rasm::rhino`, and covers what RhinoCommon cannot reach, a capability C# reaches staying in C#:
- Concept folders are `runtime`, `input`, `ui`, `display`, `document`, `events`, `grips`, `gumball`, `cages`, `modeling`, and `widgets`, each holding its interface header `<concept>/<concept>.h` and its `.mm` units, and `display` also the display list header `lists.h`
- `input`, `ui`, `display`, `events`, `grips`, and `widgets` hold what lives between calls in a `state.hpp`, and `runtime/library.mm` constructs each state
- `runtime/session.hpp` forward-declares those states, and `runtime/library.mm`, constructing each, includes every `state.hpp`
- `runtime/runtime.h` is the shared interface header, with the status, session, and value aggregates every concept reads
- `runtime/status.hpp`, `handles.hpp`, `callbacks.hpp`, and `decoding.hpp` name no SDK type, so suites compile them in the `llvm` family
- `runtime/status.hpp` holds `Refusal` and the `status_of` overloads an entry answers through
- `runtime/handles.hpp` holds `Pool` and a global `operator==` for `RasmRhinoHandle`, as a C struct takes no defaulted member or friend comparison
- `runtime/callbacks.hpp` holds `Registration`, whose `ask` and `tell` hold a copy of the context for the call, so a removal during a call leaves the context it reads
- `runtime/decoding.hpp` holds the forms of elements, aggregates, enumerations, and flag sets, `all` and `build_from` refusing with the first refused part
- `enumerator_of` and `flag_set_of` accept the enumerators and flag bits magic_enum reflects from an enumeration's declaration, and a mask of no bit, which no `FlagBits` enumeration names
- `runtime/interop.hpp` holds the document and object lookups, `identity_of` of a document object, and the scalar and geometry decoders
- `valid` and `positive` refuse openNURBS's unset values through `ON_IsValid`
- `runtime/main_thread.hpp` holds `post`, through which every concept runs work in the main run loop's common modes, which nested run loops run too
- `post` moves its work into a heap object its block alone owns, so the work ends on the main thread once it runs
- `runtime/main_thread.hpp` holds `Timer`, a run loop timer in the main run loop's common modes that each `arm` replaces and its owner's end invalidates
- `runtime/main_thread.hpp` holds `ProtectedRegion`, and an object retired through it ends through `post` once no region is in progress
- `runtime` opens namespace `rasm::rhino`, and every other concept `rasm::rhino::<concept>`, which resolves `runtime` unqualified
- Interface headers are the public `HEADERS` file set, and file set `private_headers` holds each `.hpp`
- `install(TARGETS)` puts interface headers under `${CMAKE_INSTALL_INCLUDEDIR}/rhino`, and `rasm-rhino.cps` names `${CMAKE_INSTALL_INCLUDEDIR}` as the include directory
- `rasm-rhino.cps` requires `rhino_sdk_cpp`, so the install puts its config package under `${CMAKE_INSTALL_LIBDIR}/cmake/rhino_sdk_cpp`, read from a consumer's `RHINO_SDK_CPP_ROOT`
- Project `rasm-rhino` states no `COMPAT_VERSION`, so its `.cps` file provides its own version alone
- Package preset `xcode` packs the install tree, its library stripped, as a `TXZ`, and release version actions move `project(VERSION)` by the package's own commits

Interface headers of the package take one form per decision:

| [INDEX] | [DECISION]                  | [FORM]                                                                                |
| :-----: | :-------------------------- | :------------------------------------------------------------------------------------ |
|  [01]   | Entry names                 | `rasm_rhino_<concept>_<object>_<verb>`, queries ending `_read`                        |
|  [02]   | Creating entries            | SDK's verb where they wrap an SDK function (`rasm_rhino_modeling_radius_spline_make`) |
|  [03]   | Type names                  | `RasmRhino<Kind>`                                                                     |
|  [04]   | Results                     | `RasmRhinoStatus` return, out parameters written on `Done` alone                      |
|  [05]   | Flags                       | `uint32_t` mask beside a `<Kind>FlagBits` enumeration                                 |
|  [06]   | Documents, document objects | Runtime serial, `RasmRhinoObject` of serial and object id                             |
|  [07]   | Engines                     | `RasmRhinoHandle` of index, generation, and pool serial, in a `Pool` of the session   |
|  [08]   | Objects their creator ends  | Opaque pointer a creating entry writes and an ending entry adopts                     |
|  [09]   | SDK objects C# holds        | Pointer lent for the call, taken from RhinoCommon's `Interop`                         |
|  [10]   | Geometry leaving            | Heap object `Interop.CreateFromNativePointer` adopts                                  |
|  [11]   | Callbacks                   | `on(context, event)` beside `released(context)`, ended by `rasm_rhino_release`        |
|  [12]   | Threads                     | Rhino's main thread, where C# runs each call and `rasm_rhino_open` alone succeeds     |
|  [13]   | Version                     | Digest of every interface header, compared by `rasm_rhino_open`                       |
|  [14]   | SDK booleans                | `uint8_t`, nonzero for true, as C states no `bool` width a binding reads              |
|  [15]   | Pointers                    | Nonnull between `RASM_RHINO_BEGIN` and `RASM_RHINO_END`, `_Nullable` written          |
|  [16]   | Exceptions                  | `__attribute__((nothrow))` on each entry, definitions `noexcept`                      |

- `RASM_RHINO_BEGIN` and `RASM_RHINO_END` of `runtime/runtime.h` open `extern "C"` in C++ and a `clang assume_nonnull` region, which skips multi-level pointers, so each level of one stays written
- `nothrow` stays on each entry, as `#pragma clang attribute` attaches it to the declaration and leaves the function type without the exception specification a `noexcept` definition must match
- `RasmRhinoStatus` holds `Done`, `Declined`, `Missing`, `Invalid`, `OutOfRange`, `Mismatched`, and `Unsupported`, and `Refusal` and C#'s `RhinoReason` hold every one but `Done` by its name
- `Declined` states that Rhino refused the operation, or that a handler leaves its event to Rhino's own handling
- `RasmRhinoSession` owns every concept's state
- `rasm_rhino_open` refuses `Declined` off Rhino's main thread, `Unsupported` unless interface digest and SDK release match, `Invalid` for a nil product id
- Interface digests are the first 64 bits of the SHA-256 `digest.cmake` takes over each header's sorted `<sha256>  <path>` line, and both builds run it
- Renaming an interface header, swapping content between headers, or editing any header changes the digest
- `RASM_RHINO_INTERFACE_DIGEST` reaches `runtime/library.mm` and each target linking the package, and an edited interface header configures the tree again
- Class identities derive from the product's plug-in id, so each product's copy of the library registers classes of its own
- `released` runs once, after every call in flight returned, as each call holds its own copy of the context
- Event watchers answer `Missing` where their subscription went during the call, and an engine reads an event's answer after `Done` alone
- `rasm_rhino_close` ends every registration, so an engine Rhino destroys later calls nothing
- Registrations end at once on the main thread outside every `ProtectedRegion`, and on the next main run loop turn elsewhere
- `Pool` stamps each handle with the serial its session numbers it by at open, so a handle of another pool of the session answers `Mismatched`
- Callers pass a handle only to the session that issued it, as every session numbers its pools from 1
- `rasm_rhino_release` asks each concept's ending in `runtime/library.mm` in turn, and the first answer other than `Mismatched` is its own
- Every pool is read and written on the main thread
- Watchers Rhino calls on another thread post their event through `post`, capturing the watcher, which lives for the process
- Posted events look their subscription up again on the main run loop
- Overlay gestures end before another begins: pending wheel steps commit, a press or hold reverts, and none begins while the canvas command runs
- Wheel steps without a scroll phase commit once `commit_delay` seconds of `RasmRhinoOverlay` pass with no further step
- `elements_of` of `runtime/decoding.hpp` holds the package's `unsafe_buffer_usage` region, and `runtime/interop.hpp` the layout asserts against SDK types

## [06]-[BINDINGS]

Target `GenerateBindings` of `.config/ClangSharp.targets` runs ClangSharpPInvokeGenerator over a project's `BindingHeader` items into one `<MethodClassName>.g.cs` per method class, and `Rasm.Rhino.csproj` binds every interface header into one `NativeMethods.g.cs`:
- Root `Directory.Build.targets` imports `ClangSharp.targets` into every project, as an import condition reads no `BindingHeader` item
- `Rasm.Metal.csproj` packs it at `buildTransitive/ClangSharp.targets`, which `Rasm.Metal.targets` imports for a package consumer embedding a Metal library
- NuGet imports `buildTransitive/<package_id>.targets` of a package alone, and nothing of a project reference
- `BindingHeader` rows of one method class state one namespace, access, library path, include directory, and using, and `NxImplicitDependency` names a header's writer
- `BindingRemap` rows name their set by `MethodClassName`, and `ListBindingInputs` refuses a row naming a set no header states
- Sets with a library path generate `[assembly: DisableRuntimeMarshalling]`, so a project binds every library through one set
- Generator releases follow the `latest` mise row, and resource directories come from `clang++` on `PATH`, so generation, clang-tidy, and clang-format read one LLVM major
- On macOS hosts alone the command sets `DYLD_FALLBACK_LIBRARY_PATH` to that LLVM's `lib/` folder inside the shell, as SIP strips it from `/bin/sh`
- `ListBindingInputs` writes each set's arguments under the generator's `--version` lines to `<MethodClassName>.rsp`, the generator's response file
- Sets generate again once their response file, a header, a header of their include directory, or `ClangSharp.targets` changes
- `GenerateBindings` inputs name every `BindingHeader`, so Nx hashes a header outside the project folder
- `ReadInterfaceHeaders` of `Rasm.Rhino.csproj` writes constant `NativeMethods.InterfaceDigest` from `digest.cmake` on every build, as a renamed header changes no header's time
- Generation passes no `codegen` level, as the generator's default is the .NET release the repository targets
- Section `[NativeMethods.g.cs]` of `.editorconfig` disables CS0649, and `.config/.globalconfig` disables CS8524
- `BindingRemap` rows bind each aggregate or scalar to the RhinoCommon or `System.Drawing` value type of its layout
- `ReadInterfaceHeaders` adds a `BindingRemap` row binding each `<Kind>Flags` mask of an interface header to its `FlagBits` enumeration, `Attribute` `System.Flags`
- Rows name a RhinoCommon type as its namespace's members do (`PickStyle`, `DimensionStyle.ArrowType`)
- Row `Namespace` metadata reaches `--with-using`, which imports it at the generated file's top level
- `Rhino` names RhinoCommon's namespace at the generated file's top level, and not `Rasm.Rhino`
- Rows naming a type a global using already imports (`Rhino.Geometry`, `System`) state no namespace
- `System.Drawing` types keep their namespace, as importing it would make `Point` meet `Rhino.Geometry.Point` and `Font` meet `Rhino.DocObjects.Font`
- Font rows name `Rhino.DocObjects.Font` unqualified
- Projects copying package files copy each `NativeAsset` row of the SDK's runtime identifier and their `NativePreset`, through root `Directory.Build.targets`
- `NativeAsset` rows with `Preset` metadata hold a build a project takes through property `NativePreset`, and none packs
- `NativeAsset` rows name the C++ or port project writing them in `NxImplicitDependency`, and `build--dotnet` builds those of the host's runtime identifier first
- Builds with `DebugSymbols` copy each native library's dSYM beside it, and `Release` builds and packs take the library alone
- `librasm-rhino.dylib` sits beside `Rasm.Rhino.dll` in a `.rhp`'s `lib/` and a test project's output, and packs at `runtimes/osx-arm64/native/`
- `Rasm.Metal.csproj` binds `oidn.h` and `config.h` of the `xcode` tree's installed `oidn` port into `Rasm.Metal.Denoising.NativeMethods`, refusing a build where `nx build oidn` wrote no header
- `librasm-oidn` libraries are `NativeAsset` rows of the `xcode` and `xcode-asan` trees with implicit dependency `oidn`
- `librasm-oidn` libraries copy beside `Rasm.Metal.dll`, where the core loads the Metal device module from its own folder

`Rasm.Rhino/Native.cs` holds the managed side of every entry:
- `NativeSession.Open` passes the product's plug-in id and `NativeMethods.InterfaceDigest` to `rasm_rhino_open`
- `NativeSession` is the `SafeHandle` that `Session` disposes on Rhino's UI thread
- `NativeSession.Call` holds its session through `DangerousAddRef`, which alone tells a closed session, and answers `Missing` for one
- `ToFin` maps each status onto the `RhinoReason` of the same name, beside the subject its caller passes
- `Native.Call`, `Native.Find`, `Native.Made`, and `Native.Acquire` run each native call on Rhino's UI thread through `.OnUiThread()`
- `Native.Made` adopts the geometry an entry writes inside its call's answer, so no pointer leaves that call unowned
- `Native.Acquire` holds each engine as a scoped resource whose release calls `rasm_rhino_release` on its issuing session, taking `Missing` as an engine Rhino destroyed
- `Native.Register` passes its context to a registering entry and holds the engine through `Native.Acquire`
- `Native.Dispatch` and `Native.Released` each run in one `Session.Run`, and `Dispatch` answers `Declined` where its handler fails
- Registration contexts end through one rule, disposing an `IDisposable` target and then freeing the handle
- Contexts end in `Native.Released` after the last call, and in `Native.Register` where the registering entry answers other than `Done`
- Analyzer RASM2204 requires one `Session.Run` per `[UnmanagedCallersOnly]` body

## [07]-[CHECKS]

Every finding fails its run, and `.config/.clang-tidy` states each check, option, and query check with its reason:
- `nx check <project>` builds a project's targets in the tree of a workflow whose preset sets `CMAKE_<LANG>_CLANG_TIDY` (`lint` for `llvm`, `xcode-lint` for `xcode`)
- Lint builds run clang-tidy beside each compile with `--experimental-custom-checks` and `--config-file=.config/.clang-tidy`
- `nx fix <project>` builds in a tree of its own under `clang-tidy-fixes` of the lint tree, findings as warnings, then applies each exported fix-it through `clang-apply-replacements --format`
- `hk fix <paths>` formats C++, Objective-C++, and Metal units through clang-format and root `.clang-format`, and runs no clang-tidy
- Every unit of `libs/cpp` is linted and every removal rebuilds its consumers, so `attribute-ban` keeps out attributes a check or an export list states (`[[nodiscard]]`, `[[deprecated]]`, `gnu::visibility`)

## [08]-[TESTS]

`tests/support/cpp/tests.cmake` declares the test kinds a suite adds:
- `add_catch_tests` links a suite's units to Catch2 and registers each test case with CTest under label `catch`
- `add_reject_tests` compiles each case expecting a refusal, reading its object's command from `compile_commands.json` in `reject.cmake` under `cmake -P`
- `add_fuzz_test` links a harness against libFuzzer under `fuzz` alone, running it over its corpus for `RUNS` inputs and writing each failing input under `.artifacts/crashes`
- Other workflows compile a harness's sources as an object library, which `lint` reads
- `add_mach_o_tests` reads a built dylib through `otool`, `lipo`, `nm`, and `codesign`, and tests what its toolchain and link options state
- Dylib facts are install name, deployment target, no `LC_RPATH`, architectures, `_rasm_*` exports, library paths, the family's libc++, and an ad hoc signature
- `add_consumer_test` builds a member with the suite, installs it into a prefix a setup fixture empties, and builds and tests a consumer project against that prefix
- `tests/libs/cpp/rhino/runtime` returns where `rasm-rhino` is a target, as `xcode` verifies those headers in its private set, or where `CMAKE_CXX_STANDARD` is below 26, and registers no test
- Suite `runtime` lists the `runtime` headers naming no SDK type in a file set `lint` compiles, and its Nx tasks hash them with no edge, as `lint` holds no `rasm-rhino`
- `tests/libs/cpp/rhino/package` installs `rasm-rhino`, builds a C consumer of every interface header, and tests the dylib's facts in `xcode`
- `nx test <suite> -c <workflow>` runs a suite's tests under sanitizer workflow `asan`, `tsan`, or `fuzz`
- Hidden test preset `sanitizers` sets the runtime options of `asan` and `fuzz`, and test preset `tsan` sets its own

## [09]-[MEMORY_CHECKS]

`nx test Rasm.Rhino.Tests -c <configuration>` boots Rhino's .NET host under one memory checker per configuration, on macOS alone:

| [INDEX] | [CONFIGURATION] | [LIBRARY]    | [REPORTS]                                                                       |
| :-----: | :-------------- | :----------- | :------------------------------------------------------------------------------ |
|  [01]   | `xcode-asan`    | Instrumented | Memory error and undefined behavior of the library, with access and free stacks |
|  [02]   | `guard-malloc`  | Plain        | Access of freed memory or past an allocation, in Rhino's code too               |

Configuration `xcode-asan` of each project under `RhinoHost` takes the instrumented library:
- Nx passes a configuration by name to each task it plans, so one name selects preset `xcode-asan` and the configuration of every project loading the library
- `Rasm.Rhino.Tests` inserts the sanitizer runtime, Main Thread Checker, and `libbackground.dylib` in order through `DYLD_INSERT_LIBRARIES`
- `strip_env=0` and `MTC_RESET_INSERT_LIBRARIES=0` keep both inserted in the child process Microsoft.Testing.Platform's dump options run tests in
- CoreCLR sets and unmaps each thread's signal stack, so `use_sigaltstack=0` keeps the sanitizer from unmapping it a second time
- CoreCLR catches a managed null reference first and passes a native fault to the sanitizer's handler, which prints its stack
- `max_free_fill_size` fills freed memory, as reads and writes of an uninstrumented library (`RhCore`, AppKit) pass unchecked
- OpenNURBS `onmalloc` calls `malloc` and `onfree` calls `free`, so Rhino's allocations reach both checkers, fixed-size pools aside
- SDK functions the package calls take `std::vector` by `const` reference alone, so no container annotation goes stale in `RhCore`
- `-fno-sanitize-recover=all` leaves UBSan suppressions without effect, as a suppression applies to a recoverable check alone
- `NSZombieEnabled` names the class and selector of a message to a freed Objective-C object
- Main Thread Checker prints each AppKit call off the main thread and ends no run, and needs AppKit loaded at launch, which `libbackground.dylib` links
- Reports end the host through `abort`, which writes the dump the test options name, and print managed frames as unknown modules

Work both configurations leave to another tool:
- Apple's sanitizer runtime detects no leak, so `leaks <pid>` and `heap <pid> -addresses '<class pattern>'` read a host of another configuration
- `leaks -atExit` is a system binary whose environment loses `DYLD_INSERT_LIBRARIES`, so the host it starts misses `libbackground.dylib`
- Thread Sanitizer reports a race in a library CoreCLR calls, and no preset builds it until a run shows `RhCore` boots under it
- `-Wlifetime-safety` runs on C++ alone, and SDK headers parse as Objective-C++ alone, so `xcode-asan` reports views that outlive a local or a reallocation
- `-Wdangling` with `[[clang::lifetimebound]]` and `[[clang::lifetime_capture_by]]` reports a temporary in Objective-C++ units, in both compilers
- Xcode's analyzer holds no checker of C++ or Objective-C memory that clang-tidy's `clang-analyzer-*` lacks
- CI runs neither configuration, as Rhino for Mac licenses through a signed-in account alone

## [10]-[DEBUGGING]

Native code a product loads into Rhino:
- `nx install <product> -c debug` compiles C# unoptimized and copies the `xcode` dylib with its dSYM, and native frames stay optimized, as `Debug` and `Release` load one `RelWithDebInfo` build
- Breakpoints take a unit's checkout path (`libs/cpp/rhino/runtime/library.mm`) or an exported `rasm_rhino_*` entry
- `rasm_rhino_open` runs once per product, as `Session.Bind` runs in its plug-in's load, and `rasm_rhino_close` as Rhino quits

## [11]-[CI]

Workflow `ci.yml` builds C++ projects in rows `Linux`, `macOS`, and `Windows`, and tests them under sanitizers in row `Linux`:
- Action `.github/actions/tools` installs the Metal toolchain of the selected Xcode on macOS rows where the repository tracks a `.metal` file
- Use `docs/Workflows.md` for the targets, runners, mise environments, and uploaded logs of each row, and for job `cmake` of `release.yml`

## [12]-[UNREAL]

Unreal plug-ins build their C++ packages with the engine's compiler, through preset `unreal`, its toolchain and triplet, and `@rasm/nx-distribution`:
- `.uproject` `EngineAssociation` names an engine `engine.ts` finds in the enclosing tree, `Install.ini`, or `LauncherInstalled.dat`
- `unreal-build` runs each target a `.uplugin` `nx.packages` names through a child `nx run` with `UNREAL_ENGINE_ROOT` naming the engine
- Child runs extend `CMAKE_SYSTEM_ENVIRONMENT_ID` by the engine's `Build.version` and `LINUX_MULTIARCH_ROOT`, so a new engine build refreshes the `unreal` tree
- Packages install under `<plug-in>/<folder>/<Mac|Linux>`, the `--prefix` `unreal-build` passes, beside a `.gitignore` holding `*`
- Preset `unreal` takes a build folder per engine root and configures where `UNREAL_ENGINE_ROOT` names an engine alone, so a hand run of `install--cmake -c unreal` sets it
- On macOS both architectures build, as `BuildPlugin` compiles Mac modules for both, and the deployment target is the lower of `EditorDeploymentTarget` and `DeploymentTarget` of `Mac_SDK.json`, 14.00 for both in UE 5.8
- On Linux the toolchain takes the SDK `LINUX_MULTIARCH_ROOT` names, else the in-tree one `MainVersion` of `Linux_SDK.json` names, and compiles `-fno-exceptions -nostdinc++` against its libc++
- Triplet `unreal` builds ports static, hashes `Build.version`, and passes `LINUX_MULTIARCH_ROOT` and `UNREAL_ENGINE_ROOT` through untracked
- Cached Unreal targets hash the engine's `Build.version` and the first line of the compiler's `--version`, from that SDK on Linux and `xcrun clang` on macOS
- `typegen--unreal` of a `.uproject` writes `compile_commands.json` beside it and into each `AdditionalPluginDirectories` folder outside the project folder, and no build reads it
- `check--unreal` runs UnrealBuildTool's static analyzer, with unity builds off and no precompiled headers
- Package libraries are static or export a `rasm_*` C interface, as a shared member exports no C++ symbol
- Code including engine headers needs UnrealBuildTool, so it sits in a plug-in's `Source/<Module>`
