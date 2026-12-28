# [CPP]

CMake workspace of C, C++, Objective-C, Objective-C++, and MSL sources: presets, toolchain files, vcpkg ports, clang tooling, and the Nx targets built from them.

## [01]-[LAYOUT]

Files of the C++ workspace, each the one place to edit what it owns:

| [INDEX] | [PATH]                                             | [OWNS]                                                                      |
| :-----: | :------------------------------------------------- | :-------------------------------------------------------------------------- |
|  [01]   | `CMakeLists.txt`                                   | Target policy, member order, project include, overlay inputs                |
|  [02]   | `CMakePresets.json`                                | Families, standards, build types, sanitizers, port features, step presets   |
|  [03]   | `vcpkg.json`                                       | Port catalog as features, registry baseline, overlay roots                  |
|  [04]   | `.config/cmake/toolchains/clang.cmake`             | Flags of every family: hardening, sanitizers, debug info, source paths      |
|  [05]   | `.config/cmake/toolchains/<family>.cmake`          | Compiler, standard library, and linker of one family                        |
|  [06]   | `.config/cmake/triplets/<triplet>.cmake`           | Architecture, linkage, build type, ABI hash inputs, sanitizer of ports      |
|  [07]   | `.config/cmake/ports/<port>/`                      | Port the registry lacks or needs patched: `version`, `SHA512`, patches      |
|  [08]   | `.config/cmake/package.cmake`                      | Warnings, ARC, dSYMs, lint header units, file set installation, SBOM, CPack |
|  [09]   | `.config/cmake/digest.cmake`                       | Interface digest of a header set                                            |
|  [10]   | `.config/cmake/Find<package>.cmake`                | Imported targets of `rhino_sdk_cpp` and `compiler-rt` and their components  |
|  [11]   | `assets/sdks/rhino/rhino/cpp/`                     | Reference Windows libraries, Mac link stubs, and Xcode settings             |
|  [12]   | `libs/cpp/<category>/<package>/CMakeLists.txt`     | Targets, file sets, and links of one member                                 |
|  [13]   | `tests/libs/cpp/<category>/<package>/`             | Suites of one member, `package/` installing and consuming it                |
|  [14]   | `tests/benchmarks/cpp/<category>/<suite>/`         | Benchmark executables                                                       |
|  [15]   | `tests/support/cpp/testing/`                       | Catch2 support target, test and fuzz registration functions                 |
|  [16]   | `tests/support/cpp/metal/`                         | Metal support target and the function compiling a suite's shader library    |
|  [17]   | `tests/support/cpp/package/`                       | `test_package` and the `test_consumer` every package consumer calls         |
|  [18]   | `tests/support/cpp/{bench,rhino_host,background}/` | Benchmark harness, Rhino suites and benchmarks, and background-app library  |
|  [19]   | `.clang-tidy`                                      | Checks, check options, `CustomChecks` queries, `ExtraArgs`                  |
|  [20]   | `.clang-format`                                    | Format of C, C++, Objective-C, Objective-C++ and Metal                      |
|  [21]   | `.clangd`                                          | Compile database per folder, editor diagnostics, index scope                |
|  [22]   | `.config/hk.pkl` step `gersemi`                    | CMake format: line length, command definitions                              |
|  [23]   | `products/developer/nx/cpp/`                       | `@rasm/nx-cpp` plugin, executors, version actions                           |
|  [24]   | `nx.json` `@rasm/nx-cpp` options                   | Output path of reports and archives, host packages                          |
|  [25]   | `.config/nix/shells.nix` C++ and `sysroot`         | Tools, environment variables, LLVM major                                    |
|  [26]   | `flake.lock`                                       | Forge releases of every C++ tool and the Rhino C++ SDK                      |

Generated paths, which Git ignores:

| [INDEX] | [PATH]                                                   | [HOLDS]                                          |
| :-----: | :------------------------------------------------------- | :----------------------------------------------- |
|  [01]   | `.artifacts/cmake/<preset>/<project>/`                   | What one project links, dSYMs and digests too    |
|  [02]   | `.artifacts/cmake/<preset>/prefix/`                      | Default destination of `cmake --install`         |
|  [03]   | `.artifacts/cmake/projects/<project>/`                   | `bench/` results and `cpack/` archives           |
|  [04]   | `.artifacts/crashes/`                                    | Crash inputs of fuzzers                          |
|  [05]   | `.cache/.build/cmake/<preset>/`                          | Ninja files, objects, and state of the configure |
|  [06]   | `.cache/.build/cmake/<preset>/<member>/fixes/`           | `clang-tidy` replacements for one member         |
|  [07]   | `.cache/.build/cmake/<preset>/vcpkg_installed/`          | Installed ports for one preset                   |
|  [08]   | `.cache/.build/cmake/llvm/vcpkg_installed/`              | Ports shared by `default` and `release`          |
|  [09]   | `$XDG_CACHE_HOME/vcpkg/{archives,downloads,registries}/` | Binary cache, sources, and registries of vcpkg   |
|  [10]   | `$XDG_CACHE_HOME/sccache/`                               | Compiler cache (64 GiB cap), one server per user |
|  [11]   | `$XDG_CACHE_HOME/ctcache/`                               | Results of clang-tidy per source file            |
|  [12]   | `.cache/.build/vcpkg/<preset>/{buildtrees,packages}/`    | Port staging of one preset                       |
|  [13]   | `$XDG_CACHE_HOME/llvm/lto/`                              | ThinLTO cache of `release` and `xcode` links     |
|  [14]   | `CMakeUserPresets.json`                                  | Local presets one machine adds                   |
|  [15]   | `$XDG_CACHE_HOME/nx-cpp/`                                | Shaders and clangd findings, by content          |

Layout rules:
- Preset `unreal` appends the engine root to its preset name in the build tree and output paths
- Each folder with a `project()` call that declares a target is one Nx project, named by that call
- Root `CMakeLists.txt` sets `CMAKE_PROJECT_INCLUDE` to `package.cmake`, and each `project()` call defers `package_member` to its folder's end
- Toolchain and package files supply shared flags and installation rules. Members select symbol prefixes and install runtime files they own
- Use `docs/architecture/Cpp.md` for categories, package boundaries, and file sets

## [02]-[TOOLCHAIN]

Sources of each tool and variable:

| [INDEX] | [SOURCE]                        | [SUPPLIES]                                                                          |
| :-----: | :------------------------------ | :---------------------------------------------------------------------------------- |
|  [01]   | Selected Xcode (`xcode-select`) | Metal compiler, macOS SDK, Swift's C-family compiler                                |
|  [02]   | Environment `base`              | `CACHE_DIR`, `ARTIFACTS_DIR`                                                        |
|  [03]   | Environment `native-build`      | Forge `cpp` row: CMake, Ninja, pkg-config, `SDKROOT`                                |
|  [04]   | Environment `cpp`               | Forge LLVM sysroot (clang, lld, libc++, compiler-rt, OpenMP, libunwind), LLVM tools |
|  [05]   | Environment `cpp`               | Forge vcpkg and its variables, `CMAKE_SYSTEM_ENVIRONMENT_*`, Rhino C++ SDK on macOS |
|  [06]   | Environment `derang`            | `lldb`, CodeLLDB                                                                    |
|  [07]   | Environment `unreal`            | CMake, Ninja and vcpkg of Unreal plug-in builds                                     |
|  [08]   | Shell `default`                 | `gersemi`, `CATCH2_CMAKE`                                                           |
|  [09]   | Shell `default` `editorTools`   | Every executable of the default shell, `clangd` included, run with its environment  |

Shells and setup steps:
- Shell `default` requires every C++ environment except `unreal`, which Unreal builds enter, and `derang`, which `derang` enters itself
- Shell `cpp` requires `native-build`, adding `swift` on macOS
- Setup step `vcpkg` creates the cache folders under `$XDG_CACHE_HOME/vcpkg`
- Shell `default` links its `editorTools`, `clangd` included, at `.cache/editor-tools` on activation, where editors outside any shell run them

Nix and vcpkg ownership:
- `flake.lock` pins CMake, Ninja, LLVM, vcpkg and its scripts, gersemi, lldb, and the Rhino C++ SDK through Forge
- `llvm-sysroot` of Forge decides the LLVM major, and every shell reads its `llvmPackages`
- `vcpkg.json` `builtin-baseline` pins registry ports, and an overlay port pins its source through its `version` and portfile `SHA512`
- Members link libraries from vcpkg ports, Apple SDK frameworks, and Forge's Rhino SDK alone, never from Nix packages
- Xcode supplies the macOS SDK and the Metal compiler. The native presets use LLVM Clang. The universal Unreal build uses Apple's Clang, archiver and indexer

Environment variables the flake sets:
- `VCPKG_FORCE_SYSTEM_BINARIES` makes vcpkg run the flake's CMake and Ninja in place of downloading its own
- `SDKROOT` names the macOS SDK of the selected Xcode, which CMake reads and LLVM tools need for sources outside a compile database
- `CMAKE_SYSTEM_ENVIRONMENT_ID` hashes C++ tools and sysroot, adding Rhino SDK, SDK build, and deployment target on macOS
- `CMAKE_SYSTEM_ENVIRONMENT_ACTION=REFRESH` configures a tree from scratch once that identity changes, discarding cached compilers and `_INIT` flags
- Windows port builds start from a cleared environment
- Triplet `llvm` passes the caller's compiler launchers and `SCCACHE_*` variables through untracked
- `VCPKG_ABI_ENVIRONMENT_ID` includes CMake alongside the compiler and sysroot, since forced system tools report version `0` to vcpkg
- `CMAKE_<LANG>_COMPILER_LAUNCHER` routes C-family and vcpkg port compiles through sccache without changing `VCPKG_ENV_PASSTHROUGH` ABI hashes
- Machines set the launchers with `sccache`. Hosts without it, CI runners included, compile uncached into the same build folders
- `RHINO_SDK_CPP_ROOT` names Forge's Rhino C++ headers, Xcode settings, and framework stubs on macOS, which `Findrhino_sdk_cpp.cmake` imports

Each configure preset belongs to one family, a vcpkg triplet chainloading `.config/cmake/toolchains/<family>.cmake`, which includes `clang.cmake` last:

| [INDEX] | [FAMILY] | [PRESETS]                                                      | [COMPILER]           | [HOSTS]                            |
| :-----: | :------- | :------------------------------------------------------------- | :------------------- | :--------------------------------- |
|  [01]   | `llvm`   | `default`, `release`, `asan`, `tsan`, `lint`, `fix`            | Flake LLVM `clang++` | Linux and Windows, `tsan` on Linux |
|  [02]   | `xcode`  | `xcode`, `xcode-asan`, `xcode-tsan`, `xcode-lint`, `xcode-fix` | Flake LLVM `clang++` | Mac                                |
|  [03]   | `unreal` | `unreal`                                                       | Engine clang         | Linux or macOS with the engine     |

Family toolchains:
- `llvm.cmake` takes the first `clang++` on `PATH` and resolves both drivers through `-print-prog-name`
- `llvm.cmake` links libc++ and libc++experimental static and hidden, through `-load_hidden` on macOS and `--exclude-libs` on Linux
- LLD links LLVM bitcode on macOS, and AddressSanitizer presets link through Apple `ld` so C++ exceptions unwind to their handlers
- On Linux, the config beside `clang++` selects libc++, compiler-rt, libunwind and LLD for clang, clang-tidy and clangd
- Set `CMAKE_LINKER_TYPE` to choose another installed linker
- Linux targets build with PIC and `-glldb`
- Lint and fix presets pass `-p .` to clang-tidy, which reads each file's compiler and libc++ headers from the compilation database
- `llvm` on Windows compiles against Microsoft's STL, and its ports build Debug and Release
- `xcode.cmake` includes `llvm.cmake` and links the macOS libc++ in place of a hidden copy, as Rhino passes C++ types across its SDK
- `xcode.cmake` reads the SDK’s libc++ `__config_site` with `-imacros` for the system library’s ABI and availability annotations
- `CMAKE_LINK_WARNING_AS_ERROR` makes driver and linker warnings fatal, and CMake passes `-fatal_warnings` to LLD and Apple `ld` on macOS
- `TOOLCHAIN_LTO` enables Release ThinLTO outside sanitizer builds. `TOOLCHAIN_LTO_CACHE_DIR` supplies the linker cache path
- `package.cmake` prunes ThinLTO caches past 1 day during links
- It also prunes them past `TOOLCHAIN_LTO_CACHE_PERCENT` on macOS and `TOOLCHAIN_LTO_CACHE_BYTES` elsewhere
- `unreal.cmake` takes the SDK and compiler settings from the engine at `UNREAL_ENGINE_ROOT`, including `-fvisibility-ms-compat` and `-fno-rtti`
- `unreal.cmake` builds both macOS architectures with Apple's `clang++`, `ar` and `ranlib`
- Its deployment target is the lower one of the engine's `Mac_SDK.json`
- `unreal.cmake` builds Linux against the `LINUX_MULTIARCH_ROOT` sysroot, else the engine's, with `-fno-exceptions` and its static libc++

## [03]-[MANIFESTS]

`vcpkg.json` is the one port catalog:
- Each feature names a capability. Keep ports required together in one feature, including the benchmark harness and its dependencies
- `default-features` names every feature the tree builds with, for every preset, and `platform` of a dependency limits it to a system
- Preset `unreal` takes no default feature and selects `boost-scope` and `eigen3` for the portable libraries without their suites
- Features outside `default-features` install nowhere
- `configuration` names the overlay roots, and root `CMakeLists.txt` makes every file under them a configure input
- Overlay port `oidn` builds Open Image Denoise's Metal device alone, dynamic and unversioned as `liboidn-metal`
- `oidn` patches stream the Metal network in strips of rows to limit memory use. Unpatched devices can exceed `maxMemoryMB`
- Overlay port `sqlite-vec` builds `vec0.dll` for Windows ARM64. The registry port supplies only a static library
- Overlay port `benchmark` lets [all-skipped complexity families](https://github.com/google/benchmark/pull/2365) report errors in place of crashing

An interface library declares its installed headers and the dependencies its readers need.

```cmake
project(<name> VERSION 0.1.0 DESCRIPTION "<description>" LANGUAGES CXX)

# --- [DEPENDENCIES] ---------------------------------------------------------------------

set(package_dependencies <package>)
find_package(${package_dependencies} CONFIG REQUIRED GLOBAL)

# --- [TARGETS] --------------------------------------------------------------------------

add_library(<name> INTERFACE)
target_compile_features(<name> INTERFACE cxx_std_26)
target_sources(<name> INTERFACE FILE_SET HEADERS BASE_DIRS ../.. FILES <header>.hpp)
target_link_libraries(<name> INTERFACE <package>::<target>)
```

- Root `CMakeLists.txt` lists members once, under what decides them: every system, `if(APPLE)`, and Apple silicon alone for denoising and Rhino
- `BUILD_TESTING` takes suites, benchmarks and their support out of a tree, as preset `unreal` does
- Members hold no gate of their own, and a missing dependency fails the configure with CMake's message
- `VERSION` in `project()` enables packaging of eligible targets under [Publishing](#07-publishing)
- `package_dependencies` names the packages an installed config finds again through `find_dependency`
- `find_package` takes `CONFIG REQUIRED GLOBAL`, and later members and suites read its imported targets
- Frameworks link through `find_library(<variable> <framework> NO_CACHE REQUIRED)`, since `CMAKE_LINK_LIBRARIES_ONLY_TARGETS` refuses a bare name

Root `CMakeLists.txt` calls `add_subdirectory` in dependency order for libraries, test support, suites and benchmarks.

## [04]-[SETTINGS]

CMake publishes C23 and C++26 feature requirements. Member builds select `-std=c2y` for C and Objective-C from Clang 19. Clang 23 adds `-std=c++2d` for C++ and Objective-C++. The compilers bundled with Unreal use the newest C++ standard they support.

Settings in force beyond tool defaults:

| [INDEX] | [SETTING]                                      | [FILE]                       | [ENABLES]                                              |
| :-----: | :--------------------------------------------- | :--------------------------- | :----------------------------------------------------- |
|  [01]   | `CMAKE_{C,CXX}_STANDARD` newest                | `CMakePresets.json` `tree`   | C23 and C++26 as public build requirements             |
|  [02]   | `CMAKE_<LANG>_{STANDARD_REQUIRED,EXTENSIONS}`  | Root `CMakeLists.txt`        | No fallback standard, no GNU dialect                   |
|  [03]   | `CMAKE_CXX_SCAN_FOR_MODULES` off               | `CMakePresets.json` `tree`   | No module scan while no member declares a named module |
|  [04]   | `-fexperimental-library`                       | `llvm.cmake`                 | Experimental libc++ features                           |
|  [05]   | `_LIBCPP_ASSERTION_SEMANTIC_ENFORCE`           | `xcode.cmake`                | Hardening assertions that report and abort             |
|  [06]   | `_LIBCPP_HARDENING_MODE` debug, then extensive | `clang.cmake`                | Checked libc++ in Debug, then optimized configurations |
|  [07]   | `_MSVC_STL_HARDENING`                          | `clang.cmake`                | Checked Microsoft STL on Windows                       |
|  [08]   | `-ftrivial-auto-var-init` pattern, then zero   | `clang.cmake`                | Initialized locals, Debug then optimized               |
|  [09]   | `-fstack-protector-strong`                     | `clang.cmake`                | Stack canaries                                         |
|  [10]   | `-fstrict-flex-arrays=3`                       | `clang.cmake`                | Bounded trailing arrays                                |
|  [11]   | `-ffp-contract=off`, `-ftrap-function=abort`   | `clang.cmake`                | No fused multiply-add, traps abort                     |
|  [12]   | `_FORTIFY_SOURCE=3`                            | `clang.cmake`                | Checked glibc calls in optimized Linux builds          |
|  [13]   | `-gline-tables-only`                           | `clang.cmake`                | Release line tables for stack traces and dSYMs         |
|  [14]   | `-ffile-prefix-map`, `-ffile-compilation-dir`  | `clang.cmake`                | Relative paths, and dSYMs bind on any machine          |
|  [15]   | `-Wl,-dead_strip`, `-Wl,-dead_strip_dylibs`    | `clang.cmake`                | Apple links drop unused code and load commands         |
|  [16]   | `TOOLCHAIN_SANITIZERS`                         | `CMakePresets.json`          | Sanitizer set per preset, each report ending the run   |
|  [17]   | `CMAKE_{COMPILE,LINK}_WARNING_AS_ERROR`        | Root `CMakeLists.txt`        | Every compiler and linker warning fails the build      |
|  [18]   | `-Weverything`, `-ferror-limit=0`              | `package.cmake`              | Every clang warning, every error of a unit reported    |
|  [19]   | `CMAKE_LINK_LIBRARIES_ONLY_TARGETS`            | Root `CMakeLists.txt`        | Link items name a target or file, never a library name |
|  [20]   | `CMAKE_VISIBILITY_INLINES_HIDDEN`              | Root `CMakeLists.txt`        | Inline functions stay out of library exports           |
|  [21]   | `errors` (author, unusedCli)                   | `CMakePresets.json` `tree`   | Author findings and unread variables fail a configure  |
|  [22]   | `CMD_UNINITIALIZED` as `SEND_ERROR`            | `package.cmake`              | Unset-variable reads fail the deferred member pass     |
|  [23]   | `install(PACKAGE_INFO)`, `install(SBOM)`       | `package.cmake`              | CPS for shared libraries, one SBOM per package         |
|  [24]   | `-exported_symbol` prefix                      | Member `CMakeLists.txt`      | Filters shared library exports by prefix               |
|  [25]   | `--experimental-custom-checks`, `CustomChecks` | Preset `tidy`, `.clang-tidy` | Queries run as `custom-*` checks                       |
|  [26]   | `--allow-enabling-analyzer-alpha-checkers`     | Preset `tidy`, `.clang-tidy` | Block reading a freed stack frame, named by glob       |

Presets:
- Hidden preset `tree` sets vcpkg's toolchain file, which chainloads the family toolchain, and writes compile databases for clangd and clang-tidy
- `VCPKG_INSTALL_OPTIONS` stages ports per preset under `.cache/.build/vcpkg/<preset>`, and concurrent configures never share a build folder
- `default` and `release` share LLVM ports. Each analyzer has its own install so a build cannot replace headers during analysis
- Sanitizer presets select triplet `<family>-<sanitizer>` so instrumented ports have their own ABI hash
- Build preset `report` passes Ninja `-k 0`, and one failing unit leaves every other unit's findings in the log
- Test preset `report` prints output on failure, runs tests on every processor, and fails a run finding no tests
- Test preset `asan` alone sets `LSAN_OPTIONS` `detect_leaks`, which Apple's ASan aborts under, and `xcode-tsan` inherits test preset `tsan`
- Package preset `release` packs members on Linux and Windows, and `xcode` on macOS
- Debug native code with `xcode-asan` on macOS and `default` elsewhere. Mac sanitizer presets use `-O0`
- `lint` and `xcode-lint` inherit `tidy`, which builds `Debug` without precompiled headers, and `fix` and `xcode-fix` inherit `tidy-fix`
- Both lint presets build in `.cache/.build/cmake/lint`, and both fix presets in `.cache/.build/cmake/fix`, as one host runs one family
- `tidy` uses the shell's `CLANG_TIDY_LAUNCHER`. ctcache replays results for matching preprocessed source, configuration and arguments across checkouts, including cached diagnostics
- `tidy-fix` disables ctcache so every unit exports fixes and treats findings as warnings
- CMake resolves `fixes` relative to each target’s binary directory

Toolchain flags:
- `clang.cmake` sets every flag through `_INIT` variables, which reach try-compiles, ports, and package consumers, and seed a tree's cache once
- Sanitizer presets keep frame pointers and sibling calls, and give optimized configurations Debug hardening
- Objective-C and Objective-C++ take the C and C++ compiler, target, and flags, and `.mm` units build as C++ units do
- Ports take `TOOLCHAIN_SANITIZERS` `address` or `thread` alone, from triplets `*-asan` and `*-tsan`

Member options from `package.cmake`:
- LLVM clang takes `-Wno-lifetime-safety-lifetimebound-violation`, since it reports borrows through `std::expected` and range adaptors falsely
- Lint trees verify public and private file sets with `VERIFY_<SCOPE>_HEADER_SETS`. An explicit source `LANGUAGE` wins. Otherwise `.h` takes C and `.hpp` takes C++ unless the target uses Objective-C++ alone for its C++ sources
- Header units skip the `msl_headers` and `clang_module` sets containing shader headers and importer metadata
- Reuse precompiled headers between targets with the same language and compile options. Give declarations consumed without the SDK their own interface target when that lets C++ consumers use them independently
- Root `CMakeLists.txt` passes the hash of `.clang-tidy` to clang-tidy, so a config change lints every unit again
- Apple shared libraries write a fresh dSYM after each link outside lint trees

Triplets:
- `llvm` is the base triplet: static ports on a dynamic CRT, built Release alone outside Windows, and every other triplet includes it
- System name, `CMAKE_CROSSCOMPILING=OFF`, and `CMAKE_SYSTEM_PROCESSOR` keep vcpkg from building a port as a cross build
- `VCPKG_ENV_PASSTHROUGH` hashes `MACOSX_DEPLOYMENT_TARGET`, `SDKROOT`, and `VCPKG_ABI_ENVIRONMENT_ID` into ABIs, and `PATH` passes unhashed
- `VCPKG_HASH_ADDITIONAL_FILES` covers toolchains, triplets, SDK version and libc++ configuration, and Unreal’s `Build.version`

Clang tooling:
- `Checks` omits `custom-*`, which preset `tidy` adds through `--checks`
- Sources outside CMake and SwiftPM state their flags in a `compile_flags.txt` beside them, which clangd, clang-tidy in `hk check` and their own build read
- `nx check <project>` runs configured clang-tidy groups and `custom-*` on translation units in the lint preset
- `nx check--cpp-clangd rasm -- <path>` reports the first diagnostics publication per selected C-family file, including notices, hints and related locations. Omit the path for workspace scope
- That target is part of `nx check rasm` and runs where the tree builds every member, as Linux lacks the SDK of Apple files
- Setup step `clangd` configures `xcode-lint` for editors on a Mac. Headless `run-on` checkouts skip this editor step. Nx configures the tree for targets that need it
- `.clangd` reads `.cache/.build/cmake/lint` for libraries, suites, test support, and benchmarks on every host
- `database_headers` writes a compile command for each `.h` and `.hpp` in the lint tree. The command carries the owner’s include paths, definitions, dialect and header language. Objective-C and Objective-C++ commands include ARC
- `.clangd` reads `libs/swift` with `/usr/bin/clang` and each header there as Objective-C, as Swift's importer does. `QueryDriver` and `-nobuiltininc` select its built-in headers once
- `nx upgrade @rasm/darwin`, `hk check` on macOS and `clangd` compile `sdk.cpp` with `libs/typescript/macos/darwin/compile_flags.txt`
- VS Code gives clangd one worker, a low-priority background index and in-memory preambles. The Nx process skips background indexing and keeps its preambles in memory too
- Headers used for their template specializations alone open with `// IWYU pragma: always_keep`, which clangd and clang-tidy read. Background indexing skips `.hpp`
- The shading tests compile `math.metal` and `noise.metal` as C and as Metal. Clangd reads their C2y declarations through the lint database
- It reports nothing on Metal code that C++ suites compile after `lower.sed` rewrites it, in `tests/support/cpp/msl`, `products/cli/mahak` and the `limits` suites
- `.clangd` and `.clang-tidy` leave Rhino SDK headers out of include analysis, as SDK names arrive through its precompile headers
- `gersemi` reads vcpkg's, Catch2's, `.config/cmake`, and `tests/support/cpp` command definitions, and formats their keyword arguments

## [05]-[TARGETS]

`@rasm/nx-cpp` matches `**/CMakePresets.json`, with `CMakeUserPresets.json` beside it, and reads the graph from the tracked files alone:
- List files, presets, `vcpkg.json` and port manifests define the same graph of projects, targets, edges and inputs before and after configuration
- `CMakeLists.read` follows `add_subdirectory`, `include` and `CMAKE_PROJECT_INCLUDE`, and reads the body of each tree function a member calls
- Variables in `add_subdirectory` paths match each folder with a list file. Target names keep variables as literal words
- Projects are `project()` folders and overlay ports named by port, and root `rasm` owns tree-wide targets
- Projects depend on the owner of each target, port and function their list file names
- Calls a member reaches decide its targets: `add_test` and `*_discover_tests` a suite, `install` and `include(CPack)` with a `VERSION` its delivery
- Each configure preset some system shows is one Nx configuration of every project, and each such workflow preset adds one running its own steps
- Configurations whose preset the running system hides end without running and name the systems that show it
- Default configuration is the first preset of the file the running system shows, for `check` and `fix` too
- `APPLE`, `LINUX`, `UNIX` or `WIN32` in the `if` around an `add_subdirectory`, and `platform` in `vcpkg.json`, limit a project to those systems
- Project `metadata.platforms` lists the systems left that some preset runs on, and every other system keeps its targets as rows it ends
- Calls inside an `if` naming a system decide targets for that system alone, and other systems keep such a target as a row they end
- Task hashes cover presets, root and project-wide list files, modules each member loads, toolchains, `CMAKE_SYSTEM_ENVIRONMENT_ID`, and tool versions
- External sources and file globs follow their CMake declarations. The portable stage suite reads the material sources and listing program without building the Apple library
- Toolchain files and triplets of every preset enter each hash, so configuring another preset keeps it
- `check` hashes headers alone of the projects its own depends on
- `build` caches the project's own folder under the output directories a preset states, else its build folder without CMake's own files
- Port `build` configures a preset installing the port, uncached, as vcpkg caches ports itself

Tasks configure what they need, with no step before them:
- Tasks configure their one preset, then read its File API reply for the targets, fixes and benchmarks of their project
- Members a preset leaves out by any other condition end as `skipped`, naming the preset, and enter no cache
- Each configure of a `Ninja` tree ends with `ninja -t cleandead` to remove outputs missing from the new build rules
- `Ninja Multi-Config` trees skip it, as it deletes the objects of other configurations
- Configures drop the trees of deleted presets
- Nx groups compatible tasks by tree, preset and arguments. Each group locks its binary directory through configure, build and follow-up steps
- Builds without follow-up steps report each project once its last Ninja step ends, and Nx caches it then
- Failed steps belong to the project holding their output. Projects such a step stops end as `skipped` beside it, and fail with its output alone
- Groups of more than one project keep building past a failure
- Steps without a build or follow-up command always run CMake
- Configure steps run `cmake --fresh` after a failed run or a change to the resolved preset, its environment, or toolchain files
- On an unchanged Ninja tree, Ninja updates `build.ninja` before the executor selects targets. The tree keeps earlier `-D` arguments

Executables are classified by the words their targets and the targets they link state:
- Hosted executables name a `.metal` source, Metal, MetalFX, AppKit, UIKit, app frameworks, a GPU API, or a `hostPackages` package
- Benchmark executables name `benchmark::benchmark` or `benchmark::benchmark_main`
- Suites hold hosted or portable executables alone, as one hosted executable moves its whole suite to `test-host`

| [INDEX] | [TARGET]    | [PROJECT]                     | [RUNS]                                                                       |
| :-----: | :---------- | :---------------------------- | :--------------------------------------------------------------------------- |
|  [01]   | `configure` | `rasm`                        | First preset its system shows, `-c <preset>` another, a lint one + `codegen` |
|  [02]   | `build`     | Member, port                  | `cmake --build --preset <preset> --target <own targets>`                     |
|  [03]   | `check`     | Member                        | Own units alone in `lint` or `xcode-lint`, linking nothing                   |
|  [04]   | `fix`       | Member                        | Own units in `fix` or `xcode-fix`, then `clang-apply-replacements --format`  |
|  [05]   | `test`      | Member with CTest tests       | `ctest --preset <preset> --test-dir <member folder>` after builds            |
|  [06]   | `test-host` | Member with hosted tests      | `test` uncached, with `metadata.host` `metal`                                |
|  [07]   | `bench`     | Member with benchmarks        | `Release` Google Benchmark executables after `build`, against the merge base |
|  [08]   | `install`   | Executable with install rules | `cmake --install` of it and the members it links into a prefix               |
|  [09]   | `pack`      | Packaged member               | `cpack --preset <preset>` to `cpack/` as `TXZ`                               |
|  [10]   | `upgrade`   | `rasm`                        | `vcpkg x-update-baseline` preserves shared package and registry caches       |
|  [11]   | `clean`     | `rasm`                        | Target outputs, `-c cache` adding build trees and installed ports            |

- `test` skips the cache where a CTest file or link names a macOS application's frameworks, since the application is no task input
- `install` takes `--prefix` and `--component`, and removes files an earlier install of the same prefix wrote and this one leaves out
- `nx clean rasm` keeps configured trees and installed ports

```sh
nx build <project> -c xcode
nx check <project>
nx fix <project>
nx test <project> -c asan
nx test-host <project>
nx bench <project>
nx install <project> -- --prefix <folder>
```

Run workspace tasks through Nx from the flake shell, which states the tools and `CMAKE_SYSTEM_ENVIRONMENT_ID` they hash.

## [06]-[TESTING]

Suites sit at `tests/libs/cpp/<category>/<package>/` under `project(<member>-tests)`, in the root group of their member:
- Catch2 support supplies string makers and matchers, and test registration links it with Catch2's own `main`
- `catch2_suite(<target> [GPU] [TIMEOUT <seconds>] [SPEC <tests>])` registers matching cases at test time as `<target>::<case>`, tags as labels
- Registered cases that assert nothing fail
- Test registration runs each Catch2 case as its own CTest process in the suite's source folder, and `SKIP_IS_FAILURE` fails a skipped case
- Rhino suites run their cases in one process. Cases on `test::Headless_document` take its `tags`, which give each a process of its own
- Tag any other case `[isolated]` where it can crash the host
- `GPU` sets `RESOURCE_LOCK gpu`, serializing GPU cases within one CTest run
- GPU registration enables Metal API and shader validation except for the exact filter `SPEC "[native]"`. Register the rest with `SPEC "~[native]"`
- `target_metallib` writes `<target>.metallib` under `CMAKE_RUNTIME_OUTPUT_DIRECTORY`. A `LISTING` function receives the output path, both digests and the published `INTERFACE` sources
- `libs/cpp/graphics/materials/listing.cmake` declares the listing inputs for the library, its specimen and the portable stage and document suites
- Presets, checkouts and `nx check` share each compiled shader through one store keyed by the content of every file read and the flags
- Compiles and clangd take one of `cores / 2` places every run on the machine shares, and two runs asking for one shader share its compile
- Explicit `SOURCES` use the include roots of all `INCLUDE_TARGETS`. Otherwise each provider's `kernels` set compiles with its own include roots
- The materials project supplies its stage declarations and public headers in `INTERFACE`. Other shader libraries skip the listing scan
- The precompiled textures module records the SDK modules it imports in its dependency file. Their signatures can change when the system rebuilds the module cache
- Fixtures open the shader library at the path their target supplies. `EMBEDDED_IN` names the sources that use `#embed "<target>.metallib"`
- Metal support and Metal suites build and run on Apple silicon
- Fuzz harnesses link `compiler-rt::fuzzer`, which adds the compiler's fuzzer headers through `-idirafter`, after clang-tidy's own resource headers
- `fuzz_suite(<target> SEEDS <folder> LIBRARIES <harness>... [OPTIONS <flags>...])` registers each seed and the fuzz run
- `asan` and `xcode-asan` set `fuzzer-no-link` in `TOOLCHAIN_SANITIZERS` to register fuzzers. Crash inputs go to `.artifacts/crashes/`
- `test_package` installs and relocates a package, builds a consumer with the tree's toolchain, standards, and warnings, then removes the fixture
- `test_consumer(<package>)` checks the relocated prefix, includes, interface digest, standalone headers, exports, and load commands
- `rhino_sdk_cpp::Runtime` runs suites against the Rhino app of the SDK's major release, and `rhino_sdk_cpp_Runtime_ROOT` names another
- Suites build without Rhino and need it to run, as `rhino_sdk_cpp::OpenImageIO` links a stub of the library RhCore reads its symbols from
- Use `docs/Swift.md` for Metal compiler flags in `.config/metal.cfg`
- Use `docs/benchmarks/cpp.md` for C++ benchmarks

## [07]-[PUBLISHING]

In a versioned project, `package.cmake` packages each interface, static or shared library exposing the default `HEADERS` set.

- Each packaged target installs every set in `INTERFACE_HEADER_SETS` and `INTERFACE_SOURCE_SETS`. Members install additional runtime files separately
- A shared library in the export selects `install(PACKAGE_INFO)` for the whole project. Other projects use `install(EXPORT)` under `<project>::`
- CMake config packages find `package_dependencies` again and use `SameMinorVersion`. Header-only packages are architecture-independent
- Linkers filter exports by prefix. Package suites compare Mach-O exports with the functions declared in installed C headers
- Shared libraries generate `interface_digest.h`, declaring `<library>_interface_digest`, and a `.digest` sidecar. Keep the generated header outside the imported surface and the inputs to its own digest
- The interface digest starts from `.h` files in all interface header sets and follows local includes. It takes the first 64 bits of SHA-256 over a sorted list of relative paths and normalized content hashes
- Shared libraries take Mach-O versions from `PROJECT_VERSION` and publish their C standard
- Every packaged member installs an SBOM through `install(SBOM)` and a stripped `TXZ` through CPack
- Version actions write `project(VERSION)` as major.minor.patch alone, and a packed member with a version is a release project
- `package.cmake` gives each project a folder of its own under the output directories a preset states, dSYMs and digests included

CMake’s File API lists binaries for dependents under `artifacts`. The separate `install` entry describes the destinations of install rules.

- .NET reads `xcode` and `xcode-asan` dylibs from the library's folder under the preset’s output directory. The cached `build` supplies them
- `rasm-denoising` holds the Open Image Denoise libraries it loads beside its own. Windows arm64 reads `vec0.dll` from the `llvm` install
- `.config/dotnet/ClangSharp.targets` runs `digest.cmake` in script mode for the `InterfaceDigest` a C# binding compares at load
- Bindings fail their build on a built `.digest` that differs from the headers they read
- `Package.swift` C targets compile or import `libs/cpp/graphics` package folders through each folder's `module.modulemap`
- On macOS, install the engine under Develop in Epic Games Launcher. Set `EngineAssociation` in the host `.uproject` to the installed release
- On Mac, Nx reads `LauncherInstalled.dat` for Launcher engines and `Install.ini` for registered builds under `~/Library/Application Support/Epic`
- Unreal loads debugpy from `~/Documents/UnrealEngine/Python`. Derang attaches to its listener by address and to native editor code with LLDB
- Each `.uplugin` entry in `nx.packages` maps a `Source/ThirdParty/` folder to the `root` of a C++ project and a `configuration` preset
- Omitted presets default to `unreal`
- `@rasm/nx-unreal` adds cached target `install--<preset>-<engine release>` to that project, and plug-ins stating the project share its prefix
- That target runs the install of `@rasm/nx-cpp` with `UNREAL_ENGINE_ROOT` set to its engine, in the preset's own tree
- Compiles copy each prefix into the plug-in under the engine's host folder first

## [08]-[CHANGES]

Each sequence leaves the tree correct.

Add a package:
1. Write `libs/cpp/<category>/<package>/CMakeLists.txt` in the member form
2. Add `add_subdirectory` to root `CMakeLists.txt`, in the group of the systems it builds on and after every member it links
3. Add a `.clangd` route where a new category sits outside the existing routes

Add a dependency:
1. Add a feature row to `vcpkg.json`, with an overlay port under `.config/cmake/ports/<port>/` for an artifact or fix the registry lacks
2. Name the feature in `default-features`, with a `platform` on the dependency where the port or its members build on one system
3. Find the package `CONFIG REQUIRED GLOBAL`, and list it in `package_dependencies` when public links need it

Change a setting:
1. Edit the one file that owns the setting, and no second file
2. Add a file a port build reads to `VCPKG_HASH_ADDITIONAL_FILES`, and an environment variable it reads to `VCPKG_ENV_PASSTHROUGH`

Add a configuration:
1. Add a configure preset inheriting a family, and `tidy` or `tidy-fix` for a lint preset
2. Add a triplet file for `<family>-<sanitizer>`. Set `VCPKG_INSTALLED_DIR` to null if the preset inherits a shared install
3. Add a build preset inheriting `report` and a test preset inheriting `report`, `sanitizers`, or `tsan`, each named as its configure preset
4. Limit a host-bound preset through `condition` on `${hostSystemName}`

Upgrade:
1. Run `nx upgrade rasm`, which moves `builtin-baseline` and `flake.lock`, and with it Forge's CMake, LLVM, vcpkg, and Rhino C++ SDK
2. Move a new LLVM major through the `sysroot` row of `.config/nix/shells.nix`
3. Raise `cmake_minimum_required` and each toolchain's `cmake_policy(VERSION)` together when the tree reads a newer CMake feature
4. Update `oidn` through its `version` and `SHA512`, and rebase its patches
5. Refresh `_StockOidnSha256` in `Rasm.Metal.Tests.csproj` for the stock macOS archive of the new `oidn` version
6. Update the `benchmark` overlay through its `REF`, `SHA512` and `version-date` together
7. Remove the `benchmark` overlay once the registry holds its crash fix and [macOS thread CPU timing](https://github.com/google/benchmark/pull/2341)

Add a suite or benchmark:
1. Write `tests/libs/cpp/<category>/<package>/CMakeLists.txt`, or a benchmark folder under `tests/benchmarks/cpp/`
2. Register tests through Catch2 registration, and link benchmarks to the benchmark harness
3. Add `add_subdirectory` under `BUILD_TESTING` in its member's group of root `CMakeLists.txt`
4. Use `nx test <project>` for a portable suite, `nx test-host <project>` for a hosted suite and `nx bench <project>` for a benchmark

## [09]-[TRAPS]

Cases that cost sessions time:
- Test data reads as zeros -> move `static constexpr` arrays outside `consteval` functions to namespace scope, where Clang 23 emits their values
- `nx test <project>` finds no target -> run `nx test-host <project>`, where a hosted executable moves its suite
- Task ending as `skipped` -> the preset it names leaves the member out, by a condition of root `CMakeLists.txt` other than a system
- Target or edge missing from a project -> name it in the project's list file or a function the tree defines, as the graph reads those
- Configuration on one machine alone -> read `CMakeUserPresets.json`, which Git ignores and the plugin graphs
- Configure outside the flake shell -> run inside it, where `CMAKE_SYSTEM_ENVIRONMENT_ID` and every tool path come from
- Preset `errors.uninitialized` added -> keep unset-variable checks in `package.cmake`, since ports and generated package configs fail it
- Header parsed in the wrong language -> keep C++ in `.hpp` and set the source `LANGUAGE` for an Objective-C `.h` or a mixed target’s Objective-C++ `.hpp`
- Toolchain flags applied twice -> keep `include_guard(GLOBAL)`, since vcpkg includes a chainloaded file twice in one scope
- Scratch variables leaking into ports -> wrap toolchain work in `block(SCOPE_FOR VARIABLES PROPAGATE <result>)` after `cmake_policy(VERSION)`
- Every port rebuilding after an unrelated config edit -> hash only the files a triplet reads, never a whole shared config
- Ports built for the wrong architecture or macOS -> keep the triplet's system, processor, and deployment target passthrough
- Instrumented and plain ports sharing one install -> give the sanitizer preset its own triplet and installed folder
- `clang-tidy` parsing the SDK's libc++ -> use the lint tree’s `compile_commands.json` and the compiler named in each command
- Custom check missing from the editor -> run `nx check <project>`, since clangd loads no custom check
- Missing editor command -> list the header in the owning target’s file set. For a standalone file use the flags of its actual consumer
- Editor misses every header, `interface_digest.h`, a `.metallib` or generated cases -> run `dev-setup clangd`, which prepares the lint tree
- New `add_custom_command` whose output a source includes -> mark it `CODEGEN`, so configuring a lint preset writes it
- Metal source errors -> use metal-analyzer for shader bodies and clangd for the C2y declarations in `math.metal` and `noise.metal`
- `unreal` absent from `cmake --list-presets` -> set `UNREAL_ENGINE_ROOT`, which `@rasm/nx-unreal` sets for its runs
- Moved native outputs or ports -> update `NativeOutputRoot` or `NativeTreeRoot` in `Directory.Build.props` and the affected `NativeAsset` rows
