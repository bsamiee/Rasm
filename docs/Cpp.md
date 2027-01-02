# [CPP]

CMake workspace of C, C++, Objective-C, Objective-C++, and MSL sources: presets, toolchain files, vcpkg ports, clang tooling, and the Nx targets built from them.

## [01]-[LAYOUT]

Files of the C++ workspace, each the one place to edit what it owns:

| [INDEX] | [PATH]                                             | [OWNS]                                                                           |
| :-----: | :------------------------------------------------- | :------------------------------------------------------------------------------- |
|  [01]   | `CMakeLists.txt`                                   | Target policy, warnings, ThinLTO, package order, project include, overlay inputs |
|  [02]   | `CMakePresets.json`                                | Families, standards, build types, sanitizers, port features, step presets        |
|  [03]   | `vcpkg.json`                                       | Port catalog as features, registry baseline, overlay roots                       |
|  [04]   | `.config/cmake/toolchains/clang.cmake`             | Flags of every family: hardening, sanitizers, debug info, source paths           |
|  [05]   | `.config/cmake/toolchains/<family>.cmake`          | Compiler, standard library, and linker of one family                             |
|  [06]   | `.config/cmake/triplets/<triplet>.cmake`           | Architecture, linkage, build type, ABI hash inputs, sanitizer of ports           |
|  [07]   | `.config/cmake/ports/<port>/`                      | Port the registry lacks or needs patched: `version`, `SHA512`, patches           |
|  [08]   | `.config/cmake/package.cmake`                      | Published files, components, exports, digests, dSYMs, installation, SBOM, CPack  |
|  [09]   | `.config/cmake/exports.cmake`                      | Export list of a Windows library, read from its objects and components           |
|  [10]   | `.config/cmake/metallib.cmake`                     | Metal compilation, linking, pipeline archives and paired listings                |
|  [11]   | `.config/metal.cfg`                                | Metal language, arithmetic, diagnostics and analyzer flags                       |
|  [12]   | `.config/metal-textures/`                          | Clang module that precompiles common Metal texture specializations               |
|  [13]   | `.config/cmake/digest.cmake`                       | Interface and shader digests                                                     |
|  [14]   | `.config/cmake/Find<package>.cmake`                | Imported targets of `rhino_sdk_cpp` and `compiler-rt` and their components       |
|  [15]   | `assets/sdks/rhino/cpp/`                           | McNeel SDK, Mac link stubs, Xcode settings, scripts and samples                  |
|  [16]   | `libs/cpp/<package path>/CMakeLists.txt`           | Project, targets, and links of one package                                       |
|  [17]   | `libs/cpp/<package path>/module.modulemap`         | Clang module of one package and the headers it leaves out                        |
|  [18]   | `libs/cpp/data/parameters/listing/`               | Listings and preset constants from package headers and JSON                      |
|  [19]   | `libs/cpp/graphics/emulation/lower.cmake`          | Shader and host units for CPU execution                                          |
|  [20]   | `tests/CMakeLists.txt`                             | Order and systems of support, suites, and benchmarks                             |
|  [21]   | `tests/libs/cpp/<package path>/`                   | Suites of one package                                                            |
|  [22]   | `tests/benchmarks/cpp/<category>/<package>/`       | Benchmarks of one package                                                        |
|  [23]   | `tests/support/cpp/sources.cmake`                  | Executable from the units and headers of a folder                                |
|  [24]   | `tests/support/cpp/testing/`                       | Catch2 support, suites, case discovery, and fuzzers                              |
|  [25]   | `tests/support/cpp/metal/`                         | Metal support, suites, benchmarks, and executables                               |
|  [26]   | `tests/support/cpp/package/`                       | Outside project that installs, moves and reads a package                         |
|  [27]   | `tests/support/cpp/{bench,rhino_host,background}/` | Benchmark harness, Rhino suites and benchmarks, and background-app library       |
|  [28]   | `tests/support/cpp/{materials,meshes}/`            | Material references and solid mesh fixtures                                      |
|  [29]   | `.clang-tidy`                                      | Checks, check options, `CustomChecks` queries, `ExtraArgs`                       |
|  [30]   | `.clang-format`                                    | Format of C, C++, Objective-C, Objective-C++ and Metal                           |
|  [31]   | `.clangd`                                          | Compile database per folder, editor diagnostics, index scope                     |
|  [32]   | `.config/hk.pkl` step `gersemi`                    | CMake format: line length, command definitions                                   |
|  [33]   | `products/developer/nx/cpp/`                       | `@rasm/nx-cpp` plugin, executors, version actions                                |
|  [34]   | `.config/nx.json` `@rasm/nx-cpp` options           | Output path of reports and archives, host packages                               |
|  [35]   | `.config/nix/shells.nix` C++ and `sysroot`         | Tools, environment variables, LLVM major                                         |
|  [36]   | `flake.lock`                                       | Forge releases of every C++ tool and the Rhino C++ SDK                           |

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
|  [15]   | `$XDG_CACHE_HOME/compilation/`                           | Shaders and clangd findings, by content          |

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
- Shell `windows` on x86-64 Linux supplies LLVM-MinGW with UCRT, Clang and libc++, and Rust's standard library for both Windows architectures
- Shell `windows` holds the .NET SDK for Nx project evaluation, and shell `release` includes shell `windows` on that system
- Triplet `llvm` passes the caller's compiler launchers and `SCCACHE_*` variables through untracked
- `VCPKG_ABI_ENVIRONMENT_ID` includes CMake alongside the compiler and sysroot, since forced system tools report version `0` to vcpkg
- `CMAKE_<LANG>_COMPILER_LAUNCHER` routes C-family and vcpkg port compiles through sccache without changing `VCPKG_ENV_PASSTHROUGH` ABI hashes
- Machines set the launchers with `sccache`. Hosts without it, CI runners included, compile uncached into the same build folders
- `RHINO_SDK_CPP_ROOT` names Forge's Rhino C++ headers, Xcode settings, and framework stubs on macOS, which `Findrhino_sdk_cpp.cmake` imports

`PRESET_FAMILY` selects the host and default target triplets and the toolchain under `.config/cmake/toolchains/`.

| [INDEX] | [FAMILY] | [PRESETS]                                                      | [COMPILER]                                  | [HOSTS]                            |
| :-----: | :------- | :------------------------------------------------------------- | :------------------------------------------ | :--------------------------------- |
|  [01]   | `llvm`   | `default`, `release`, `asan`, `tsan`, `lint`, `fix`            | Flake LLVM `clang++`                        | Linux |
|  [02]   | `xcode`  | `xcode`, `xcode-asan`, `xcode-tsan`, `xcode-lint`, `xcode-fix` | Flake LLVM `clang++`                        | Mac                                |
|  [03]   | `unreal` | `unreal`                                                       | Engine Clang on Linux, Apple Clang on macOS | Linux or macOS with the engine     |
| [04] | `mingw` | `win-arm64`, `win-x64` | LLVM-MinGW `clang++` | x86-64 Linux |

Family toolchains:
- `llvm.cmake` takes the first `clang++` on `PATH` and resolves both drivers through `-print-prog-name`
- `llvm.cmake` links libc++ and libc++experimental static and hidden, through `-load_hidden` on macOS and `--exclude-libs` on Linux
- LLD links LLVM bitcode on macOS, and AddressSanitizer presets link through Apple `ld` so C++ exceptions unwind to their handlers
- On Linux, the config beside `clang++` selects libc++, compiler-rt, libunwind and LLD for clang, clang-tidy and clangd
- Set `CMAKE_LINKER_TYPE` to choose another installed linker
- Linux targets build with PIC and `-glldb`
- Linux libraries need glibc 2.34 and load libc, libm, libdl and libpthread alone, read from a release `rasm-meshes`
- The `win-arm64` and `win-x64` presets inherit `release` and build the libraries without their suites. In `navgan run -- flakenv exec --dev-shell windows -- nx build rasm-materials -c win-arm64`, the host compiler runs the generators and the cross-compiler writes the Windows DLLs
- The MinGW triplet builds Embree with its internal task system. On ARM64 the toolchain reads the Windows declarations before switching Embree's intrinsics to Clang vector indexing. Meshes use oneTBB directly
- With `BUILD_TESTING=OFF`, CMake removes the suite and benchmark features from the manifest defaults. Unreal also omits the single-architecture Apple libraries and the picture encoder
- `xcode.cmake` includes `llvm.cmake` and links the macOS libc++ in place of a hidden copy, as Rhino passes C++ types across its SDK
- `xcode.cmake` reads the SDK’s libc++ `__config_site` with `-imacros` for the system library’s ABI and availability annotations
- `CMAKE_LINK_WARNING_AS_ERROR` makes driver and linker warnings fatal, and CMake passes `-fatal_warnings` to LLD and Apple `ld` on macOS
- `TOOLCHAIN_LTO` enables ThinLTO of Release targets in root `CMakeLists.txt`. `TOOLCHAIN_LTO_CACHE_DIR` supplies the linker cache path
- Static libraries compile without ThinLTO, as other toolchains cannot link the bitcode of an installed one
- Links prune ThinLTO caches past 1 day
- They also prune them past `TOOLCHAIN_LTO_CACHE_PERCENT` on macOS and `TOOLCHAIN_LTO_CACHE_BYTES` elsewhere
- `unreal.cmake` takes the SDK and compiler settings from the engine at `UNREAL_ENGINE_ROOT`, including `-fvisibility-ms-compat` and `-fno-rtti`
- `unreal.cmake` builds both macOS architectures with Apple's `clang++`, `ar` and `ranlib`
- Its deployment target is the lower one of the engine's `Mac_SDK.json`
- `unreal.cmake` builds Linux against the `LINUX_MULTIARCH_ROOT` sysroot, else the engine's, with `-fno-exceptions` and its static libc++

## [03]-[MANIFESTS]

`vcpkg.json` is the one port catalog:
- Each feature names a capability. Keep ports required together in one feature, including the benchmark harness and its dependencies
- `default-features` selects features for ordinary builds. A dependency’s `platform` limits it to a system
- The Apple Silicon dependencies of Rhino, simulation and denoising use the same platform constraint
- `configuration` names the overlay roots, and root `CMakeLists.txt` makes every file under them a configure input
- Overlay port `cavalier-contours` publishes the `cavc` headers as a CMake interface target
- Overlay port `exprtk` publishes the `exprtk.hpp` header of release 0.0.3 as a CMake interface target
- Overlay port `oidn` builds Open Image Denoise's Metal device alone, dynamic and unversioned as `liboidn-metal`
- `oidn` patches stream the Metal network in strips of rows to limit memory use. Unpatched devices can exceed `maxMemoryMB`
- Overlay port `sqlite-vec` builds `vec0.dll` for Windows ARM64. The registry port supplies only a static library
- Overlay port `benchmark` lets [all-skipped complexity families](https://github.com/google/benchmark/pull/2365) report errors in place of crashing

Manifests state what is true of one package: its project, targets, links and the conditions of a target. `package.cmake` adds what packages share.

```cmake
project(<prefix>-<package> VERSION 0.1.0 DESCRIPTION "<description>")

# --- [TARGETS] --------------------------------------------------------------------------

file(GLOB_RECURSE units CONFIGURE_DEPENDS "*.cpp")
add_library(${PROJECT_NAME} STATIC ${units})
target_interface(${PROJECT_NAME})
target_link_libraries(${PROJECT_NAME} PUBLIC <prefix>-<dependency>)
```

Functions a manifest calls:

| [INDEX] | [CALL]                                                             | [EFFECT]                                                                                        |
| :-----: | :----------------------------------------------------------------- | :---------------------------------------------------------------------------------------------- |
|  [01]   | `target_interface(<target>)`                                       | Publishes headers, kernels, JSON documents and Clang module of the folder                       |
|  [02]   | `target_exports(<target> <prefix>…)`                               | Limits a shared library, and its listing, to C functions opening with a prefix                  |
|  [03]   | `target_components(<target> <target>…)`                            | Composes a shared library of other targets and publishes their C headers                        |
|  [04]   | `target_frameworks(<target> <scope> …)`                            | Links Apple frameworks by path in the tree and by name once installed                           |
|  [05]   | `target_metallib(<target> …)`                                      | Compiles the shader library of a target, after `include(metallib)`                              |
|  [06]   | `target_metal_archive(<target> …)`                                 | Adds `<target>_capture` to describe pipelines and `<target>_archive` to compile them             |
|  [07]   | `package_listing(<output> PACKAGES <folders>…)`                    | Generates one output of package folders, by its ending `.json`, `.h`, `.swift` or `.cpp`        |
|  [08]   | `target_listing(<target> [<folder>…] [FROM <folder>…])`            | Writes and installs `<target>.json` with records, looks and C interface, and adds `presets.h`   |
|  [09]   | `target_presets(<target> [<folder>])`                              | Publishes `<folder>/presets.h` with one `<record>_<look>` constant per fixed look               |
|  [10]   | `target_limits(<target> [<folder>])`                               | Compiles the ranges its headers state with `PARAMETER` into it, for `limits_of<Record>()`       |
|  [11]   | `target_metal_sources(<target> SOURCES <files>…)`                  | Lowers shaders to C++ and links the emulation library                                           |
|  [12]   | `target_metal_host_sources(<target> <files>…)`                     | Compiles host sources as C++ for emulation                                                      |

- Leave `LANGUAGES` out of `project()`, as the root enables the languages of each system and Linux has no `OBJCXX`
- Name the target in each `add_library` itself, as Nx reads a loop variable there as one target called `${library}`
- Read `SOURCE_SET_kernels` after `target_interface`, which fills it
- Listings, presets and limits read the folder of the target. Name a folder below a root of its `HEADERS` where the manifest sits elsewhere
- Listings take the prefixes of `target_exports`. A target without that call states them in `EXPORTS`
- `project()` brings the `CMAKE_INSTALL_*` folders of `GNUInstallDirs`

### [03.1]-[PUBLISHED_FILES]

`target_interface` reads the package's folder, so a new header or `.metal` needs no manifest edit:
- `.h` files enter `HEADERS` and `.metal` files enter `kernels`
- The module map, `.json` files and `listing.jq` enter `documents`, which Clang and the listing generator read in an installed package too
- Interface libraries publish `.hxx` in `HEADERS` too, as only their readers can include one
- In other targets, each `.hxx` belongs to the target whose files include it. Those a kernel or published header includes join `HEADERS`
- State a `.hxx` for C++ readers of a target with units through `target_sources(<target> PUBLIC FILE_SET HEADERS … FILES <header>.hxx)`
- Shaders of `target_metallib(… EMBEDDED_IN <source>)` stay out of `kernels`, as no consumer compiles them
- Published `.h` files require C23 of their readers, and published `.hxx` files C++26. Presets set both for the package's own units
- Static libraries publishing a `.h` compile with default visibility, so a shared library linking them can export their C functions
- Shader-only headers hold their body behind `#ifdef __METAL_VERSION__`, which leaves C and Swift nothing to read
- Folders with a `CMakeLists.txt` hold no other one below them, as the outer package would publish the inner one's files

Module maps cover their folder:

```text
module <Library>Layout {
    use <Dependency>Layout
    umbrella "."
    export *
}
```

- Packages no C importer reads hold no module map
- Exclude any `.h` published by a different target. Exclusions can name generated headers before they exist
- `target_interface` reads the `exclude header` rows, and an excluded `.h` leaves `HEADERS` too. Publish it through its own target
- `use` names the modules a header includes. SwiftPM reads those dependencies for native targets and their interface digests

### [03.2]-[SYSTEMS]

Conditions sit on the package in the root list or on one target in its manifest:
- Root `CMakeLists.txt` lists packages once, under the systems they build on, and `tests/CMakeLists.txt` lists the rest
- List a package after those it links, as CMake cannot name a target of one declared later
- `BUILD_TESTING` takes `tests/` out of a tree, as preset `unreal` does
- Targets building on fewer systems than their package keep the condition in the manifest
- Use the system (`if(APPLE)`) for a target needing its SDK, and `if(TARGET <target>)` for one linking a target a tree can lack
- `VERSION` stays in one unconditional `project()`, which enables packaging of eligible targets. Each system's archive holds the targets it builds
- Missing dependencies fail the configure with CMake's message

### [03.3]-[DEPENDENCIES]

Links of a target state what it needs, once:
- Installed CMake configs find the package of each target they link. Private links of a static library count, as its reader links them too
- `package_dependencies` names packages from outside this tree that a static or interface library links
- Targets answer to their installed name in the tree too (`<project>::<target>`), so a published `.cmake` file uses that name
- Installed configs include each `.cmake` file their targets publish in a file set
- Shared libraries link packages privately and install the headers their own include, with the module maps of those packages, in `linked_headers`
- Link a shared library publicly from another one that calls its functions, as readers need both files
- Write `"$<BUILD_LOCAL_INTERFACE:<target>>"` for a header-only package that units alone read, which leaves it out of the installed links
- Read `"$<TARGET_PROPERTY:<target>,HEADER_DIRS>"` for a shared library's source headers alone. `COMPILE_ONLY` also imports its generated digest directory
- `find_package` takes `CONFIG REQUIRED GLOBAL`, and later packages and suites read its imported targets
- Frameworks link through `target_frameworks`, since `CMAKE_LINK_LIBRARIES_ONLY_TARGETS` refuses a name alone
- `NEEDED` frameworks stay linked where nothing calls them, also beside a target that links the same one plainly

### [03.4]-[SHARED_LIBRARIES]

Shared libraries serve runtimes outside C++ and Swift, which load one file:
- `target_exports` gives macOS a symbol pattern, Linux a version script and Windows a list `llvm-nm` reads from the objects
- Undefined symbols fail the link on every system. Sanitizer presets skip that check on Linux, where the program supplies their runtime
- `target_components` loads static libraries whole, as nothing in the library calls the functions it exports for them
- Components bring the packages they link publicly, and a consumer of the library needs none of them installed
- Compose a library of one `OBJECT` target where its suites or other libraries link the same units
- Both material libraries link `rasm-meshes-objects` privately. A host that calls `mesh_` functions links `rasm-meshes` directly. Only mesh records cross the material interface
- Shared libraries of one project share one `interface_digest.h`. It covers the union of their public C headers, including operations that only one library exports
- Each looks for the shared libraries it links beside itself, installed or copied from the build. Put them in one folder

## [04]-[SETTINGS]

CMake publishes C23 and C++26 feature requirements. Member builds and installed-package clients share `.config/cmake/dialects.cmake`. It selects `-std=c2y` for C and Objective-C from Clang 19. Clang 23 adds `-std=c++2d` for C++ and Objective-C++. The compilers bundled with Unreal use the newest C++ standard they support.

Settings in force beyond tool defaults:

| [INDEX] | [SETTING]                                      | [FILE]                       | [ENABLES]                                              |
| :-----: | :--------------------------------------------- | :--------------------------- | :----------------------------------------------------- |
|  [01]   | `CMAKE_{C,CXX}_STANDARD` newest                | `CMakePresets.json` `tree`   | C23 and C++26 as public build requirements             |
|  [02]   | `CMAKE_<LANG>_{STANDARD_REQUIRED,EXTENSIONS}`  | `dialects.cmake`             | No fallback standard, no GNU dialect                   |
|  [03]   | `CMAKE_CXX_SCAN_FOR_MODULES` off               | `CMakePresets.json` `tree`   | No module scan while no member declares a named module |
|  [04]   | `-fexperimental-library`                       | `llvm.cmake`                 | Experimental libc++ features                           |
|  [05]   | `_LIBCPP_ASSERTION_SEMANTIC_ENFORCE`           | `xcode.cmake`                | Hardening assertions that report and abort             |
|  [06]   | `_LIBCPP_HARDENING_MODE` debug, then extensive | `clang.cmake`                | Checked libc++ in Debug, then optimized configurations |
|  [07]   | `LLVM_MINGW`                                  | `mingw.cmake`                 | Windows cross-compilers, headers and libraries             |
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
|  [18]   | `-Weverything`, `-ferror-limit=0`              | Root `CMakeLists.txt`        | Every clang warning, every error of a unit reported    |
|  [19]   | `CMAKE_LINK_LIBRARIES_ONLY_TARGETS`            | Root `CMakeLists.txt`        | Link items name a target or file, never a library name |
|  [20]   | `CMAKE_VISIBILITY_INLINES_HIDDEN`              | Root `CMakeLists.txt`        | Inline functions stay out of library exports           |
|  [21]   | `errors` (author, unusedCli)                   | `CMakePresets.json` `tree`   | Author findings and unread variables fail a configure  |
|  [22]   | `CMD_UNINITIALIZED` as `SEND_ERROR`            | `package.cmake`              | Unset-variable reads fail the deferred member pass     |
|  [23]   | `install(PACKAGE_INFO)`, `install(SBOM)`       | `package.cmake`              | CPS per shared library, one SBOM per package           |
|  [24]   | `-fmax-type-align=8`                           | Root `CMakeLists.txt`        | Vector loads from unaligned arrays on x86-64           |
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
- Package presets follow the build presets `release` on Linux, `win-arm64` and `win-x64` for Windows and `xcode` on macOS
- Debug native code with `xcode-asan` on macOS and `default` elsewhere. Mac sanitizer presets use `-O0`
- `lint` and `xcode-lint` inherit `tidy`, which builds `Debug` without precompiled headers, and `fix` and `xcode-fix` inherit `tidy-fix`
- Both lint presets build in `.cache/.build/cmake/lint`, and both fix presets in `.cache/.build/cmake/fix`, as one host runs one family
- `tidy` uses the shell's `CLANG_TIDY_LAUNCHER`. CMake passes each compilation’s flags to clang-tidy. ctcache replays results for matching preprocessed source, configuration and arguments across checkouts, including cached diagnostics
- `tidy-fix` disables ctcache so every unit exports fixes and treats findings as warnings
- CMake resolves `fixes` relative to each target’s binary directory

Toolchain flags:
- `clang.cmake` sets every flag through `_INIT` variables, which reach try-compiles, ports, and package consumers, and seed a tree's cache once
- Sanitizer presets keep frame pointers and sibling calls, and give optimized configurations Debug hardening
- Objective-C and Objective-C++ take the C and C++ compiler, target, and flags, and `.mm` units build as C++ units do
- Ports take `TOOLCHAIN_SANITIZERS` `address` or `thread` alone, from triplets `*-asan` and `*-tsan`

Options of every target:
- LLVM clang takes `-Wno-lifetime-safety-lifetimebound-violation`, since it reports borrows through `std::expected` and range adaptors falsely
- Lint trees verify public and private file sets with `VERIFY_<SCOPE>_HEADER_SETS`
- In lint and fix presets, folder-based suites and benchmarks compile as object libraries. Their private header checks inherit the same compiler options without linking test executables or their shader libraries. Other presets build the executables and discover the tests
- An explicit source `LANGUAGE` wins there. Otherwise `.h` takes C, and `.hxx` takes Objective-C++ in a target with Objective-C++ units or both C++ and Objective-C units, and C++ in others
- `target_metal_host_sources` assigns C++ to the processor target’s source set. The same `.mm` files compile as Objective-C++ in the Metal target. Both compile the original sources with the target’s diagnostics
- `-Wno-align-mismatch` accepts packed vectors in templates, which drop the alignment of the typedef. Loads from a 4-byte address are safe on x86-64 and arm64
- Sanitizer presets still stop at a reference to such a vector off its 8-byte boundary. Pass the vector by value there
- `-Wno-empty-translation-unit` accepts shader-only headers, which leave a C unit empty
- Reuse precompiled headers between targets with the same language and compile options. Give declarations consumed without the SDK their own interface target when that lets C++ consumers use them independently
- Clang-tidy reads the nearest configuration for each source. The Metal declarations inherit the root rules and use the SDK’s capitalization. CMake includes the native configurations in the cache key
- Apple shared libraries write a fresh dSYM after each link outside lint trees

Triplets:
- Native triplets build static Release ports through `llvm`
- `mingw` builds static ports for the architecture of the preset and links the C++ and threading runtimes into each DLL
- System name, `CMAKE_CROSSCOMPILING=OFF`, and `CMAKE_SYSTEM_PROCESSOR` keep vcpkg from building a port as a cross build
- `VCPKG_ENV_PASSTHROUGH` hashes `MACOSX_DEPLOYMENT_TARGET`, `SDKROOT`, and `VCPKG_ABI_ENVIRONMENT_ID` into ABIs, and `PATH` passes unhashed
- `VCPKG_HASH_ADDITIONAL_FILES` covers toolchains, triplets, SDK version and libc++ configuration, and Unreal’s `Build.version`

Clang tooling:
- `Checks` omits `custom-*`, which preset `tidy` adds through `--checks`
- `hk check` runs the `custom-*` checks on each `.c` and `.cpp` below a folder with a `compile_flags.txt`, using its flags
- On macOS it adds `.m`, `.mm` and the `macos` category
- Sources outside CMake and SwiftPM state their flags in a `compile_flags.txt` beside them, which clangd, clang-tidy in `hk check` and their own build read
- `nx check <project>` runs configured clang-tidy groups and `custom-*` on translation units in the lint preset
- `nx check--cpp-clangd rasm -- <path>` reports the first diagnostics publication per selected C-family file, including notices, hints and related locations. Omit the path for workspace scope
- That target is part of `nx check rasm` and runs where the tree builds every member, as Linux lacks the SDK of Apple files
- Setup step `clangd` configures `xcode-lint` for editors on a Mac. Headless `run-on` checkouts skip this editor step. Nx configures the tree for targets that need it
- `.clangd` reads `.cache/.build/cmake/lint` for C++ libraries, package clients, tests and .NET fixture headers. Links under `libs/swift/graphics/NativeHeaders/include` use the same commands as their targets in `libs/cpp`
- `database_headers` writes a compile command for each `.h` and `.hxx` in the lint tree. The command carries the owner’s include paths, definitions, dialect and header language. Objective-C and Objective-C++ commands include ARC
- `.clangd` reads files owned by Swift targets with `/usr/bin/clang` and their headers as Objective-C, as Swift's importer does. `QueryDriver` and `-nobuiltininc` select its built-in headers once
- `nx upgrade @rasm/darwin`, `hk check` on macOS and `clangd` compile `sdk.cpp` with `libs/typescript/macos/darwin/compile_flags.txt`
- The lint and fix presets budget one concurrent compiler and clang-tidy process pair per 4 GiB of host memory, rounding up. `ANALYSIS_MEMORY_MIB` sets that estimate. A configured `CMAKE_JOB_POOL_COMPILE` takes precedence. `CMAKE_BUILD_PARALLEL_LEVEL` can further limit the whole build. Ordinary builds keep Ninja’s scheduling.
- VS Code uses the workspace CMake and leaves configuration to setup and Nx. clangd indexes the original headers, skips CMake’s generated header verification units and runs background indexing at low priority. Nx reuses up to `parallel` single-worker clangd processes with background indexing off. Both keep preambles in memory
- Standalone sources take their language and dialect from the `compile_flags.txt` beside them. `.clangd` supplies it for SwiftPM headers
- Headers used for their template specializations alone open with `// IWYU pragma: always_keep`, which clangd and clang-tidy read
- The shading suites and kernels share their input layouts in `probes.h` and `fields/noise_inputs.h`. CMake verifies both headers as C2y and publishes their compilation commands to clangd
- The processor's Metal headers compile as C++. Their selectors and enum cases follow Apple's spelling. Pixel formats, data types and texture types keep the SDK's `NSUInteger` width, including values outside the named subset
- The Metal compiler reads the shaders. C++ suites compile the output of `lower.sed`. Mahak supplies the sheets in a generated translation unit. The `rasm-mahak-print` CMake target gives clangd and clang-tidy the renderer and its `print.hxx` contract
- `.clangd` and `.clang-tidy` leave Rhino SDK headers out of include analysis, as SDK names arrive through its precompile headers
- `gersemi` reads the definitions of vcpkg, Catch2 and each list file of the tree declaring a function or macro, and formats their keyword arguments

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
- External sources and file globs follow their CMake declarations
- Toolchain files and triplets of every preset enter each hash, so configuring another preset keeps it
- `check` hashes dependency headers and the CMake files that define their compile options
- `build` caches the project's own folder under the output directories a preset states, else its build folder without CMake's own files
- Port `build` configures a preset installing the port, uncached, as vcpkg caches ports itself

Tasks configure what they need, with no step before them:
- Tasks configure their one preset, then read its File API reply for the targets, fixes and benchmarks of their project
- Members a preset leaves out by any other condition end as `skipped`, naming the preset, and enter no cache
- A new or changed `Ninja` manifest triggers `ninja -t cleandead` to remove outputs missing from the new build rules
- `Ninja Multi-Config` trees skip it, as it deletes the objects of other configurations
- Configures drop the trees of deleted presets
- Nx groups compatible tasks by tree, preset and arguments. Each group locks its binary directory through configure, build and follow-up steps
- Builds without follow-up steps report each project once its last Ninja step ends, and Nx caches it then
- Failed steps belong to the project holding their output. Projects such a step stops end as `skipped` beside it, and fail with its output alone
- A Ninja batch skips per-project dry runs when the whole batch is current. After a failure it keeps building and traces dependencies only for projects still waiting
- Steps without a build or follow-up command always run CMake
- Configure steps run `cmake --fresh` after a failed run or a change to the resolved preset, its environment, or toolchain files
- On an unchanged Ninja tree, Ninja updates `build.ninja` before the executor selects targets. The tree keeps earlier `-D` arguments

Executables are classified by the words their targets and the targets they link state:
- Nx selects the first matching host from `hostPackages`, `hostLinks` (Metal, MetalFX, AppKit, UIKit and app frameworks by default), then GPU APIs
- `COMPILE_ONLY` and `HEADER_DIRS` references contribute build dependencies without selecting a host. Reading a `.metal` file alone marks no host
- Benchmark executables name `benchmark::benchmark` or `benchmark::benchmark_main`
- Suites hold hosted or portable executables alone, as one hosted executable moves its whole suite to `test-host`
- `project()` decides nothing here, so a package can name Metal in its description and keep portable suites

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

Suites sit at `tests/libs/cpp/<package path>/` under `project(<member>-tests)`, in the root group of their member. Manifests state what a suite links:

| [INDEX] | [CALL]                                                                  | [REGISTERS]                                   |
| :-----: | :---------------------------------------------------------------------- | :-------------------------------------------- |
|  [01]   | `add_suite(<target> LIBRARIES <libraries>...)`                          | Cases that run on every system, and fuzz runs |
|  [02]   | `add_metal_suite(<target> LIBRARIES <packages>... [TIMEOUT <seconds>])` | Cases that run shaders on the GPU             |
|  [03]   | `add_rhino_suite(<target> LIBRARIES <packages>...)`                     | Cases that need the Rhino application         |
|  [04]   | `test_package(<target> [CLIENT <source>])`                              | Outside project reading the installed package |

- Nx reads the body of the function a manifest calls and none of its arguments, so the name of the function decides `test` or `test-host`
- Link a library that needs Metal or Rhino through the function of that host. `add_suite` leaves its cases in `test`, on systems lacking the host
- Give portable and hosted cases of one package a folder and a project each, with no manifest above them (`materials/limits`, `materials/baking`)

### [06.1]-[CASES]

Suites compile every `.cpp`, `.mm` and header of their folder and its subfolders, so a new case or file needs no manifest edit:
- `client.*` stays out, as the outside program of a package
- Include a header of the suite as `<category>/<package>/<path>`, and shared support as `<folder>/<file>.hxx`
- CTest names a case `<target>::<case name>` and labels it with its tags
- Select cases with `nx test <project> -- -R '<case expression>'` or a tag with `-L '<tag>'`. Use one expression for related failures so the suite and its dependencies build once
- Each case runs in its own process in the suite's source folder. The default timeout is 60 seconds. A suite can override it through `discover_cases`
- Cases that assert nothing fail, as does a skipped case
- Rhino runs one process per top-level subject folder. Catch2 selects files by stem, so keep stems distinct across folders. Cases on `test::Headless_document` take its `tags`, which give each a process of its own
- Tag any other Rhino case `[isolated]` where it can crash the host
- `rhino_sdk_cpp::Runtime` runs suites against the Rhino app of the SDK's major release, and `rhino_sdk_cpp_Runtime_ROOT` names another
- Rhino suites build without the app because `rhino_sdk_cpp::Runtime` links a stub for the OpenImageIO library RhCore needs

### [06.2]-[SHADERS]

Metal suites build and run on Apple silicon, one case on the GPU at a time:
- `.metal` files of the folder and the kernels of each linked package enter one shader library, which `Compute_harness::open()` loads
- Linked libraries with a shader library of their own give its path in a definition named for them (`rasm-simulation` in `SIMULATION_SHADERS`)
- `OPTIONS <flags>...` compiles the shaders of a suite with other flags, and `LISTING` writes a listing beside them
- Cases run under API and shader validation. Tag a case `[native]` where validation changes what it measures or takes minutes
- Cases tagged `[ends]` run before every other case of their suite, which wait for them to pass. Use one where a shader can run without end
- `target_metallib` writes `<target>.metallib` under `CMAKE_RUNTIME_OUTPUT_DIRECTORY`. `INTERFACE` names sources whose contents pair it with a listing of the folder, written beside it as `<target>.json`
- Plans use `within_limits(record, record.member)` for a record and `entry_within_limits<&Record::list>(entry, row, entry.member)` for a list entry. Both functions in `graphics/scheduling/limits.hxx` check all declared ranges when the member arguments are omitted
- Whoever links a package reads its looks from `presets.h`, which lists them in `<FOLDER>_PRESETS(APPLY)`. [SwiftPM](Swift.md#03-manifests) generates Swift extensions from the same listing
- Both generators keep storage for fixed rows and single records behind pointers to const. They report and skip looks with fields, responses, pictures, paths or pointers requiring runtime storage
- Faults name their file and line, all in one run. Those of a listed package stop its build, and one of a package it draws from warns and leaves out that look or limit
- Other hosts read a look by its name from the listing
- A package adds facts of its own through a `listing.jq` beside its headers, as materials do for stages and channels
- Presets, checkouts and `nx check` share each compiled shader through one store keyed by the content of every file read and the flags
- Ninja schedules shader builds. The Nx Metal analyzer processes up to `parallel` shaders at once. Concurrent requests for the same shader share one compilation
- `KERNELS` names targets whose `kernels` sets the library holds, each compiled with the include roots of its target. A composed library takes those of its components
- `SOURCES` adds single files, which use the include roots of `KERNELS` and `INCLUDE_TARGETS`
- `target_interface` publishes the Metal files named in `SHADER_FUNCTIONS` for other shaders to call. Both `KERNELS` and `INCLUDE_TARGETS` link those functions. For stage libraries that read material guides, pass `INCLUDE_TARGETS rasm-materials` to `target_metallib` or `FUNCTIONS rasm-materials-processor` to `target_metal_sources`
- Shaders search source folders alone, as a generated folder in the flags would compile them again for each preset. Pass `OPTIONS -I<folder>` to read `presets.h`
- The materials project supplies its stage declarations and public headers in `INTERFACE`. Their contents pair the shader library with its listing
- The precompiled textures module records the SDK modules it imports in its dependency file. Their signatures can change when the system rebuilds the module cache
- `EMBED` links the Metal library into `__TEXT,__metallib`. Object linting needs the compiled shader only for the sources that `EMBEDDED_IN` names, which use `#embed "<target>.metallib"`
- Release builds move the sources and line tables of a Metal library to `<target>.metallibsym` beside it, which Xcode opens to show the source of a capture, and compress its functions. An archive finds its pipelines by the hash of a function, which neither changes
- Call `target_metal_archive` before `target_metallib` so the build keeps the linked library. Extract the script’s functions from that library and pass them straight to `metal-tt`. Stripping before extraction changes their hashes, and stripping after extraction can leave the GPU compiler unable to read a specialization. Release archives omit sources during packing
- With `FROM <recipe.jq> TIMINGS <table.tsv> SOURCES <files>…`, the archive target reads cold compiler times and the declarations in those sources. Materials records the seconds and number of declared function constants per kernel in [the timing table](../libs/cpp/graphics/materials/compilation.tsv). `nx archive rasm-materials -c release` prints the selected counts by family, translation times and bytes shipped in the archive
- `nx capture rasm-simulation` runs the solver suite on a Metal 4 Mac. Each queue writes a script under `METAL_PIPELINE_SCRIPTS`. The merger resolves private labels, names plain library functions directly and shares equivalent specializations and pipelines across queues
- Commit the resulting `pipelines.mtl4-json` beside `CMakeLists.txt`. The script names functions of the library supplied to `metal-tt`, so the release machine needs neither the capture paths nor a Metal device
- Release packaging asks for `<target>_archive` to compile the script against the newly linked `.metallib` for Metal 4 GPUs. At run time the queue looks in the shipped archive, then its cache, then compiles a missing pipeline
- `LINK_OPTIONS` reaches the link alone. `LINK_LIBRARIES` names targets whose Metal libraries this one links against
- Use `docs/Swift.md` for Metal compiler flags in `.config/metal.cfg`

### [06.3]-[FUZZERS]

`add_suite` registers each `<name>_fuzzer.cpp` over the inputs in `<name>_fuzzer_seed_corpus/` beside it:
- `asan` and `xcode-asan` register fuzzers, as their `TOOLCHAIN_SANITIZERS` hold `fuzzer-no-link`
- Replay the inputs in a case of the suite for every other preset, through `testing/corpus.hxx`
- Each input runs first, then a search of 100,000 runs or 60 seconds from a fixed seed
- Crash inputs go to `.artifacts/crashes/`. Add one to the seed corpus with its fix
- `fuzz_suite(<target> <source> LIBRARIES <libraries>... [OPTIONS <flags>...])` registers a fuzzer that links other libraries or takes libFuzzer flags
- Fuzzers link `compiler-rt::fuzzer`, which adds the compiler's fuzzer headers through `-idirafter`, after clang-tidy's own resource headers

### [06.4]-[INSTALLED_PACKAGES]

`test_package` installs a package with the packages it depends on, moves the result and reads it from a project that knows nothing of this workspace:
- `find_package` finds the target, and one file per language includes every installed header
- Shared libraries export the functions their own C headers declare and no other. Headers in `linked_headers` stay out of the comparison
- `CLIENT` names a program the project builds against the package and runs. A `.c` entry point builds as both C and C++. Additional sources keep their own languages in both builds. A `.cmake` client adds targets of its own
- On macOS the client loads each library the package installs, and no image from outside the package and the system
- `FRAMEWORKS` and `NEEDED` name frameworks the client links
- `RUNTIME` names targets whose link options reach a host application, which can then supply images

## [07]-[PUBLISHING]

In a versioned project, `package.cmake` packages each interface, static or shared library publishing headers or sources in a file set.

- Each packaged target installs every set in `INTERFACE_HEADER_SETS` and `INTERFACE_SOURCE_SETS`, and the `.metallib` `target_metallib` builds for it
- Install places a built `<target>.mtl4archive` beside its `.metallib` in `share/<target>`, or beside the dynamic library in `lib` for embedded shaders
- `rasm-shading` installs the language, loop and arithmetic flags of `.config/metal.cfg` as `share/rasm-shading/metal.cfg`, for shader builds outside this tree
- Outside projects call `target_listing` after finding `rasm-parameters`, which `rasm-shading` finds too
- Component `Symbols` holds the `.metallibsym` of each shader library, embedded ones included. A full install and the `TXZ` leave it out
- Manifests install other runtime files themselves
- Each shared library installs CPS through `install(PACKAGE_INFO)` as `<target>::<target>`
- Other targets of a project share one CMake config under `<project>::`, so one project can hold both kinds on the systems that build them
- Both answer a request for any earlier patch of their minor version, and header-only packages one from any architecture
- `install(PACKAGE_INFO)` refuses generator expressions, so Swift consumers of an installed shared library name the folder of its module map
- Package suites compare Mach-O exports with the functions declared in installed C headers
- Projects with a shared library generate `interface_digest.h`, declaring `<library>_interface_digest`, and a `.digest` file beside each library
- The interface digest starts from the `.h` files the project’s shared libraries publish, components included, and follows local includes
- It takes the first 64 bits of SHA-256 over a sorted list of relative paths and content hashes
- Shared libraries take Mach-O versions from `PROJECT_VERSION`
- Every packaged member installs an SBOM through `install(SBOM)` and a stripped `TXZ` through CPack
- Version actions write `project(VERSION)` as major.minor.patch alone, and a packed member with a version is a release project
- `package.cmake` gives each project a folder of its own under the output directories a preset states, dSYMs and digests included

CMake’s File API lists binaries for dependents under `artifacts`. The separate `install` entry describes the destinations of install rules.

- .NET reads `xcode` and `xcode-asan` libraries on macOS and `release` ones elsewhere from the library's folder under the preset’s output directory. The cached `build` supplies them
- `rasm-denoising` holds the Open Image Denoise libraries it loads beside its own. On Windows arm64 a configure copies `vec0.dll` of the port into the folder `sqlite-vec` beside those of the projects
- `.config/dotnet/ClangSharp.targets` runs `digest.cmake` in script mode for the `InterfaceDigest` a C# binding compares at load
- Bindings fail their build on a built `.digest` that differs from the headers they read
- `Package.swift` C targets compile or import `libs/cpp` packages with a `module.modulemap`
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
1. Write `CMakeLists.txt` and, where a C importer reads the package, `module.modulemap` in `libs/cpp/<package path>/`
2. Add `add_subdirectory` to root `CMakeLists.txt`, in the group of the systems it builds on and after every member it links
3. Add a `.clangd` route where a new category sits outside the existing routes

Add a dependency:
1. Add a feature row to `vcpkg.json`, with an overlay port under `.config/cmake/ports/<port>/` for an artifact or fix the registry lacks
2. Name the feature in `default-features`, with a `platform` on the dependency where the port or its members build on one system
3. Find the package `CONFIG REQUIRED GLOBAL`, and list it in `package_dependencies` when a static or interface library links it
4. Add the feature to preset `unreal` when a package every system builds needs it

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
1. Write `CMakeLists.txt` in `tests/libs/cpp/<package path>/` or `tests/benchmarks/cpp/<category>/<package>/`
2. Call the function for its host (`add_suite`, `add_metal_suite`, `add_rhino_suite`, or `add_benchmark` and its variants), naming the libraries it links
3. Call `test_package` in the suite of a package with a `VERSION`
4. Add its folder to `tests/CMakeLists.txt`, under the systems it builds on
5. Use `nx test <project>` for a portable suite, `nx test-host <project>` for a hosted suite and `nx bench <project>` for a benchmark

## [09]-[TRAPS]

Cases that cost sessions time:
- Test data reads as zeros -> move `static constexpr` arrays outside `consteval` functions to namespace scope, where Clang 23 emits their values
- `nx test <project>` finds no target -> run `nx test-host <project>`, where a hosted executable moves its suite
- Task ending as `skipped` -> the preset it names leaves the member out, by a condition of root `CMakeLists.txt` other than a system
- Target or edge missing from a project -> name it in the project's list file or a function the tree defines, as the graph reads those
- Configuration on one machine alone -> read `CMakeUserPresets.json`, which Git ignores and the plugin graphs
- Configure outside the flake shell -> run inside it, where `CMAKE_SYSTEM_ENVIRONMENT_ID` and every tool path come from
- Preset `errors.uninitialized` added -> keep unset-variable checks in `package.cmake`, since ports and generated package configs fail it
- Header parsed in the wrong language -> set the source `LANGUAGE` of an Objective-C `.h`, or of an Objective-C++ `.hxx` whose target has no `.mm`
- Clang module failing on C++ -> name the header `.hxx`, as Clang collects `.h`, `.H`, `.hh` and `.hpp` below an umbrella
- Function of a static library missing from a shared one -> name its target in `target_components`, as a link alone loads what the library calls
- Toolchain flags applied twice -> keep `include_guard(GLOBAL)`, since vcpkg includes a chainloaded file twice in one scope
- Scratch variables leaking into ports -> wrap toolchain work in `block(SCOPE_FOR VARIABLES PROPAGATE <result>)` after `cmake_policy(VERSION)`
- Every port rebuilding after an unrelated config edit -> hash only the files a triplet reads, never a whole shared config
- Ports built for the wrong architecture or macOS -> keep the triplet's system, processor, and deployment target passthrough
- Instrumented and plain ports sharing one install -> give the sanitizer preset its own triplet and installed folder
- `clang-tidy` parsing the SDK's libc++ -> use the lint tree’s `compile_commands.json` and the compiler named in each command
- Custom check missing from the editor -> run `nx check <project>`, since clangd loads no custom check
- Missing editor command -> list the header in the owning target’s file set. For a standalone file use the flags of its actual consumer
- Editor misses every header, `interface_digest.h`, a `.metallib` or generated cases -> run `dev-setup clangd`, which prepares the lint tree
- New `add_custom_command` whose output a source includes -> mark it `CODEGEN` and `DEPENDS_EXPLICIT_ONLY`, so configuring a lint preset writes it and compiles no library the target links
- Metal source errors -> use metal-analyzer for shader bodies and clangd for the C2y layout headers beside them
- `unreal` absent from `cmake --list-presets` -> set `UNREAL_ENGINE_ROOT`, which `@rasm/nx-unreal` sets for its runs
- Moved native outputs -> update `NativeOutputRoot` in `Directory.Build.props`
