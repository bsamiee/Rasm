# [PACKAGES]

vcpkg in manifest mode installs each package of `vcpkg.json` during a tree's configure, built by the toolchain its triplet chains.

## [01]-[MANIFEST]

Features hold the optional dependencies, and each preset selects its features:

```json
{
    "$schema": "https://raw.githubusercontent.com/microsoft/vcpkg-tool/main/docs/vcpkg.schema.json",
    "vcpkg-configuration": { "overlay-triplets": ["cmake/triplets"], "overlay-ports": ["cmake/ports"] },
    "builtin-baseline": "<vcpkg commit>",
    "features": {
        "<feature>": { "description": "<what members gain>", "dependencies": ["<port>"] }
    }
}
```

- `vcpkg x-update-baseline --add-initial-baseline` writes `builtin-baseline`, and `vcpkg x-update-baseline` moves it to the newest registry commit
- Share `VCPKG_INSTALLED_DIR` only across presets with identical triplets, features, and ABI inputs
- Ports build under `VCPKG_ROOT` by default, so each preset sets its own `--x-buildtrees-root` and `--x-packages-root` in `VCPKG_INSTALL_OPTIONS`

## [02]-[TRIPLETS]

Overlay triplets chain the members' toolchain. Example for a native arm64 macOS build:

```cmake
set(VCPKG_TARGET_ARCHITECTURE arm64)
set(VCPKG_CRT_LINKAGE dynamic)
set(VCPKG_LIBRARY_LINKAGE static)
set(VCPKG_BUILD_TYPE release)
set(VCPKG_CMAKE_SYSTEM_NAME Darwin)
set(VCPKG_CMAKE_CONFIGURE_OPTIONS -DCMAKE_SYSTEM_PROCESSOR=arm64 -DCMAKE_CROSSCOMPILING=OFF)
set(VCPKG_CHAINLOAD_TOOLCHAIN_FILE "${CMAKE_CURRENT_LIST_DIR}/../llvm.cmake")
set(VCPKG_HASH_ADDITIONAL_FILES "${CMAKE_CURRENT_LIST_DIR}/../<included>.cmake")
set(VCPKG_ENV_PASSTHROUGH MACOSX_DEPLOYMENT_TARGET SDKROOT)
set(VCPKG_ENV_PASSTHROUGH_UNTRACKED PATH)
```

- Package hashes hold the chained toolchain's text and leave out each file it includes, which `VCPKG_HASH_ADDITIONAL_FILES` adds
- Custom toolchains supply target system and processor settings, and native builds set `CMAKE_CROSSCOMPILING` off
- `VCPKG_BUILD_TYPE release` builds no debug variant, and a debug member links the release package
- `VCPKG_ENV_PASSTHROUGH_UNTRACKED` passes a variable into port builds without hashing it, where `VCPKG_ENV_PASSTHROUGH` hashes its value
- Native builds can set `VCPKG_HOST_TRIPLET` to the target triplet, whereas cross-builds require a triplet for runnable host tools

## [03]-[CACHES]

Archive names are package hashes, and each variable decides one kind of reuse:

| [INDEX] | [VARIABLE]                   | [HOLDS]                                                                 |
| :-----: | :--------------------------- | :---------------------------------------------------------------------- |
|  [01]   | `VCPKG_DEFAULT_BINARY_CACHE` | Archive folder of the default store, which must exist before vcpkg runs |
|  [02]   | `VCPKG_DOWNLOADS`            | Source archives and tools, `VCPKG_ROOT/downloads` by default            |
|  [03]   | `X_VCPKG_REGISTRIES_CACHE`   | Registry clones, which must exist as a folder before vcpkg runs         |

Reuse CI archive caches across compatible builds, as vcpkg looks up each binary by its package ABI hash.

## [04]-[EXPORT]

Members export a Common Package Specification file with `install(PACKAGE_INFO)` and a bill of materials with `install(SBOM)`, from the export set of their targets:

```cmake
set(${PROJECT_NAME}_SPDX_LICENSE "${CMAKE_PROJECT_SPDX_LICENSE}")
set(${PROJECT_NAME}_HOMEPAGE_URL "${CMAKE_PROJECT_HOMEPAGE_URL}")
target_compile_features(<member> INTERFACE c_std_23)
install(TARGETS <member> EXPORT <member> FILE_SET HEADERS)
install(PACKAGE_INFO <member> EXPORT <member>)
install(SBOM <member> EXPORTS <member>)
```

- Members inherit no license or homepage from the root `project()`, so `CMAKE_PROJECT_INCLUDE` copies both into the member's variables
- `find_package(<member> CONFIG)` searches the prefix in `CMAKE_PREFIX_PATH` and prefers CPS files over CMake scripts in most cases
- `INTERFACE_COMPILE_FEATURES` of `c_std_<standard>` exports as `compile_features` and raises each C consumer to that standard
- CPS export refuses links to dependencies without a namespace and to imported targets no package declares, static libraries' `PRIVATE` links included
- `$<BUILD_LOCAL_INTERFACE:...>` excludes build-only dependencies from exported links; retain links a static library consumer needs

Consumer tests install exports and configure a separate consumer using `find_package`, then build and run against the prefix:

```bash
cmake --install <tree> --prefix <prefix>
ctest --build-and-test <consumer> <consumer-tree> --build-generator Ninja --build-options -DCMAKE_TOOLCHAIN_FILE=<toolchain> -DCMAKE_PREFIX_PATH=<prefix> --test-command <consumer-tree>/<consumer>
```
