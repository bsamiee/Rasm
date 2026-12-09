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
- `VCPKG_INSTALLED_DIR` shared by presets of one triplet installs each package once for all of them
- Ports build under `VCPKG_ROOT` by default, so each preset sets its own `--x-buildtrees-root` and `--x-packages-root` in `VCPKG_INSTALL_OPTIONS`

## [02]-[TRIPLETS]

Overlay triplets chain the workspace's toolchain, so packages build with the compilers and flags of the members:

```cmake
set(VCPKG_TARGET_ARCHITECTURE arm64)
set(VCPKG_CRT_LINKAGE dynamic)
set(VCPKG_LIBRARY_LINKAGE static)
set(VCPKG_BUILD_TYPE release)
set(VCPKG_CMAKE_SYSTEM_NAME Darwin)
set(VCPKG_CMAKE_CONFIGURE_OPTIONS -DCMAKE_SYSTEM_PROCESSOR=arm64 -DCMAKE_CROSSCOMPILING=OFF)
set(VCPKG_CHAINLOAD_TOOLCHAIN_FILE "${CMAKE_CURRENT_LIST_DIR}/../llvm.cmake")
set(VCPKG_HASH_ADDITIONAL_FILES "${CMAKE_CURRENT_LIST_DIR}/../<included>.cmake")
set(VCPKG_ENV_PASSTHROUGH_UNTRACKED PATH)
```

- Package hashes hold the chained toolchain's text and leave out each file it includes, which `VCPKG_HASH_ADDITIONAL_FILES` adds
- Ports get `CMAKE_SYSTEM_NAME` alone, and chained toolchains replace vcpkg's, which sets `CMAKE_SYSTEM_PROCESSOR` and `CMAKE_CROSSCOMPILING` OFF
- `VCPKG_BUILD_TYPE release` builds no debug variant, and a debug member links the release package
- `VCPKG_ENV_PASSTHROUGH_UNTRACKED` passes a variable into port builds without hashing it, where `VCPKG_ENV_PASSTHROUGH` hashes its value
- `VCPKG_HOST_TRIPLET` set to the target triplet builds host tools a port runs with the same toolchain

## [03]-[CACHES]

Archive names are package hashes, and each variable decides one kind of reuse:

| [INDEX] | [VARIABLE]                   | [HOLDS]                                                                 |
| :-----: | :--------------------------- | :---------------------------------------------------------------------- |
|  [01]   | `VCPKG_DEFAULT_BINARY_CACHE` | Archive folder of the default store, which must exist before vcpkg runs |
|  [02]   | `VCPKG_DOWNLOADS`            | Source archives and tools a port fetches, `VCPKG_ROOT` when unset       |
|  [03]   | `X_VCPKG_REGISTRIES_CACHE`   | Registry clones, which must exist as a folder before vcpkg runs         |

CI caches key the archive folder by a hash of its file names, which changes exactly when one package's hash does.

## [04]-[EXPORT]

Members export a Common Package Specification file with `install(PACKAGE_INFO)` and a bill of materials with `install(SBOM)`, from the export set of their targets:

```cmake
set(${PROJECT_NAME}_SPDX_LICENSE "${CMAKE_PROJECT_SPDX_LICENSE}")
set(${PROJECT_NAME}_HOMEPAGE_URL "${CMAKE_PROJECT_HOMEPAGE_URL}")
set_property(TARGET <member> APPEND PROPERTY INTERFACE_COMPILE_FEATURES c_std_23)
install(TARGETS <member> EXPORT <member> FILE_SET HEADERS)
install(PACKAGE_INFO <member> EXPORT <member>)
install(SBOM <member> EXPORTS <member>)
```

- Members inherit no license or homepage from the root `project()`, so `CMAKE_PROJECT_INCLUDE` copies both into the member's variables
- `find_package(<member>)` reads the `.cps` file of a prefix in `CMAKE_PREFIX_PATH` with no config file beside it
- `INTERFACE_COMPILE_FEATURES` of `c_std_<standard>` exports as `compile_features` and raises each C consumer to that standard
- CPS export refuses links to dependencies without a namespace and to imported targets no package declares, static libraries' `PRIVATE` links included
- `$<BUILD_LOCAL_INTERFACE:...>` keeps a link out of the interface and leaves its package in `requires`

Consumer suites install the package, then build and run a consumer against the prefix with the workspace's toolchain:

```bash
cmake --install <tree> --prefix <prefix>
ctest --build-and-test <consumer> <consumer-tree> --build-generator Ninja --build-options -DCMAKE_TOOLCHAIN_FILE=<toolchain> -DCMAKE_PREFIX_PATH=<prefix> --test-command <consumer-tree>/<consumer>
```
