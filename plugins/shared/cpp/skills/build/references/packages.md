# [PACKAGES]

## [01]-[MANIFEST]

CMake's vcpkg toolchain installs manifest dependencies during configure. Put optional dependencies in features and select them with `VCPKG_MANIFEST_FEATURES` before the first `project()` call.

```json
{
    "configuration": { "overlay-triplets": ["cmake/triplets"], "overlay-ports": ["cmake/ports"] },
    "builtin-baseline": "<vcpkg commit>",
    "features": {
        "<feature>": { "description": "<what members gain>", "dependencies": ["<port>"] }
    }
}
```

- Initialize a missing baseline with `vcpkg x-update-baseline --add-initial-baseline`. Update registry baselines with `vcpkg x-update-baseline`
- Inspect a port's installed `share/<port>/usage` file for exported targets and components
- Share `VCPKG_INSTALLED_DIR` only across presets with identical triplets, features, and ABI inputs
- Isolate concurrent port builds with separate `--x-buildtrees-root` and `--x-packages-root` paths in `VCPKG_INSTALL_OPTIONS`

## [02]-[TRIPLETS]

Use an overlay triplet to build ports with the application's toolchain. Match the target platform, architecture, and linkage to the consumer.

```cmake
set(VCPKG_TARGET_ARCHITECTURE arm64)
set(VCPKG_CRT_LINKAGE dynamic)
set(VCPKG_LIBRARY_LINKAGE static)
set(VCPKG_BUILD_TYPE release)
set(VCPKG_CMAKE_SYSTEM_NAME Darwin)
set(VCPKG_OSX_ARCHITECTURES arm64)
set(VCPKG_CHAINLOAD_TOOLCHAIN_FILE "${CMAKE_CURRENT_LIST_DIR}/../llvm.cmake")
set(VCPKG_ENV_PASSTHROUGH MACOSX_DEPLOYMENT_TARGET SDKROOT)
```

- List files included by the chainloaded toolchain in `VCPKG_HASH_ADDITIONAL_FILES` so their contents affect the ABI hash
- Specify the target system and architecture in cross toolchains
- Pass `CMAKE_OSX_ARCHITECTURES` to Apple CMake ports through `VCPKG_CMAKE_CONFIGURE_OPTIONS`
- Use `VCPKG_BUILD_TYPE release` when release libraries can satisfy all consumer configurations, including their runtime and ABI requirements
- `VCPKG_ENV_PASSTHROUGH` hashes named environment values into the ABI. On Windows it also passes them into the clean build environment
- Reserve `VCPKG_ENV_PASSTHROUGH_UNTRACKED` for Windows build environment values independent of package contents
- Set `VCPKG_HOST_TRIPLET` for runnable host tools when it differs from vcpkg's default host triplet

## [03]-[CACHES]

Reuse binary archives across configurations through `VCPKG_BINARY_SOURCES`. vcpkg resolves archives by package ABI hash.

| [INDEX] | [VARIABLE]                   | [HOLDS]                                            |
| :-----: | :--------------------------- | :------------------------------------------------- |
|  [01]   | `VCPKG_DEFAULT_BINARY_CACHE` | Existing directory for the default binary store    |
|  [02]   | `VCPKG_DOWNLOADS`            | Existing directory for download archives and tools |
|  [03]   | `X_VCPKG_REGISTRIES_CACHE`   | Existing directory for registry clones             |

## [04]-[EXPORT]

Use one export set for installed targets and derive package metadata and the software bill of materials from that set.

```cmake
install(PACKAGE_INFO core EXPORT core DEFAULT_TARGETS core)
install(SBOM core EXPORTS core)
```

- Keep package metadata in `project()` and supply install metadata only when it differs from the project
- Publish a script config with `install(EXPORT ...)` when consumers require CMake setup beyond declarative package metadata. Resolve imported dependency targets before loading the generated targets file
- Keep exported dependencies as imported targets. Static archives leave link-only dependencies for the final consumer to resolve, including dependencies linked privately
- Scope targets used only within the current build to `$<BUILD_LOCAL_INTERFACE:...>`. Express installed include roots relative to the prefix so moving it preserves dependency resolution
- Generate the SBOM from export membership. Keep link dependencies visible as targets, with conditional link-only requirements under `LINK_ONLY` where the generator requires it
