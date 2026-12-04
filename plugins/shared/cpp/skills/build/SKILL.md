---
name: build
description: "Use when configuring, building, packaging, or checking C, C++, or Objective-C++ under CMake, covering workspace layout, presets, toolchain files, vcpkg manifests and triplets, package export, clang-tidy, clang-format, clangd, sanitizer builds, and diagnosis of configure, link, and stale-tree failures"
---

# [BUILD]

CMake, vcpkg, and clang-tidy accept settings they never apply: a cache entry an earlier configure wrote, a toolchain flag edited after packages were built, a check option set on an alias. Evidence comes from what a tree holds (`CMakeCache.txt`, `compile_commands.json`, File API replies, built binaries), never from the file stating a setting.

[REFERENCES]:
- [01]-[PACKAGES](references/packages.md): Manifests, triplets, and caches of vcpkg, and package export
- [02]-[CHECKS](references/checks.md): Warnings, clang-tidy, clang-format, clangd, and findings as build errors

Use `cpp:debugging` for a sanitizer report or a defect at run time, `cpp:interoperability` for C interfaces and their bindings.

## [01]-[WORKSPACE]

One root configures every member in one tree, and each member declares its own `project()`:

```cmake
cmake_minimum_required(VERSION 4.5)

project(<workspace> LANGUAGES CXX)

set(CMAKE_COMPILE_WARNING_AS_ERROR ON)
set(CMAKE_LINK_WARNING_AS_ERROR ON)
set(CMAKE_CXX_STANDARD_REQUIRED ON)
set(CMAKE_CXX_EXTENSIONS OFF)
set(CMAKE_LINK_LIBRARIES_ONLY_TARGETS ON)
set(CMAKE_PROJECT_INCLUDE "${CMAKE_CURRENT_SOURCE_DIR}/cmake/member.cmake")

enable_testing()

file(GLOB members CONFIGURE_DEPENDS RELATIVE "${CMAKE_CURRENT_SOURCE_DIR}" "libs/*/CMakeLists.txt" "tests/*/CMakeLists.txt")
list(TRANSFORM members REPLACE "/CMakeLists.txt$" "")
foreach(member IN LISTS members)
    add_subdirectory("${member}")
endforeach()
```

Each setting has one layer, and a setting restated in another layer splits from it once either changes:

| [INDEX] | [LAYER]                 | [OWNS]                                                                      |
| :-----: | :---------------------- | :-------------------------------------------------------------------------- |
|  [01]   | Preset                  | Generator, tree folder, build type, language standard, toolchain, features  |
|  [02]   | Toolchain file          | Compilers, standard library, and flags every target and every package takes |
|  [03]   | Triplet                 | Architecture, linkage, and toolchain of packages vcpkg builds               |
|  [04]   | Root `CMakeLists.txt`   | Defaults every member reads, member list                                    |
|  [05]   | `CMAKE_PROJECT_INCLUDE` | Warnings, export, and metadata every member's `project()` would repeat      |
|  [06]   | Member `CMakeLists.txt` | Targets, sources, file sets, and links                                      |

- `CMAKE_PROJECT_INCLUDE` runs after each `project()` call, and `cmake_language(DEFER CALL <function>)` inside it runs once the member's file ends, when `get_directory_property(<var> BUILDSYSTEM_TARGETS)` lists its targets
- Members gate on a package feature before `project()` (`if(NOT <feature> IN_LIST VCPKG_MANIFEST_FEATURES)`, then `return()`), as `CMAKE_DISABLE_FIND_PACKAGE_<Package>` skips only a `find_package` without `REQUIRED`
- `CMAKE_LINK_LIBRARIES_ONLY_TARGETS` refuses `$<LINK_LIBRARY:FRAMEWORK,<name>>` as a link to no target and accepts the flag `-framework <name>`, which `install(SBOM)` writes as an invalid package URL
- CMake drops a repeated option from one command line, so `compile_commands.json` prints a flag once however many places state it, and `SHELL:<flag> <value>` keeps a group whole
- C++20 and later scan every source for modules and build `import std` for each target through `clang-scan-deps`, so a workspace with no named module sets `CMAKE_CXX_SCAN_FOR_MODULES` OFF
- `file(GLOB ... CONFIGURE_DEPENDS)` fails under `cmake -P`, so a file both included and run as a script passes `CONFIGURE_DEPENDS` only where `CMAKE_SCRIPT_MODE_FILE` is unset

### [01.1]-[FILE_SETS]

Headers a member exports are a `HEADERS` file set, which installs them and gives each consumer the base folder as an include path:

```cmake
add_library(<member> SHARED src/<member>.cpp)
target_sources(<member> PUBLIC FILE_SET HEADERS BASE_DIRS include FILES include/<member>/<member>.h)
install(TARGETS <member> EXPORT <member> FILE_SET HEADERS)
```

- `$<TARGET_PROPERTY:<member>,HEADER_SET>` lists the headers for a generator command, with `COMMAND_EXPAND_LISTS` splitting the list into arguments
- `VERIFY_INTERFACE_HEADER_SETS` compiles a generated source per header, so a check reading main files alone skips each header there
- Headers of a `SOURCES` file set compiled with `-xc++-header -Xclang -emit-obj` (`-xc-header` for C) are main files of their own compile command, which clang-tidy and clangd read

### [01.2]-[OTHER_BUILD_SYSTEMS]

Other build systems read a tree through the File API, never through `CMakeCache.txt` or `build.ninja`:
- Empty files named `codemodel-v2`, `cache-v2`, `toolchains-v1`, or `cmakeFiles-v1` in `<tree>/.cmake/api/v1/query/client-<client>/` request each reply kind
- `cmake -C <script>` runs a script before CMake reads the project, where a client writes its query files for a preset it does not own
- Replies sit in `<tree>/.cmake/api/v1/reply/`, the newest `index-*.json` naming each reply file
- Package consumers read a `.cps` or `<package>-config.cmake` file an install writes, as `references/packages.md` states

## [02]-[PRESETS]

Hidden bases hold each family's facts, and visible presets combine them:

```json
{
    "version": 10,
    "configurePresets": [
        {
            "name": "tree",
            "hidden": true,
            "generator": "Ninja",
            "binaryDir": "${sourceDir}/build/${presetName}",
            "toolchainFile": "$env{VCPKG_ROOT}/scripts/buildsystems/vcpkg.cmake",
            "cacheVariables": { "CMAKE_CXX_STANDARD": "26", "CMAKE_CXX_SCAN_FOR_MODULES": false, "CMAKE_EXPORT_COMPILE_COMMANDS": true }
        },
        {
            "name": "llvm",
            "hidden": true,
            "inherits": "tree",
            "cacheVariables": { "VCPKG_TARGET_TRIPLET": "<triplet>", "VCPKG_CHAINLOAD_TOOLCHAIN_FILE": "${sourceDir}/cmake/llvm.cmake" }
        },
        {
            "name": "tidy",
            "hidden": true,
            "environment": { "CLANG_TIDY": "clang-tidy;--experimental-custom-checks;--config-file=${sourceDir}/.clang-tidy;--checks=custom-*" },
            "cacheVariables": { "CMAKE_CXX_CLANG_TIDY": "$env{CLANG_TIDY}", "CMAKE_DISABLE_PRECOMPILE_HEADERS": true }
        },
        { "name": "debug", "inherits": "llvm", "cacheVariables": { "CMAKE_BUILD_TYPE": "Debug" } },
        { "name": "lint", "inherits": ["llvm", "tidy"], "cacheVariables": { "CMAKE_BUILD_TYPE": "Debug" } }
    ],
    "buildPresets": [{ "name": "lint", "configurePreset": "lint", "nativeToolOptions": ["-k", "0"] }],
    "testPresets": [{ "name": "debug", "configurePreset": "debug", "output": { "outputOnFailure": true }, "execution": { "noTestsAction": "error" } }]
}
```

- `inherits` lists bases, and the first base setting a field wins it
- `cacheVariables` reach a tree at `cmake --preset` alone: `cmake --build` reconfigures after an edit to a `CMakeLists.txt`, an included file, or a toolchain file, never after a preset edit
- `$env{<name>}` reads a preset's `environment` before the process, `$penv{<name>}` reads the process alone and appends to a caller's value (`"<NAME>_OPTIONS": "<options>:$penv{<NAME>_OPTIONS}"`)
- `${presetName}` in `binaryDir` gives each preset its own tree, and presets sharing a triplet share one package install through one `VCPKG_INSTALLED_DIR`
- `condition` keeps a preset off a host it fails (`${hostSystemName}`), and `cmake --workflow <preset>` runs one configure, build, test, and package sequence
- `nativeToolOptions: ["-k", "0"]` keeps Ninja compiling past a failed command, so one run reports every finding
- `errors.uninitialized` reports reads inside the configuration files of packages as errors of the project
- Values computed from the compiler, per-target settings, and flags a package build also takes belong to a toolchain file, which a preset names

## [03]-[TOOLCHAINS]

Toolchain files run again at each `project()`, `enable_language()`, and try-compile, so they set the `_INIT` variables that seed a new tree's cache:

```cmake
include_guard(GLOBAL)
cmake_policy(VERSION 4.5)

find_program(CMAKE_CXX_COMPILER clang++ REQUIRED)
block(SCOPE_FOR VARIABLES)
    execute_process(COMMAND "${CMAKE_CXX_COMPILER}" -print-prog-name=clang OUTPUT_VARIABLE clang OUTPUT_STRIP_TRAILING_WHITESPACE COMMAND_ERROR_IS_FATAL ANY)
    find_program(CMAKE_C_COMPILER "${clang}" REQUIRED)
endblock()

foreach(language IN ITEMS C CXX)
    string(APPEND CMAKE_${language}_FLAGS_INIT " -fstack-protector-strong -ffile-prefix-map=${CMAKE_SOURCE_DIR}=.")
    string(APPEND CMAKE_${language}_FLAGS_DEBUG_INIT " -ftrivial-auto-var-init=pattern")
endforeach()
string(APPEND CMAKE_CXX_FLAGS_DEBUG_INIT " -D_LIBCPP_HARDENING_MODE=_LIBCPP_HARDENING_MODE_DEBUG")
string(APPEND CMAKE_CXX_FLAGS_RELEASE_INIT " -D_LIBCPP_HARDENING_MODE=_LIBCPP_HARDENING_MODE_EXTENSIVE")
```

- `_INIT` values seed the cache at a tree's first configure, and an edited toolchain reaches an existing tree through `cmake --fresh --preset <name>`
- `vcpkg.cmake` sets an old policy version before it includes the chained toolchain, so that file opens with `cmake_policy(VERSION <version>)`
- Cache entries an earlier configure wrote outlive the setting that wrote them, so a toolchain tests `if(NOT <variable>)` where an empty entry stands for unset
- `CMAKE_OSX_DEPLOYMENT_TARGET` set before the first `project()` decides `minos`, and a tree caching it empty links for the host's release (`vtool -show-build <binary>`)
- Paths come from the compiler (`-print-resource-dir`, `-print-file-name=<archive>`, `-print-prog-name=<tool>`), so a moved toolchain stays valid
- CMake finds `clang-scan-deps`, `llvm-ar`, and `llvm-ranlib` beside the compiler's resolved path, then on `PATH`, so a compiler behind a wrapper script takes each from its toolchain
- `-ffile-prefix-map=<source>=. -ffile-compilation-dir=.` writes relative paths into objects and debug info, and objects from separate checkouts then match

### [03.1]-[STANDARD_LIBRARY]

LLVM's clang on macOS builds against its own libc++ and links Apple's linker and SDK:
- `--ld-path=<path>` from `xcrun --find ld` in each `CMAKE_<KIND>_LINKER_FLAGS_INIT` selects Apple's linker
- `-stdlib++-isystem <resource-dir>/../../../include/c++/v1` puts LLVM's libc++ headers ahead of the SDK's
- `CMAKE_CXX_STANDARD_LIBRARIES_INIT` of `-nostdlib++ -Wl,-load_hidden,<libc++.a> -lc++abi` links libc++ hidden into each binary, so a library loaded into a host keeps its libc++ apart from the host's
- Export lists (`-Wl,-exported_symbol,<pattern>`) under hidden visibility keep each shared library's copy of a static package apart in one process
- `_LIBCPP_ODR_SIGNATURE` encodes hardening mode and assertion semantic and omits sanitizers, so instrumented and plain copies of a function merge at link

### [03.2]-[HARDENING]

Hardening flags sit in the toolchain's `_INIT` variable of the build type they serve, so packages built through a triplet chaining that toolchain take them too:
- `_LIBCPP_HARDENING_MODE` applies to each unit compiled with it, so a package built without it keeps every inlined library call unchecked
- `_LIBCPP_HARDENING_MODE_DEBUG` serves debug and test builds, `_FAST` and `_EXTENSIVE` release builds, as libc++ states no cost bound for the debug mode
- `-ftrivial-auto-var-init=pattern` fills uninitialized locals with a pattern a debugger recognizes, and `=zero` gives release builds a defined value
- SDK headers of macOS define `_FORTIFY_SOURCE` as 2 in every build, so a toolchain states a level for other hosts alone
- Objective-C++ reads `CMAKE_OBJCXX_FLAGS_INIT` and `OBJCXXFLAGS` alone, so a toolchain copies each C++ `_INIT` value to its Objective-C++ name

### [03.3]-[SANITIZERS]

Sanitizer flags sit in the toolchain's `_INIT` variables, so packages vcpkg builds through a triplet chaining that toolchain take them too:
- `-fsanitize=<list> -fno-sanitize-recover=all -fno-omit-frame-pointer` reach `CMAKE_<LANG>_FLAGS_INIT`, and a sanitized build takes its debug flags for every build type
- Fuzz builds compile every unit with `-fsanitize=fuzzer-no-link` and link `-fsanitize=fuzzer` into the harness alone
- Harnesses outside a fuzz build compile as an object library, so linters still read them
- Test presets set `ASAN_OPTIONS`, `UBSAN_OPTIONS`, and `TSAN_OPTIONS` with `$penv{}` appended, where `ctest --preset` passes them to each test

## [04]-[STEPS]

Start a workspace:
1. Write the root, one member, a hidden base per family, and a visible preset per build
2. Run `cmake --preset <name>`, then `jq -r '.[] | select(.file | endswith("<source>")) | .command' <tree>/compile_commands.json` for each flag a layer states
3. Run `ctest --preset <name>`, which fails on a tree holding no test under `noTestsAction: error`

Add a member:
1. Write `<member>/CMakeLists.txt` with its feature gate, `project(<member> VERSION <version>)`, targets, and file sets
2. Run `cmake --preset <name>` for each preset holding it, as a member a preset's features exclude configures to nothing

Add a dependency:
1. Add the port to one feature of `vcpkg.json` and that feature to the `VCPKG_MANIFEST_FEATURES` of each preset needing it
2. Call `find_package(<Package> CONFIG REQUIRED)` inside the member its feature gates, linking the namespaced target the port's usage file names
3. Run `cmake --preset <name>`, and read `<tree>/vcpkg-manifest-install.log` where the install fails

Raise a compiler:
1. Change the compiler, then run `cmake --fresh --preset <name>` for each preset, as a tree keeps its cached compiler and flags
2. Expect vcpkg to rebuild each package of a triplet whose compiler changed, as its hash holds the compiler
3. Read the new warnings and checks (`clang-tidy --list-checks --checks='*'`) before turning them on

Diagnose a configure:
1. Read `<tree>/CMakeFiles/CMakeConfigureLog.yaml`, which records each try-compile and its output
2. Run `cmake --preset <name> --trace-expand --trace-source=<file>` for one file's commands, `--debug-find-pkg=<Package>` for each path `find_package` tried

Diagnose a link:
1. Run `cmake --build --preset <name> --verbose` and read the link line, its order of libraries and frameworks
2. Read `dyld_info -imports <binary>`, `nm -gU <library>`, and `vtool -show-build <binary>` on macOS, `readelf -d` and `nm -D` on Linux

Diagnose a stale build:
1. Run `ninja -C <tree> -d explain <target>`, which prints why each edge is dirty
2. Compare `CMakeCache.txt` entries with what each preset and toolchain states, and run `cmake --fresh --preset <name>` where they differ
3. Read installed package binaries, never a package build folder, which keeps a build an earlier triplet wrote
