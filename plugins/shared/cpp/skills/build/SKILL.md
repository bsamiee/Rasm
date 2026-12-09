---
name: build
description: "Use when configuring, building, packaging, or checking C, C++, or Objective-C++ under CMake, covering workspace layout, presets, toolchain files, vcpkg manifests and triplets, package export, clang-tidy, clang-format, clangd, sanitizer builds, and diagnosis of configure, link, and stale-tree failures"
---

# [BUILD]

Covers CMake workspaces of C, C++, and Objective-C++ and the vcpkg packages they build.

[REFERENCES]:
- [01]-[PACKAGES](references/packages.md): Manifests, triplets, and caches of vcpkg, and package export
- [02]-[CHECKS](references/checks.md): Warnings, clang-tidy, clang-format, clangd, and findings as build errors

Use `cpp:debugging` for a sanitizer report or a defect at run time, `cpp:interoperability` for C interfaces, their bindings, and symbols a shared library exports.

## [01]-[WORKSPACE]

One root configures every member in one tree, and each member declares its own `project()`:

```cmake
cmake_minimum_required(VERSION 4.5)

project(<workspace> LANGUAGES C CXX SPDX_LICENSE <license> HOMEPAGE_URL <url>)

set(CMAKE_COMPILE_WARNING_AS_ERROR ON)
set(CMAKE_LINK_WARNING_AS_ERROR ON)
set(CMAKE_C_STANDARD_REQUIRED ON)
set(CMAKE_C_EXTENSIONS OFF)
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

- `CMAKE_PROJECT_INCLUDE` runs after each `project()`, and `cmake_language(DEFER CALL <function>)` in it runs once the member declared its targets
- Members gate on a feature before `project()`, as `CMAKE_DISABLE_FIND_PACKAGE_<Package>` skips only a `find_package` without `REQUIRED`
- Members holding a header-only target every tree reads declare it after `project()`, then gate the rest and enable its languages
- `CMAKE_LINK_LIBRARIES_ONLY_TARGETS` refuses a framework name and `$<LINK_LIBRARY:FRAMEWORK,<name>>`, and accepts a path
- Members link the path `find_library(<variable> <Framework> NO_CACHE REQUIRED)` returns, which CMake passes as `-F` and `-framework`
- CMake drops repeated options, so `-Xclang <a> -Xclang <b>` reaches clang as `-Xclang <a> <b>`, and each pair takes `SHELL:-Xclang <a>`
- C++20 and later targets scan each source and build `std` per flag set, so workspaces without named modules set `CMAKE_CXX_SCAN_FOR_MODULES` OFF

### [01.1]-[FILE_SETS]

Members export headers as a `HEADERS` file set, which installs them and gives each consumer the base folder as an include path:

```cmake
if(NOT <feature> IN_LIST VCPKG_MANIFEST_FEATURES)
    return()
endif()

project(<member> VERSION <version> LANGUAGES CXX)

add_library(<member> SHARED src/<member>.cpp)
target_sources(<member> PUBLIC FILE_SET HEADERS BASE_DIRS include FILES include/<member>/<member>.h)
install(TARGETS <member> EXPORT <member> FILE_SET HEADERS)
```

- `$<TARGET_PROPERTY:<member>,HEADER_SET>` lists the headers for a generator command, with `COMMAND_EXPAND_LISTS` splitting the list into arguments
- `VERIFY_INTERFACE_HEADER_SETS` compiles a generated source per header, so a check reading main files alone skips each header there
- Headers in a `SOURCES` file set, compiled with `-xc++-header -Xclang -emit-obj` (`-xc-header` for C), are main files clang-tidy and clangd read
- Interface libraries compile no source, so a lint tree adds an object library linking each one and holding its `HEADERS` set as a `SOURCES` set

### [01.2]-[FILE_API]

Other build systems and tools read a tree through the File API, never through `CMakeCache.txt` or `build.ninja`:
- Empty files `codemodel-v2`, `cache-v2`, `toolchains-v1`, or `cmakeFiles-v1` in `<tree>/.cmake/api/v1/query/client-<client>/` request each reply
- Query files in `api/v1/query/` of `CMAKE_CONFIG_DIR` (`~/Library/Application Support/CMake` on macOS) apply to every tree a user configures
- Replies sit in `<tree>/.cmake/api/v1/reply/`, the newest `index-*.json` naming each reply file

## [02]-[PRESETS]

Hidden bases hold each family's facts, and visible presets combine them:

```json
{
    "version": 13,
    "configurePresets": [
        {
            "name": "tree",
            "hidden": true,
            "generator": "Ninja",
            "binaryDir": "${sourceDir}/build/${presetName}",
            "toolchainFile": "$env{VCPKG_ROOT}/scripts/buildsystems/vcpkg.cmake",
            "errors": { "author": true, "unusedCli": true },
            "cacheVariables": {
                "CMAKE_C_STANDARD": "23",
                "CMAKE_CXX_STANDARD": "26",
                "CMAKE_CXX_SCAN_FOR_MODULES": false,
                "CMAKE_EXPORT_COMPILE_COMMANDS": true
            }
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
            "cacheVariables": {
                "CMAKE_C_CLANG_TIDY": "$env{CLANG_TIDY}",
                "CMAKE_CXX_CLANG_TIDY": "$env{CLANG_TIDY}",
                "CMAKE_DISABLE_PRECOMPILE_HEADERS": true
            }
        },
        {
            "name": "asan",
            "inherits": "tree",
            "cacheVariables": {
                "CMAKE_BUILD_TYPE": "Debug",
                "VCPKG_TARGET_TRIPLET": "<asan-triplet>",
                "VCPKG_CHAINLOAD_TOOLCHAIN_FILE": "${sourceDir}/cmake/asan.cmake"
            }
        },
        { "name": "debug", "inherits": "llvm", "cacheVariables": { "CMAKE_BUILD_TYPE": "Debug" } },
        { "name": "lint", "inherits": ["llvm", "tidy"], "cacheVariables": { "CMAKE_BUILD_TYPE": "Debug" } }
    ],
    "buildPresets": [{ "name": "lint", "configurePreset": "lint", "nativeToolOptions": ["-k", "0"] }],
    "testPresets": [
        { "name": "debug", "configurePreset": "debug", "output": { "outputOnFailure": true }, "execution": { "noTestsAction": "error" } },
        { "name": "asan", "inherits": "debug", "configurePreset": "asan", "environment": { "ASAN_OPTIONS": "<options>:$penv{ASAN_OPTIONS}" } }
    ]
}
```

- `inherits` lists bases, and the first base setting a field wins it
- `cmake --build` reconfigures after edits to CMake files and toolchains, never presets, which reach a tree through `cmake --preset` alone
- `$env{<name>}` reads `environment` before the process, and `$penv{<name>}` reads the process alone, so `$penv{<NAME>}` extends a caller's value
- `errors.uninitialized` reports reads inside the configuration files of packages as errors of the project
- `errors.author` fails a configure at each folder-wide command (`add_compile_options`), as `nonTargetDirective` sits inside the author category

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
set(CMAKE_OBJCXX_COMPILER "${CMAKE_CXX_COMPILER}")

foreach(language IN ITEMS C CXX OBJCXX)
    string(APPEND CMAKE_${language}_FLAGS_INIT " -fstack-protector-strong -ffile-prefix-map=${CMAKE_SOURCE_DIR}=.")
    string(APPEND CMAKE_${language}_FLAGS_DEBUG_INIT " -ftrivial-auto-var-init=pattern")
    string(APPEND CMAKE_${language}_FLAGS_RELEASE_INIT " -ftrivial-auto-var-init=zero")
endforeach()
foreach(language IN ITEMS CXX OBJCXX)
    string(APPEND CMAKE_${language}_FLAGS_DEBUG_INIT " -D_LIBCPP_HARDENING_MODE=_LIBCPP_HARDENING_MODE_DEBUG")
    string(APPEND CMAKE_${language}_FLAGS_RELEASE_INIT " -D_LIBCPP_HARDENING_MODE=_LIBCPP_HARDENING_MODE_EXTENSIVE")
endforeach()
```

- `_INIT` values seed the cache at a tree's first configure, and an edited toolchain reaches an existing tree through `cmake --fresh --preset <name>`
- `vcpkg.cmake` runs a chained toolchain under policy version 3.16, so that file opens with `cmake_policy(VERSION <version>)`
- `-print-prog-name` prints the name it searched for, with no `.exe` on Windows, so `find_program` turns each printed name into a file
- CMake finds `clang-scan-deps` beside the compiler or on the PATH, so module builds behind a wrapper script set it from `-print-prog-name`
- CMake on Apple takes `ar` and `strip` from the compiler's folder or the PATH, and never `llvm-ar` or `llvm-strip`
- LLVM installs holding ports of Apple's tools (conda's `ar`, `ld`, `strip`) hand CMake those tools when the compiler is named from that folder
- Objective-C++ reads `CMAKE_OBJCXX_*_INIT` and never the C++ values, so each loop names `OBJCXX`
- CMake reads `SDKROOT` into `CMAKE_OSX_SYSROOT` and `MACOSX_DEPLOYMENT_TARGET` into `CMAKE_OSX_DEPLOYMENT_TARGET`, and vcpkg ports inherit both
- Trees without them pass Apple clang no `-isysroot` (`-Wpoison-system-directories`) and build for the host's macOS (`minos` of `vtool -show-build`)
- `CMAKE_SYSTEM_ENVIRONMENT_ID` holding both values refreshes a tree after either changes, as a cache keeps the value of its first configure
- `-ffile-prefix-map=<source>=.` writes relative paths into `__FILE__` and debug info, so checkouts holding their trees build identical objects

### [03.1]-[STANDARD_LIBRARY]

LLVM's clang on macOS links with the `ld64` and `@rpath/libc++.1.dylib` of its own install, and the toolchain replaces both:

```cmake
execute_process(COMMAND xcrun --find ld OUTPUT_VARIABLE linker OUTPUT_STRIP_TRAILING_WHITESPACE COMMAND_ERROR_IS_FATAL ANY)
execute_process(COMMAND "${CMAKE_CXX_COMPILER}" -print-file-name=libc++.a OUTPUT_VARIABLE libcxx OUTPUT_STRIP_TRAILING_WHITESPACE COMMAND_ERROR_IS_FATAL ANY)
foreach(kind IN ITEMS EXE SHARED MODULE)
    string(APPEND CMAKE_${kind}_LINKER_FLAGS_INIT " --ld-path=${linker}")
endforeach()
foreach(language IN ITEMS CXX OBJCXX)
    set(CMAKE_${language}_STANDARD_LIBRARIES_INIT "-nostdlib++ -Wl,-load_hidden,${libcxx} -lc++abi")
endforeach()
```

- `--ld-path` selects Apple's linker over the older `ld64` the LLVM install holds
- `-load_hidden` embeds libc++ hidden, so binaries need no compiler install at run time and a library in a host keeps its own libc++
- `-lc++abi` resolves to the system's libc++abi, which every binary of the process shares

### [03.2]-[HARDENING]

Hardening flags sit in the toolchain's `_INIT` variable of the build type they serve, so packages built through a triplet chaining that toolchain take them too:
- `_LIBCPP_HARDENING_MODE` checks only units compiled with it, so a package built without it keeps every inlined library call unchecked
- `_LIBCPP_HARDENING_MODE_DEBUG` serves debug and test builds, `_FAST` and `_EXTENSIVE` release builds, as libc++ states no cost bound for debug
- SDK headers of macOS define `_FORTIFY_SOURCE` as 2 in every build, so a toolchain states a level for other hosts alone

### [03.3]-[SANITIZERS]

Sanitizer toolchains include the base toolchain, and their own triplet and preset chain them, so packages take the same instrumentation:

```cmake
include_guard(GLOBAL)
include("${CMAKE_CURRENT_LIST_DIR}/llvm.cmake")

foreach(language IN ITEMS C CXX OBJCXX)
    string(APPEND CMAKE_${language}_FLAGS_INIT " -fsanitize=address,undefined -fno-sanitize-recover=all -fno-omit-frame-pointer")
    set(CMAKE_${language}_FLAGS_RELEASE_INIT "${CMAKE_${language}_FLAGS_DEBUG_INIT}")
endforeach()
```

- `CMAKE_<LANG>_FLAGS_INIT` reaches compile and link lines, and copying `_DEBUG_INIT` into `_RELEASE_INIT` gives release packages the debug checks
- `_LIBCPP_ODR_SIGNATURE` tags inline functions by hardening, assertion semantic, and exceptions, never by sanitizer, so a link can keep a plain copy
- Fuzz builds compile every unit with `-fsanitize=fuzzer-no-link` and link `-fsanitize=fuzzer` into each harness alone
- Harnesses outside a fuzz build compile as an object library, so checks still read them

## [04]-[STEPS]

Trees hold what a build applies (`CMakeCache.txt`, `compile_commands.json`, File API replies, built binaries), and each step reads them over the file stating a setting.

Start a workspace:
1. Write the root, one member, a hidden base per family, and a visible preset per build
2. Run `cmake --preset <name>` and find each flag in `jq -r '.[] | select(.file | endswith("<source>")).command' <tree>/compile_commands.json`
3. Run `ctest --preset <name>`, which fails on a tree holding no test under `noTestsAction: error`

Add a member:
1. Write `<member>/CMakeLists.txt` with its feature gate, `project(<member> VERSION <version>)`, targets, and file sets
2. Run `cmake --preset <name>` for each preset holding it, as a member a preset's features exclude configures to nothing

Add a dependency:
1. Add the port to one feature of `vcpkg.json` and that feature to the `VCPKG_MANIFEST_FEATURES` of each preset needing it
2. Run `cmake --preset <name>`, and read `<tree>/vcpkg-manifest-install.log` where the install fails
3. Read `<installed>/<triplet>/share/<port>/usage` for the package and target names, then call `find_package(<Package> CONFIG REQUIRED)` in the member

Add a check:
1. Name it in `Checks` of `.clang-tidy`, and run `clang-tidy --verify-config`, which reports each glob matching no check
2. Run `cmake --build --preset lint`, which compiles past each failure and reports every finding

Raise a compiler:
1. Change the compiler, then run `cmake --fresh --preset <name>` for each preset, as a tree keeps its cached compiler and flags
2. Set `CMAKE_SYSTEM_ENVIRONMENT_ID` to the compiler version and `CMAKE_SYSTEM_ENVIRONMENT_ACTION` to `REFRESH` where CI restores a cached tree
3. Expect vcpkg to rebuild each package of a triplet whose compiler changed, as its hash holds the compiler
4. Diff `diagtool tree` output of both compilers for warnings `-Weverything` adds, and `clang-tidy --list-checks --checks='*'` for new checks

Diagnose a configure:
1. Read `<tree>/CMakeFiles/CMakeConfigureLog.yaml`, which records each try-compile and its output
2. Run `cmake --preset <name> --trace-expand --trace-source=<file>` for one file's commands, `--debug-find-pkg=<Package>` for its search paths

Diagnose a link:
1. Run `cmake --build --preset <name> --verbose` and read the link line, its order of libraries and frameworks
2. Read `dyld_info -imports <binary>`, `nm -gU <library>`, and `vtool -show-build <binary>` on macOS, `readelf -d` and `nm -D` on Linux

Diagnose a stale build:
1. Run `ninja -C <tree> -d explain <target>`, which prints why each edge is dirty
2. Compare `CMakeCache.txt` entries with what each preset and toolchain states, and run `cmake --fresh --preset <name>` where they differ
3. Read installed package binaries (`vtool -show-build`, `lipo -info`, `otool -L`), never build folders, which keep an earlier triplet's output
