# [PACKAGES]

vcpkg in manifest mode installs each package of `vcpkg.json` into a tree during its configure, built by the toolchain its triplet chains.

## [01]-[MANIFEST]

Features hold the optional dependencies, and each preset selects its features:

```json
{
    "$schema": "https://raw.githubusercontent.com/microsoft/vcpkg-tool/main/docs/vcpkg.schema.json",
    "configuration": { "overlay-triplets": ["cmake/triplets"], "overlay-ports": ["cmake/ports"] },
    "builtin-baseline": "<vcpkg commit>",
    "features": {
        "<feature>": { "description": "<what members gain>", "dependencies": ["<port>"] }
    }
}
```

- `builtin-baseline` names a commit of the vcpkg registry, and each port resolves to its version at that commit
- `VCPKG_MANIFEST_FEATURES` in a preset selects features, and a member a feature gates reads the same list
- `VCPKG_INSTALLED_DIR` shared by presets of one triplet installs each package once for all of them
- `VCPKG_INSTALL_OPTIONS` of `--x-buildtrees-root=<folder>` and `--x-packages-root=<folder>` per preset keeps concurrent configures from sharing a build folder
- `--no-print-usage` in `VCPKG_INSTALL_OPTIONS` drops the usage text vcpkg prints per package on each configure

## [02]-[TRIPLETS]

Overlay triplets chain the workspace's toolchain, so packages build with the compilers and flags of the members:

```cmake
set(VCPKG_TARGET_ARCHITECTURE arm64)
set(VCPKG_CRT_LINKAGE dynamic)
set(VCPKG_LIBRARY_LINKAGE static)
set(VCPKG_BUILD_TYPE release)
set(VCPKG_CMAKE_SYSTEM_NAME Darwin)
set(VCPKG_CMAKE_CONFIGURE_OPTIONS -DCMAKE_SYSTEM_PROCESSOR=arm64)
set(VCPKG_CHAINLOAD_TOOLCHAIN_FILE "${CMAKE_CURRENT_LIST_DIR}/../llvm.cmake")
set(VCPKG_HASH_ADDITIONAL_FILES "${CMAKE_CURRENT_LIST_DIR}/../clang.cmake")
set(VCPKG_ENV_PASSTHROUGH_UNTRACKED PATH)
```

- Package hashes hold the chained toolchain's text and leave out each file it includes, which `VCPKG_HASH_ADDITIONAL_FILES` adds
- Editing a hashed toolchain rebuilds every package of each triplet chaining it
- `vcpkg_cmake_configure` passes `CMAKE_SYSTEM_NAME` alone, and a chained toolchain replaces the default one setting `CMAKE_SYSTEM_PROCESSOR`, so the triplet passes it
- `VCPKG_BUILD_TYPE release` builds no debug variant, and a debug member links the release package
- `VCPKG_ENV_PASSTHROUGH_UNTRACKED` passes a variable into port builds without hashing it, where `VCPKG_ENV_PASSTHROUGH` hashes its value
- `VCPKG_HOST_TRIPLET` set to the target triplet builds host tools a port runs with the same toolchain
- Package build folders keep flags of an earlier triplet, so `vtool -show-build`, `lipo -info`, and `otool -L` on installed binaries decide what a triplet built

## [03]-[CACHES]

Archive names are package hashes, and each variable decides one kind of reuse:

| [INDEX] | [VARIABLE]                 | [HOLDS]                                                         |
| :-----: | :------------------------- | :-------------------------------------------------------------- |
|  [01]   | `VCPKG_BINARY_SOURCES`     | Archive stores, `clear;files,<folder>,readwrite` for one        |
|  [02]   | `VCPKG_DOWNLOADS`          | Source archives and tools a port fetches                        |
|  [03]   | `X_VCPKG_REGISTRIES_CACHE` | Registry clones, which must exist as a folder before vcpkg runs |

- CI caches key the archive folder by a hash of its file names, which changes exactly when one package's hash does
- Empty registry folders clone the whole registry again

## [04]-[EXPORT]

Members export a Common Package Specification file with `install(PACKAGE_INFO)` and a bill of materials with `install(SBOM)`, from the export set of their targets:

```cmake
set(${PROJECT_NAME}_SPDX_LICENSE "${CMAKE_PROJECT_SPDX_LICENSE}")
set_property(TARGET <member> APPEND PROPERTY INTERFACE_COMPILE_FEATURES c_std_23)
install(TARGETS <member> EXPORT <member> FILE_SET HEADERS)
install(PACKAGE_INFO <member> EXPORT <member>)
install(SBOM <member> EXPORTS <member>)
```

- Members inherit no license or homepage from the root `project()`, so the include file copies `CMAKE_PROJECT_SPDX_LICENSE` and `CMAKE_PROJECT_HOMEPAGE_URL` into `<member>_SPDX_LICENSE` and `<member>_HOMEPAGE_URL`
- `find_package(<member>)` reads the `.cps` file of a prefix in `CMAKE_PREFIX_PATH` with no config file beside it
- `INTERFACE_COMPILE_FEATURES` of `c_std_<standard>` exports as `compile_features` and raises each C consumer to that standard
- CPS export refuses a link to a dependency without a namespace, and to an imported target no package declares, `PRIVATE` included
- `$<BUILD_LOCAL_INTERFACE:...>` keeps a link out of the interface and leaves its package in `requires`
- Consumer suites run `cmake --install <tree> --prefix <prefix>`, then `ctest --build-and-test <consumer> <tree> --build-options -DCMAKE_PREFIX_PATH=<prefix>`, as a fixture pair
