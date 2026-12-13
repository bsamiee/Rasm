# [CPP]

CMake workspace of C, C++, Objective-C++, and Metal projects: presets, toolchain files, vcpkg, clang tooling, and the Nx targets built from them.

## [01]-[LAYOUT]

One CMake tree at the repository root holds every C-family project, and each folder holding a `project()` call with a target is one Nx project:

```text
Rasm/
├── CMakeLists.txt                          # Policy variables, member order, compiler-rt::fuzzer
├── CMakePresets.json                       # Families, configurations, build, test, and package presets
├── vcpkg.json                              # Port catalog as features, registry baseline, overlay roots
├── .clang-tidy                             # Checks, options, custom queries
├── .clang-format                           # Format
├── .clangd                                 # Editor compile database per folder
├── .config/cmake/
│   ├── toolchains/                         # clang.cmake shared, llvm.cmake, xcode.cmake, unreal.cmake
│   ├── triplets/                           # vcpkg triplet per family and sanitizer
│   ├── ports/<port>/                       # Overlay ports
│   ├── package.cmake                       # Options, install, export, and CPack rules of every member
│   ├── digest.cmake                        # Interface digest of a header set
│   ├── Findrhino_sdk_cpp.cmake             # Rhino C++ SDK imported targets and Runtime component
│   └── RhCommon.tbd                        # Link stub of Rhino's RhCommon framework
├── libs/cpp/<category>/<package>/          # Packages
├── tests/libs/cpp/<category>/<package>/    # Suites, package/ installs and consumes a packaged member
├── tests/benchmarks/cpp/<category>/<suite>/
├── tests/support/cpp/<harness>/            # catch2, bench, metal, background, rhino
└── products/developer/nx/cpp/              # @rasm/nx-cpp
```

Generated paths, all ignored by Git:

| [INDEX] | [PATH]                                           | [HOLDS]                                    |
| :-----: | :----------------------------------------------- | :----------------------------------------- |
|  [01]   | `.artifacts/cmake/<preset>/`                     | Build tree of one configure preset         |
|  [02]   | `.artifacts/cmake/<preset>/prefix/`              | Install prefix of `install` without prefix |
|  [03]   | `.artifacts/cmake/<preset>/fixes/`               | Fixes `fix` and `xcode-fix` export         |
|  [04]   | `.artifacts/cmake/{llvm,xcode}/vcpkg_installed/` | Ports one family's presets share           |
|  [05]   | `.artifacts/cmake/projects/<project>/`           | `bench/` results and `cpack/` archives     |
|  [06]   | `.artifacts/crashes/`                            | Crash inputs of fuzzers                    |
|  [07]   | `.cache/vcpkg/{archives,downloads,registries}/`  | Binary cache, sources, registries of vcpkg |
|  [08]   | `.cache/vcpkg/<preset>/{buildtrees,packages}/`   | Port staging of one preset                 |

Each kind of change has one owning file:

| [INDEX] | [CHANGE]                                                        | [FILE]                                    |
| :-----: | :-------------------------------------------------------------- | :---------------------------------------- |
|  [01]   | Language standard, build type, sanitizers, ports of a preset    | `CMakePresets.json`                       |
|  [02]   | Configuration (configure, build, test, package preset)          | `CMakePresets.json`                       |
|  [03]   | Warnings as errors, target-only links, member order             | Root `CMakeLists.txt`                     |
|  [04]   | Flags of every family (hardening, sanitizers, debug info)       | `.config/cmake/toolchains/clang.cmake`    |
|  [05]   | Compiler, standard library, and linker of one family            | `.config/cmake/toolchains/<family>.cmake` |
|  [06]   | Port architecture, linkage, environment, and sanitizer          | `.config/cmake/triplets/<triplet>.cmake`  |
|  [07]   | Port a member can use                                           | `vcpkg.json` `features`                   |
|  [08]   | Port the registry lacks or needs patched                        | `.config/cmake/ports/<port>/`             |
|  [09]   | Warning set, ARC, dSYM, install, exports, CPack of every member | `.config/cmake/package.cmake`             |
|  [10]   | Targets, file sets, links, and gate of one package              | Its `CMakeLists.txt`                      |
|  [11]   | Rhino SDK targets and runtime search                            | `.config/cmake/Findrhino_sdk_cpp.cmake`   |
|  [12]   | Checks, check options, custom queries                           | `.clang-tidy`                             |
|  [13]   | Format                                                          | `.clang-format`                           |
|  [14]   | Editor compile database and diagnostics per folder              | `.clangd`                                 |
|  [15]   | Test registration, timeouts, GPU lock                           | `tests/support/cpp/catch2/CMakeLists.txt` |
|  [16]   | Metal libraries of suites                                       | `tests/support/cpp/metal/metallib.cmake`  |
|  [17]   | Nx output folder, packages marking host benchmarks              | `nx.json` `@rasm/nx-cpp` options          |
|  [18]   | Tools, environment variables, caches                            | `flake.nix`                               |
|  [19]   | Deployment target of Apple builds                               | `.config/xcode/xcode.xcconfig`            |

Member `CMakeLists.txt` files state no warning flag, hardening flag, install rule, export, version file, or CPack variable, as `clang.cmake` and `package.cmake` add each one to every member.

## [02]-[TOOLCHAIN]

Flake slices supply C++ tools and environment, and `nix develop` composes them:

| [INDEX] | [SLICE]        | [PROVIDES]                                                                                          |
| :-----: | :------------- | :-------------------------------------------------------------------------------------------------- |
|  [01]   | `workspace`    | `CACHE_DIR`, `ARTIFACTS_DIR`, and `MACOSX_DEPLOYMENT_TARGET` read from `xcode.xcconfig`             |
|  [02]   | `native-build` | CMake, Ninja, pkg-config, Apple clang as `CC`/`CXX` and `SDKROOT` on macOS                          |
|  [03]   | `cpp-llvm`     | Forge LLVM sysroot (clang, lld, libc++, compiler-rt, libunwind on Linux), `CLANG_NO_DEFAULT_CONFIG` |
|  [04]   | `cpp`          | Forge vcpkg and `VCPKG_ROOT`, vcpkg cache folders, `CMAKE_SYSTEM_ENVIRONMENT_*`, Rhino SDK          |
|  [05]   | `cpp-format`   | `gersemi`, `CATCH2_CMAKE` for its command definitions                                               |
|  [06]   | `derang`       | `lldb`, CodeLLDB                                                                                    |
|  [07]   | `editor`       | `clangd` of the flake LLVM, run through `xcrun` on macOS, and `metal-analyzer`                      |
|  [08]   | `unreal`       | CMake and Ninja for Unreal plug-in builds                                                           |

Environment rules the slices set:
- `cpp` sets `RHINO_SDK_CPP_ROOT` on macOS, and `Findrhino_sdk_cpp.cmake` searches that folder alone
- `cpp` points vcpkg's binary cache, downloads, and registries at `.cache/vcpkg`, and its setup step creates them, as vcpkg refuses a missing folder
- `VCPKG_FORCE_SYSTEM_BINARIES` makes vcpkg run the flake's CMake and Ninja in place of downloading its own
- `CMAKE_SYSTEM_ENVIRONMENT_ID` hashes the tools of `native-build`, `cpp-llvm`, and `cpp`, the deployment target, and the macOS SDK
- `CMAKE_SYSTEM_ENVIRONMENT_ACTION=REFRESH` configures a tree from scratch once that identity changes, as a cache keeps its compiler and `_INIT` flags
- `CLANG_NO_DEFAULT_CONFIG` keeps clang configuration files from adding search paths to every call
- Shell `default` holds every slice, and `ci-cpp` holds `native-build`, `cpp-llvm`, and `cpp`, adding `cpp-format` on Linux
- `legacyPackages.windows-toolchain` names the CMake and LLVM releases the Windows SDK action installs, as Nix does not run on Windows

Pins split at the package boundary:
- `flake.lock` pins CMake, Ninja, LLVM, the vcpkg tool and its scripts, gersemi, clangd, lldb, and the Rhino C++ SDK through Forge
- `vcpkg.json` `builtin-baseline` pins registry ports, and an overlay port pins its source through its `version` and portfile `SHA512`
- `xcode-select` supplies Apple clang, the macOS SDK, Apple `ld`, and the Metal compiler, and Nix supplies none of them
- Libraries a member links come from vcpkg, Apple SDK frameworks, or the Forge Rhino SDK, never from Nix packages

Configure presets fall into 3 families, each a vcpkg triplet chainloading `.config/cmake/toolchains/<family>.cmake`, which includes `clang.cmake` last:

| [INDEX] | [FAMILY] | [PRESETS]                                                      | [COMPILER]           | [HOSTS]           |
| :-----: | :------- | :------------------------------------------------------------- | :------------------- | :---------------- |
|  [01]   | `llvm`   | `default`, `release`, `asan`, `tsan`, `lint`, `fix`            | Flake LLVM `clang++` | Every host        |
|  [02]   | `xcode`  | `xcode`, `xcode-asan`, `xcode-tsan`, `xcode-lint`, `xcode-fix` | Apple clang          | `Darwin`          |
|  [03]   | `unreal` | `unreal`                                                       | Engine clang         | `Darwin`, `Linux` |

Family toolchains:
- `llvm.cmake` takes the first `clang++` on `PATH`, resolves both drivers through `-print-prog-name`, and adds `-fexperimental-library` off Windows
- `llvm.cmake` links libc++ and libc++experimental static and hidden, through `-load_hidden` on macOS and `--exclude-libs` on Linux
- `llvm.cmake` links through Apple `ld` on macOS, and through LLD, compiler-rt, and libunwind with PIC and `-glldb` on Linux
- `llvm.cmake` passes the compiler's own libc++ headers through `-stdlib++-isystem` on macOS, so compiles and clang-tidy read one header set
- `xcode.cmake` adds `-fexperimental-library` and libc++'s enforced assertion semantic over `/usr/bin/clang++`
- `unreal.cmake` compiles as the engine at `UNREAL_ENGINE_ROOT` does, with `-fvisibility-ms-compat`, `-fno-rtti`, and C++20 from preset `unreal`
- `unreal.cmake` builds both macOS architectures at the lower deployment target of the engine's `Mac_SDK.json`
- `unreal.cmake` builds Linux against the `LINUX_MULTIARCH_ROOT` sysroot, else the engine's, with `-fno-exceptions` and its static libc++

## [03]-[MANIFESTS]

`vcpkg.json` is the one port catalog:
- Each feature holds one port, named by that port, with a description of the role it serves
- `dependencies` stays absent, as vcpkg installs top-level dependencies in every preset
- Hidden presets `llvm` and `xcode` select features through `VCPKG_MANIFEST_FEATURES`, which `xcode-tsan` restates without `oidn`
- Features no preset selects install nowhere, and a member reading one adds it to the presets of its family
- `configuration` names the overlay roots, and root `CMakeLists.txt` reads both keys and makes every overlay file a configure input
- Overlay port `oidn` builds Open Image Denoise's Metal device alone, dynamic and unversioned as `librasm-oidn`, through its patches

Members take one form, which `libs/cpp/data/handles/CMakeLists.txt` holds:

```cmake
if(NOT <feature> IN_LIST VCPKG_MANIFEST_FEATURES)
    return()
endif()

project(rasm-<name> VERSION 0.1.0 DESCRIPTION "<description>" LANGUAGES CXX)

# --- [DEPENDENCIES] ---------------------------------------------------------------------

set(package_dependencies <package>)
find_package(${package_dependencies} CONFIG REQUIRED GLOBAL)

# --- [TARGETS] --------------------------------------------------------------------------

add_library(rasm-<name> INTERFACE)
target_sources(rasm-<name> INTERFACE FILE_SET HEADERS BASE_DIRS ../.. FILES <header>.hpp)
target_link_libraries(rasm-<name> INTERFACE <package>::<target>)
```

- Gates return before `project()` on what the member needs: a feature, a `TARGET` an earlier member declares, the system, or the architecture
- Nx gives a member no configuration of a preset where its gate fails
- `project()` names the Nx project, and `VERSION` marks a member `package.cmake` packages
- `package_dependencies` names the packages the installed config finds again through `find_dependency`
- `find_package` takes `CONFIG REQUIRED GLOBAL`, so later members and suites read the imported targets
- Frameworks link through `find_library(<variable> <framework> NO_CACHE REQUIRED)`, as `CMAKE_LINK_LIBRARIES_ONLY_TARGETS` refuses a name
- `BASE_DIRS ../..` keeps `<category>/<package>/` include paths from source through install
- Use `docs/architecture/Cpp.md` for categories, package boundaries, and file sets

Root `CMakeLists.txt` adds members with `add_subdirectory` in dependency order, under `[MEMBERS]`, `[TEST_SUPPORT]`, `[SUITES]`, and `[BENCHMARKS]` in that order.

## [04]-[SETTINGS]

Root `CMakeLists.txt` sets the policy of every target:
- `CMAKE_COMPILE_WARNING_AS_ERROR` and `CMAKE_LINK_WARNING_AS_ERROR` fail a build on any compiler or linker warning
- `CMAKE_<LANG>_STANDARD_REQUIRED` and `CMAKE_<LANG>_EXTENSIONS OFF` refuse a fallback standard and GNU dialects
- `CMAKE_LINK_LIBRARIES_ONLY_TARGETS` refuses a link item naming no target or file
- `CMAKE_PROJECT_INCLUDE` runs `package.cmake` after every `project()`, which defers its work to the end of the member's folder
- `compiler-rt::fuzzer` adds the compiler's fuzzer headers through `-idirafter`, so clang-tidy keeps its own resource headers first

Hidden preset `tree` sets what every configure shares:
- Ninja, `binaryDir` `.artifacts/cmake/<preset>`, and vcpkg's toolchain file, which chainloads the family toolchain
- C23 and C++26, with `CMAKE_CXX_SCAN_FOR_MODULES` off, and preset `unreal` takes C++20
- `errors` makes CMake's `author`, `unusedCli`, and `nonTargetDirective` diagnostics fail a configure
- `VCPKG_INSTALL_OPTIONS` stages ports per preset under `.cache/vcpkg/<preset>`, so concurrent configures never share a build folder
- Family presets share one `VCPKG_INSTALLED_DIR`, so the first configure installs each port and the others wait on vcpkg's lock
- Sanitizer presets set `VCPKG_INSTALLED_DIR` to null and select triplet `<family>-<sanitizer>`, as instrumented ports need their own ABI hash

Build, test, and package presets:
- Build preset `report` passes Ninja `-k 0`, so one failing unit leaves every other unit's findings in the log
- Test preset `report` prints output on failure, runs tests on every processor, and fails a run finding no tests
- Test preset `sanitizers` sets `ASAN_OPTIONS` and `UBSAN_OPTIONS`, and `asan` alone adds `LSAN_OPTIONS`, as Apple's ASan aborts under `detect_leaks`
- Package preset `xcode` alone exists, so `pack` runs in the `xcode` tree alone

Lint presets:
- `tidy` runs `clang-tidy --experimental-custom-checks` with `custom-*` checks on every unit, in `Debug`, without precompiled headers
- `tidy-fix` turns findings into warnings and exports fixes per preset, which `fix` applies
- `lint` and `fix` inherit `llvm`, and `xcode-lint` and `xcode-fix` inherit `xcode`

`clang.cmake` sets every family's flags:

| [INDEX] | [FLAGS]                                                     | [CONFIGURATIONS]  | [EFFECT]                                |
| :-----: | :---------------------------------------------------------- | :---------------- | :-------------------------------------- |
|  [01]   | `-fstack-protector-strong`, `-fstrict-flex-arrays=3`        | All               | Stack canaries, bounded trailing arrays |
|  [02]   | `-ffp-contract=off`, `-ftrap-function=abort`                | All               | No fused multiply-add, traps abort      |
|  [03]   | `-ftrivial-auto-var-init=pattern`, then `zero`              | Debug, optimized  | Initialized locals                      |
|  [04]   | `_LIBCPP_HARDENING_MODE` debug, then extensive              | Debug, optimized  | Checked standard library                |
|  [05]   | `_FORTIFY_SOURCE=3`                                         | Optimized, Linux  | Checked glibc calls                     |
|  [06]   | `-g`, `-gkey-instructions` under Apple clang                | Optimized         | Debug info and stepping in every build  |
|  [07]   | `-ffile-prefix-map=<source>=.`, `-ffile-compilation-dir=.`  | All               | Relative paths, dSYMs bind anywhere     |
|  [08]   | `-Wl,-dead_strip`, `-Wl,-dead_strip_dylibs`                 | Apple links       | Unused code and load commands dropped   |
|  [09]   | `-fsanitize=<RASM_SANITIZERS>`, `-fno-sanitize-recover=all` | Sanitizer presets | Each report ends the run                |

- Sanitizer presets give optimized configurations the Debug init flags, so instrumented builds keep Debug hardening
- Objective-C and Objective-C++ take the C and C++ compiler, target, and flags, so `.mm` units build as C++ units do

`package.cmake` sets every member's options:
- `-Weverything` with the groups that flag correct code turned off, and `-ferror-limit=0` reporting every error of a unit
- `-Wno-lifetime-safety-lifetimebound-violation` under LLVM clang, which reports borrows through `std::expected` and range adaptors falsely
- `-fobjc-arc` and `-fobjc-link-runtime` for Objective-C and Objective-C++
- `cmake_diagnostic(SET CMD_UNINITIALIZED SEND_ERROR)` fails project code reading an unset variable, and ports and generated configs stay exempt
- Lint trees compile each header of a target's header sets as its own unit, so `compile_commands.json` lists every header and clang-tidy reads each
- Every unit depends on the clang-tidy program and its config file, so a config change lints every unit again
- Apple shared libraries write a fresh dSYM after each link outside lint trees

Triplets set what vcpkg builds ports with:
- Ports build static against the dynamic C runtime, release alone off Windows, for the host architecture
- System name, `CMAKE_CROSSCOMPILING=OFF`, and `CMAKE_SYSTEM_PROCESSOR` keep vcpkg from building a port as a cross build
- `VCPKG_ENV_PASSTHROUGH` hashes `MACOSX_DEPLOYMENT_TARGET` and `SDKROOT`, and `PATH` passes through unhashed
- `VCPKG_HASH_ADDITIONAL_FILES` hashes `clang.cmake` and each triplet a derived triplet includes, and `unreal` the engine's `Build.version`
- Triplets `*-asan` and `*-tsan` pass `RASM_SANITIZERS` `address` or `thread` to every port

Clang tooling:
- `.clang-tidy` enables whole check groups as errors and states each disabled check and option beside its reason
- `CustomChecks` run under `--experimental-custom-checks` alone, and preset `tidy` enables `custom-*`, as `--verify-config` refuses them in `Checks`
- `clangd` reads root `.clang-tidy` and loads no custom check, so `nx check` alone runs `custom-*`
- `.clangd` reads `.artifacts/cmake/xcode-lint` for `graphics`, `rhino`, test support, and benchmarks, and `.artifacts/cmake/lint` for `data`
- `.clangd` suppresses diagnostics of files outside the C++ folders, which no database holds, and 2 codes its preamble reports falsely
- `hk` runs `clang-format`, `clang-tidy --verify-config`, `cmake --list-presets=all`, `gersemi`, and `vcpkg format-manifest`
- `gersemi` formats CMake files at line length 200 with `--safe`, reading vcpkg's, Catch2's, and the workspace's command definitions

## [05]-[TARGETS]

`@rasm/nx-cpp` matches `**/CMakePresets.json` and builds the graph from CMake's File API:
- `configure` runs every preset the host lists and records File API replies (codemodel, cmakeFiles, toolchains, cache) under Nx workspace data
- Graph creation reads recorded replies and runs no configure, so a clone or `nx reset` lists no C++ project until `nx run rasm:configure`
- Projects are `project()` folders holding a target and installed overlay ports named by port, and root `rasm` owns tree-wide targets
- Each configure preset holding a project is one Nx configuration, and the default is the first with a test preset
- Preset `condition` on `${hostSystemName}` sets project `metadata.platforms`
- Link, compile, object, and order dependencies draw edges, and imported port targets draw an edge to their port
- Task hashes cover presets, CMake inputs the reply lists, triplets, linked headers, `CMAKE_SYSTEM_ENVIRONMENT_ID`, and tool versions
- Tasks run with `parallelism: false` and lock their tree from configure through test, so concurrent Nx runs never share a build folder

| [INDEX] | [TARGET]     | [PROJECT]                             | [RUNS]                                                                  |
| :-----: | :----------- | :------------------------------------ | :---------------------------------------------------------------------- |
|  [01]   | `configure`  | `rasm`                                | Every configure preset, recording File API replies                      |
|  [02]   | `check--cpp` | `rasm`                                | Every configure preset, failing when the graph gains a project          |
|  [03]   | `build`      | Member, port                          | `cmake --build --preset <preset> --target <own targets>`                |
|  [04]   | `check`      | Member, `rasm` as `check--clang-tidy` | Build in `lint` or `xcode-lint`                                         |
|  [05]   | `fix`        | Member                                | Build in `fix` or `xcode-fix`, then `clang-apply-replacements --format` |
|  [06]   | `test`       | Member with CTest tests               | `ctest --preset <preset> --test-dir <member folder>` after builds       |
|  [07]   | `bench`      | Member with benchmarks                | Google Benchmark executables of Release presets                         |
|  [08]   | `install`    | Executable and its links              | `cmake --install` into the preset prefix or `--prefix`                  |
|  [09]   | `pack`       | Packaged member                       | `cpack --preset xcode` to `cpack/` as `TXZ`                             |
|  [10]   | `upgrade`    | `rasm`                                | `vcpkg x-update-baseline`                                               |
|  [11]   | `clean`      | `rasm`                                | Build trees, `-c cache` adding port staging and vcpkg caches            |

- `install` removes files an earlier install of the same prefix wrote and this one leaves out
- `test` skips the cache where a suite loads a macOS application's frameworks, as the application is no task input
- `bench` takes configurations `update` and `smoke`, and tags `bench:host` where an executable links Metal, AppKit, an app, or a `hostPackages` entry

```sh
nx run rasm:configure
nx build <project> -c xcode
nx check <project>
nx fix <project>
nx test <project> -c asan
nx bench <project> -c release
nx install <project> -- --prefix <folder>
nx upgrade rasm
```

Hand runs from the flake shell use the same trees: `cmake --preset <preset>`, `cmake --build --preset <preset>`, `ctest --preset <preset>`.

## [06]-[TESTING]

Suites sit at `tests/libs/cpp/<category>/<package>/` and return before `project(<package>-tests)` where the member they test is no target or `catch2` is no selected feature:
- `rasm-test-catch2-main` supplies `main`, string makers, and matchers, and suites link it
- `rasm_test(<target> [TIMEOUT <seconds>] [LOCK <name>])` registers each Catch2 case as `<target>::<case>`, tags as labels, skips failing
- Suites running GPU work take `LOCK rasm_gpu`, so CTest runs one at a time
- `rasm_test_metallib(<target> <output> SOURCES <files> ...)` compiles Metal through `xcrun metal` with `.config/metal.cfg` at the deployment target
- `rasm-test-metal` builds on arm64 macOS under Apple clang alone, so Metal suites run in the `xcode` family
- Fuzz harnesses link `compiler-rt::fuzzer`, and their fuzzer and its test exist where `RASM_SANITIZERS` holds `fuzzer-no-link` (preset `asan`)
- Package suites install a member, move the prefix, and build a consumer through `ctest --build-and-test` with the tree's compilers and sysroot
- `rhino_sdk_cpp` component `Runtime` finds the Rhino app of the SDK's major release, and `rhino_sdk_cpp_Runtime_ROOT` names another
- `RASM_REQUIRE_RHINO_RUNTIME=ON` fails a configure finding no Rhino app

Benchmarks sit at `tests/benchmarks/cpp/<category>/<suite>/`:
- Executables link `rasm-bench`, which wraps Google Benchmark with allocation tracking, PMU counters, and a macOS allocation interposer
- Benchmark manifests declare no `add_library`, which conformance rule `tests-layout` refuses
- `bench` runs in presets whose build type is `Release` (`release`, `xcode`)

## [07]-[PUBLISHING]

`package.cmake` packages each member declaring `project(VERSION)` and exporting a `HEADERS` file set from an interface, static, or shared library:
- Shared libraries install a CPS package through `install(PACKAGE_INFO)`, and others CMake configs through `install(EXPORT)` under `<project>::`
- Config packages find `package_dependencies` again and take `SameMinorVersion`, architecture-independent for header-only members
- Shared libraries export their public headers' C functions alone, read from clang's symbol graph into an export list or version script
- Shared libraries define `<TARGET>_INTERFACE_DIGEST`, the first 64 bits of the SHA-256 `digest.cmake` takes over each header's sorted hash and path
- Shared libraries take Mach-O versions from `PROJECT_VERSION`, publish their C standard, and verify each header as C outside lint trees
- Every packaged member installs an SBOM through `install(SBOM)` and a stripped `TXZ` through CPack
- Version actions write `project(VERSION)` as major.minor.patch alone, and a packed member with a version is a release project

Consumers in other ecosystems read the tree in place:
- `Directory.Build.targets` `NativeAsset` rows load member and port dylibs from the `xcode` and `xcode-asan` trees
- .NET binding projects run `digest.cmake` in script mode for the digest a C# caller compares
- `Package.swift` system library targets read `libs/cpp/graphics` headers through each package's `clang_module` file set
- `.uplugin` `nx.packages` rows name C++ projects `@rasm/nx-unreal` builds in preset `unreal` and installs into the plug-in

## [08]-[CHANGES]

Add a package:
1. Write `libs/cpp/<category>/<package>/CMakeLists.txt` in the member form, its gate first
2. Add `add_subdirectory` under `[MEMBERS]` of root `CMakeLists.txt`, after every member it links
3. Add a `.clangd` route where a new category sits outside the existing routes
4. Run `nx run rasm:configure`

Add a dependency:
1. Add a feature row to `vcpkg.json`, or an overlay port under `.config/cmake/ports/<port>/` beside its feature row where the registry lacks the port
2. Add the feature to `VCPKG_MANIFEST_FEATURES` of each family preset whose members read it, `xcode-tsan` included for `xcode`
3. Gate the member on the feature, find the package `CONFIG REQUIRED GLOBAL`, and list it in `package_dependencies` when public links need it
4. Run `nx run rasm:configure`

Change a setting:
1. Edit the owning file `[01]` names, and no second file
2. Add a file a port build reads to `VCPKG_HASH_ADDITIONAL_FILES`, and an environment variable it reads to `VCPKG_ENV_PASSTHROUGH`
3. Run `nx run rasm:configure`, which refreshes every tree a changed identity or input reaches

Add a configuration:
1. Add a configure preset inheriting a family, and `tidy` or `tidy-fix` for a lint preset
2. Give a sanitizer preset triplet `<family>-<sanitizer>` and `VCPKG_INSTALLED_DIR` null, adding that triplet file
3. Add a build preset inheriting `report` and a test preset inheriting `report` or `sanitizers`
4. Limit a host-bound preset through `condition` on `${hostSystemName}`
5. Run `nx run rasm:configure`

Upgrade:
1. `nx upgrade rasm` moves `builtin-baseline` to the registry's newest commit
2. Forge's lock moves CMake, LLVM, vcpkg, and the Rhino SDK through the Update pins workflow
3. New `oidn` releases take a new port `version` and `SHA512`, and both patches rebuilt against the new source

Add a suite or benchmark:
1. Gate `tests/libs/cpp/<category>/<package>/CMakeLists.txt` on the member's target, or a benchmark folder on `rasm-bench`
2. Register tests through `rasm_test`, and link benchmarks to `rasm-bench`
3. Add `add_subdirectory` under `[SUITES]` or `[BENCHMARKS]` of root `CMakeLists.txt`
4. Run `nx run rasm:configure`

## [09]-[TRAPS]

Failures that cost sessions time:
- No C++ project in `nx show projects` -> `nx run rasm:configure`, as graph creation reads recorded replies alone
- Warning that File API replies predate their inputs -> `nx run rasm:configure`, as the graph holds the projects of an earlier configure
- `check--cpp` fails as a project joined the graph -> run again, and the next run selects its tasks
- Member missing from a configuration -> its gate before `project()` failed: a feature that preset leaves out, or a target an earlier member skipped
- Configure run outside the flake shell -> run inside it, as `CMAKE_SYSTEM_ENVIRONMENT_ID` and every tool path come from the shell
- Uninitialized-variable error in a toolchain or member -> set the variable on every host branch before reading it
- Toolchain flags applied twice -> keep `include_guard(GLOBAL)`, as vcpkg includes a chainloaded file twice in one scope
- Scratch variables leaking into ports -> wrap toolchain work in `block(SCOPE_FOR VARIABLES PROPAGATE <result>)` under `cmake_policy(VERSION)`
- Every port rebuilding after an unrelated config edit -> hash only the files a triplet reads, never a whole shared config
- Ports built for the wrong architecture or macOS -> keep the triplet's system, processor, and deployment target passthrough
- Instrumented and plain ports sharing one install -> a sanitizer triplet with its own installed folder
- `clang-tidy` parsing the SDK's libc++ in the `llvm` family -> keep `-stdlib++-isystem` in `llvm.cmake`
- Custom check missing from the editor -> `nx check <project>`, as clangd loads no custom check
- Editor errors on a file no database holds -> add its folder to a `.clangd` route and configure that preset
- Metal source errors in clangd -> metal-analyzer reads `.metal` files, and `.clangd` routes none
- `unreal` absent from `cmake --list-presets` -> set `UNREAL_ENGINE_ROOT`, which `@rasm/nx-unreal` sets for its runs
- Renamed `xcode` or `xcode-asan` preset, or a moved tree -> update the `NativeAsset` rows of `Directory.Build.targets` in the same change
- Native Debug preset for .NET Debug builds -> none, as Debug and Release .NET load the same optimized library with its dSYM
