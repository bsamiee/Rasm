# [CPP]

Categories, package boundaries, and file sets of C, C++, Objective-C, Objective-C++, and MSL in `libs/cpp/`.

## [01]-[CATEGORIES]

Packages sit at `libs/cpp/<category>/<package>/` under these categories:

| [INDEX] | [CATEGORY] | [FIELD]                                                           |
| :-----: | :--------- | :---------------------------------------------------------------- |
|  [01]   | `data`     | Data structures free of host SDKs                                 |
|  [02]   | `graphics` | Shading math, imaging, vector paths, and denoising on CPU and GPU |
|  [03]   | `rhino`    | Rhino C++ SDK subsystems behind one C ABI                         |

## [02]-[PACKAGES]

Each package is a `CMakeLists.txt` that root `CMakeLists.txt` adds in dependency order:
- Rhino SDK subsystems take one package each over `rhino/core`, and `rhino/session` alone composes them into one shared library and its C ABI
- Metal sources group by domain, so compute and render stages of one domain sit in one package
- Headers C, MSL, Swift, and C# share sit in `graphics/` packages as freestanding C, and `graphics/shading` CPU math needs no Metal host
- MSL entry points open with their package's word, as one `.metallib` links entry points of every package it compiles
- Installed file sets take `BASE_DIRS ../..`, keeping `<category>/<package>/` include paths from source through install
- [package.cmake](../../.config/cmake/package.cmake) installs shared C ABI packages by `install(PACKAGE_INFO)`, the rest by `install(EXPORT)`

Target file sets decide where each file goes:

| [INDEX] | [FILE_SET]        | [HOLDS]                                                     |
| :-----: | :---------------- | :---------------------------------------------------------- |
|  [01]   | `HEADERS`         | Public C, shared C and MSL, and public C++ headers          |
|  [02]   | `private_headers` | C++ and Objective-C++ headers beside their implementation   |
|  [03]   | `msl_headers`     | Headers only shaders read                                   |
|  [04]   | `kernels`         | Metal sources consumers compile                             |
|  [05]   | `clang_module`    | `module.modulemap` and `<Module>.apinotes` for Swift import |

## [03]-[ENFORCEMENT]

| [INDEX] | [CHECK]        | [REFUSES]                            | [SOURCE]                      |
| :-----: | :------------- | :----------------------------------- | :---------------------------- |
|  [01]   | `tests-layout` | `add_library` in benchmark manifests | `nx.json` `conformance.rules` |
