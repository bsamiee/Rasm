# [CPP]

Division of C, C++, Objective-C, Objective-C++, and MSL into categories, CMake packages, targets, files, and folders, and the surface each level exposes.

Use [File organization](../FileOrganization.md) for rules every language shares, and [C++](../Cpp.md) for presets, toolchains, member manifests, and publishing.

## [01]-[CATEGORIES]

Paths read `libs/cpp/<category>/<package>/<domain>/<file>`, and GPU code joins the field it computes, as Metal is a mechanism and names no category or package.

## [02]-[PACKAGES]

Packages are folders whose `CMakeLists.txt` calls `project()`, the unit Nx builds and `find_package` finds once installed, so a dependency reaching readers needing only part of a package splits it.

Library kind follows what a package compiles on the building platform, so a package compiling units on one platform alone changes kind there:

| [INDEX] | [COMPILES]                                                   | [KIND]      |
| :-----: | :----------------------------------------------------------- | :---------- |
|  [01]   | No unit: templates, inline functions, C layouts, MSL headers | `INTERFACE` |
|  [02]   | Units C++ packages and executables link                      | `STATIC`    |
|  [03]   | Units of one component of a shared library                   | `OBJECT`    |
|  [04]   | Units a foreign runtime loads (.NET, Swift, plug-in host)    | `SHARED`    |

- Shared libraries export C alone, as each one in the `llvm` family links its own hidden libc++ and a C++ type crossing it meets a second copy
- Packages sharing process-wide host state and one ABI version build `OBJECT` libraries, linked by one composing package into one `SHARED` library
- Components of one shared library fill one category and declare no `project()` version, so the composing package alone installs
- Composing packages hold the library's lifecycle and the session owning each component's state, and domain code stays in the component owning it
- C entries taking that session sit in the composing package, and every other C entry sits in the unit of the concept it reaches

Packages declare one primary target named for the package, and a second target only where part of the same concern reaches its readers apart:
- Second targets enter for declarations building under a narrower gate than their code (C ABI headers without the SDK), or another library kind
- Consumers take every target of a package through one `find_package` as `<project>::<target>`, so a second target adds no package
- Links take `PUBLIC` where a public header includes the dependency's header, and `PRIVATE` otherwise
- `package_dependencies` lists each package an installed target names, as `STATIC` exports keep `PRIVATE` links as link-only items

| [INDEX] | [SMELL]                                                         | [REBUILD]                                                           |
| :-----: | :-------------------------------------------------------------- | :------------------------------------------------------------------ |
|  [01]   | C++ class, exception, or `std::` type in shared library exports | C entries over fixed-width scalars, opaque handles, and a status    |
|  [02]   | Composing package holding domain code                           | Code in the component package owning its concern                    |
|  [03]   | Manifest globbing sibling folders (`file(GLOB ../*/*.h)`)       | Components list C headers in `HEADERS`, composer reads `HEADER_SET` |
|  [04]   | Package split by file kind (headers in one, units in another)   | One package per concern, file sets separating roles                 |
|  [05]   | Second target per file role no reader links apart (`-headers`)  | One target, file sets separating roles                              |
|  [06]   | `PUBLIC` link no public header needs                            | `PRIVATE`                                                           |
|  [07]   | Hand-written `<Package>Config.cmake` or `Find` module           | Config `install(EXPORT)` or `install(PACKAGE_INFO)` writes          |

## [03]-[ENTRY_FILES]

C++ reads no file as a package root, so `CMakeLists.txt` roots each package and a source entry file exists only where a reader requires one:
- `CMakeLists.txt` declares targets, links, and file sets by role, its `HEADERS` set holding the package's public headers
- Manifests glob their own folder with `CONFIGURE_DEPENDS` where extension decides role, and list files where one extension takes 2 roles
- `module.modulemap` exists where Swift imports a package, one `header` line per public header, `<Module>.apinotes` beside it, both listed in a `clang_module` file set so header verification skips them
- `module.cppm` exists where a package is a named module, holding `export module <category>.<package>;` and `export import :<concept>;` per partition
- Packages whose operations refuse declare one refusal enumeration in `errors.hpp`, and the C status of a published C ABI in `errors.h` beside it
- Components of one shared library read both files from the component every other one links, declaring none of their own
- Template packages refusing in their caller's terms take the caller's enumeration through a concept, declaring no `errors.hpp`
- Executables hold `int main` alone in a `main` unit, decoding arguments, running the composed program once, and returning its outcome as exit status

| [INDEX] | [SMELL]                                                           | [REBUILD]                                           |
| :-----: | :---------------------------------------------------------------- | :-------------------------------------------------- |
|  [01]   | Umbrella header including every header of its package             | Consumers include each concept header they read     |
|  [02]   | `export import` of another package's module                       | Consumer imports that module itself                 |
|  [03]   | Aggregate `.metal` including every kernel source                  | Each `.metal` in `kernels` compiling alone          |
|  [04]   | Module map or API notes outside the package they describe         | Beside the package's manifest                       |
|  [05]   | Error file under another name (`error.hpp`, `status.hpp`)         | `errors.hpp`, with `errors.h` for a C status        |
|  [06]   | Error header shared across packages, or a second one in a package | One per package, or per shared library's components |

## [04]-[MODULES_AND_HEADERS]

Each package presents one form, headers or a named module, decided by its readers and the compilers building them:
- Packages an MSL, Swift, C#, C, or Objective-C++ reader touches stay headers, as those readers parse headers and Clang module maps
- Packages built in the `xcode` or `unreal` family stay headers, as CMake scans no Apple clang or engine-built source for modules
- Packages C++ alone reads, built and consumed in the `llvm` family alone, are named modules with interface units in a `CXX_MODULES` file set
- One header-reading consumer keeps a package on headers, and a package turning into a module rebuilds every consumer in the same change
- Partitions take one concept each, `<concept>.cppm` exporting it, and out-of-line definitions sit in `<concept>.cpp` as implementation units
- Module units import `std` and other named modules, and include headers in the global module fragment alone

| [INDEX] | [SMELL]                                                      | [REBUILD]                                             |
| :-----: | :----------------------------------------------------------- | :---------------------------------------------------- |
|  [01]   | Package exposing a module and headers for one surface        | One form, chosen by its readers                       |
|  [02]   | Named module an Objective-C++ or `xcode`-family unit imports | Headers                                               |
|  [03]   | Partition holding unrelated concepts                         | Partition per concept, primary interface listing them |
|  [04]   | Standard header included in a module unit                    | `import std;`                                         |

## [05]-[FILES]

Extensions state the language of a file and the readers it serves:

| [INDEX] | [EXTENSION] | [HOLDS]                                                      | [READERS]                               |
| :-----: | :---------- | :----------------------------------------------------------- | :-------------------------------------- |
|  [01]   | `.h`        | C declarations, C ABI and layouts C and MSL share            | C, C++, MSL, Swift importer, ClangSharp |
|  [02]   | `.hpp`      | C++ declarations and header-only templates                   | C++, Objective-C++                      |
|  [03]   | `.cpp`      | C++ units and module implementation units                    | Every compiler family                   |
|  [04]   | `.mm`       | Objective-C++ units calling Objective-C or an SDK needing it | Compilers on macOS                      |
|  [05]   | `.m`        | Objective-C units defining C declarations over frameworks    | Compilers on macOS                      |
|  [06]   | `.metal`    | MSL kernels and stitchable functions                         | Metal compiler                          |
|  [07]   | `.cppm`     | Named module interface units                                 | C++ in the `llvm` family                |

- Headers declare one concept each, C headers included, and its units sit beside it under one stem (`<concept>.h` beside `<concept>.mm`)
- Includes spell `<category>/<package>/<path>` from source through install, as every package's headers install into one `include/` folder
- Files include another package's header once their target links that package, and only headers its `HEADERS` set lists

| [INDEX] | [SMELL]                                                                    | [REBUILD]                                                 |
| :-----: | :------------------------------------------------------------------------- | :-------------------------------------------------------- |
|  [01]   | `.h` holding C++                                                           | `.hpp`, as lint trees compile `.h` as C                   |
|  [02]   | `.mm` unit calling no Objective-C                                          | `.cpp`, building in every family                          |
|  [03]   | Relative include crossing packages (`"../../<package>/<file>.h"`)          | `<category>/<package>/<file>.h` after linking its package |
|  [04]   | Concept split between root header and folder (`<concept>.h`, `<concept>/`) | Header and units in the concept's folder                  |
|  [05]   | Header declaring entries of many concepts, one unit per concept beside it  | `<concept>.h` per concept beside its unit                 |

## [06]-[VISIBILITY]

Each declaration takes the narrowest scope its readers need, stated once by the mechanism owning that scope:

| [INDEX] | [READERS]                       | [MECHANISM]                                          |
| :-----: | :------------------------------ | :--------------------------------------------------- |
|  [01]   | One function                    | Lambda or local type inside it                       |
|  [02]   | Members of one type             | `private` members                                    |
|  [03]   | One unit                        | Unnamed namespace                                    |
|  [04]   | Units of one package            | `private_headers` file set                           |
|  [05]   | Components of one library       | Declaring component's `private_headers`              |
|  [06]   | Packages linking this one       | `HEADERS` file set, `PUBLIC` or `INTERFACE`          |
|  [07]   | Shaders alone                   | `msl_headers` file set                               |
|  [08]   | Swift's Clang importer          | `clang_module` file set                              |
|  [09]   | Metal compilers of consumers    | `kernels` file set                                   |
|  [10]   | Foreign runtimes                | Export list of a shared library's public C functions |
|  [11]   | C++ importers of a named module | `export` declarations of interface units             |

- Installed headers equal the `HEADERS` file set, and `private_headers` stay in the source tree
- Helpers a header's templates share go to `private` static members of their type, as an unnamed namespace in a header copies into every unit
- C++ declarations sit in namespace `<category>::<package>`, and domain folders add no segment, so a folder move renames no symbol
- Link steps take exports from a list read off public C headers, so declarations carry no visibility attribute or export macro

| [INDEX] | [SMELL]                                                                     | [REBUILD]                                                 |
| :-----: | :-------------------------------------------------------------------------- | :-------------------------------------------------------- |
|  [01]   | `detail` namespace, `_` prefixed name, or `internal/` folder                | Narrowest mechanism in the table above                    |
|  [02]   | `static` function or variable at namespace scope                            | Unnamed namespace                                         |
|  [03]   | Namespace naming the repository (`<prefix>::`, `<prefix>::<category>`)      | `<category>::<package>`                                   |
|  [04]   | Nested namespace collecting unrelated free functions (`helpers::`, `ops::`) | Each function in its concept's header                     |
|  [05]   | Package including `private_headers` from outside its shared library         | Provider lists it in `HEADERS`, consumer links its target |
|  [06]   | `using` declaration in a header                                             | Name spelled where it is read                             |

## [07]-[FOLDERS]

Header, units, and kernels of one concept sit together in its domain folder, file sets in place of folders separating their roles:

| [INDEX] | [SMELL]                                                                | [REBUILD]                                              |
| :-----: | :--------------------------------------------------------------------- | :----------------------------------------------------- |
|  [01]   | Kind folder (`include/`, `src/`, `internal/`, `shaders/`, `kernels/`)  | Concept's folder holding each kind of its files        |
|  [02]   | Stage or `shared` folder beside domain folders (`compute/`, `render/`) | Domain folders, shared headers at their readers' level |

## [08]-[OBJECTIVE_C_AND_MSL]

Objective-C, Objective-C++, and MSL files sit in the package of their domain beside the C and C++ they share:
- `.mm` units hold calls into Objective-C frameworks or SDK headers needing them, and C++ logic stays in `.cpp` and `.hpp` files every family compiles
- `.m` units define C declarations over Apple frameworks where no C++ takes part
- Layouts host and shader share are freestanding C `.h` files with `static_assert` size, alignment, and `__builtin_offsetof` checks that C++, MSL, Swift, and C# compile at the level of `.metal` files reading them
- Packages hold the kernels and MSL headers of their domain, which consumers compile into their own `.metallib` through the `kernels` file set
- `.metal` files hold one effect family each, in domain folders named for the effect (optics, color, procedural)

| [INDEX] | [SMELL]                                                          | [REBUILD]                                              |
| :-----: | :--------------------------------------------------------------- | :----------------------------------------------------- |
|  [01]   | GPU code in a `metal` or `shaders` package apart from its domain | Package of the domain the kernels compute              |
|  [02]   | `.metal` file mixing unrelated passes                            | One file per effect family                             |
|  [03]   | Layout struct declared in MSL and again in C++                   | One C layout header both include                       |
|  [04]   | Objective-C types in a `.hpp` other packages read                | C or C++ declarations, Objective-C kept in `.mm` units |

## [09]-[C_ABI]

C headers are the boundary every non-C++ reader crosses, and a package publishing one keeps C and C++ apart:
- Public C headers hold C23 declarations alone and include C headers alone, so C, Swift, and ClangSharp read them
- C entries decode C input into C++ values, run a C++ core returning `std::expected`, and encode its outcome as a status, so C types reach no core
- Shared libraries hold one C status enumeration and one C++ refusal enumeration taking its values, converted by one cast at each entry
- Use `cpp:interoperability` for C header design, ownership, callbacks, and ABI versions

| [INDEX] | [SMELL]                                                         | [REBUILD]                                |
| :-----: | :-------------------------------------------------------------- | :--------------------------------------- |
|  [01]   | C++ in a public C header (namespaces, templates, `std::` types) | `.hpp` beside it, the C header keeping C |
|  [02]   | C entry holding domain logic                                    | C++ core the entry calls                 |
|  [03]   | C structs threaded through C++ cores                            | Values decoded at C entries              |
|  [04]   | Status enumeration per entry family                             | One per shared library                   |

## [10]-[NAMES]

Names derive from the path, `<library>` being an installed package's name after `<prefix>-` with `_` for `-`, and `<Library>` its form in each name's casing:

| [INDEX] | [NAME]                            | [FORM]                                                                                |
| :-----: | :-------------------------------- | :------------------------------------------------------------------------------------ |
|  [01]   | Category                          | Field term in kebab case, one across languages, `_` for `-` in namespaces and modules |
|  [02]   | Package, domain folder            | Field noun in `snake_case`, no parent's word                                          |
|  [03]   | File                              | Concept it holds in `snake_case`, other than its folder's name                        |
|  [04]   | Installed project, primary target | `<prefix>-<package>`, unique across the language's categories                         |
|  [05]   | Component project, primary target | `<prefix>-<category>-<package>`                                                       |
|  [06]   | Composing project, shared library | `<prefix>-<category>`                                                                 |
|  [07]   | Second target                     | `<primary target>-<part>`, the part naming what its reader links it for               |
|  [08]   | Imported target                   | `<project>::<target>`                                                                 |
|  [09]   | Namespace                         | `<category>::<package>`                                                               |
|  [10]   | Named module, partition           | `<category>.<package>`, `:<concept>`                                                  |
|  [11]   | Clang module, API notes           | `<Library>Layout` for shader layouts, `<Library>` otherwise, `<Module>.apinotes`      |
|  [12]   | Refusal enumeration               | `<Library>_error` in `errors.hpp`, an enumerator per cause a caller handles apart     |
|  [13]   | C status enumeration              | `<prefix>_<library>_status` in `errors.h`                                             |
|  [14]   | C type, enumerator, function      | `<prefix>_<library>_<name>`                                                           |
|  [15]   | MSL function a host finds by name | `<package>_<name>`                                                                    |

- `<prefix>`, the owner's package identity, opens names global across installed packages and loaded images (CMake packages and targets, C names)
- MSL functions a host finds by name open with the package word, as one `.metallib` links the kernels of every package it compiles
- Composing package folders name the concept they hold (the library's session and lifecycle), as a folder named for the category repeats it
- Use `docs/Naming.md` for identifier casing

| [INDEX] | [SMELL]                                                                        | [REBUILD]                                      |
| :-----: | :----------------------------------------------------------------------------- | :--------------------------------------------- |
|  [01]   | Repository word in a folder, file, or MSL function                             | Concept name, `<prefix>` in global names alone |
|  [02]   | Refusal type named `Error`, `Refusal`, `Status`, or `Failure`                  | `<Library>_error`                              |
|  [03]   | Project or C prefix naming a kind or mechanism (`-shaders`, `<prefix>_metal_`) | Name derived from its path                     |

## [11]-[ENFORCEMENT]

| [INDEX] | [CHECK]                             | [REFUSES]                                               | [SOURCE]                      |
| :-----: | :---------------------------------- | :------------------------------------------------------ | :---------------------------- |
|  [01]   | `CMAKE_LINK_LIBRARIES_ONLY_TARGETS` | Link items naming a library in place of a target        | Root `CMakeLists.txt`         |
|  [02]   | Header units                        | Headers failing alone, C++ in `.h` files                | `package.cmake` lint trees    |
|  [03]   | Symbol-graph export lists           | Shared library exports beyond public C functions        | `package.cmake`               |
|  [04]   | `custom-attribute-ban`              | Visibility attributes                                   | `.clang-tidy`                 |
|  [05]   | `misc-include-cleaner`              | Unused includes, names reached through another header   | `.clang-tidy`                 |
|  [06]   | `misc-header-include-cycle`         | Include cycles                                          | `.clang-tidy`                 |
|  [07]   | `misc-use-internal-linkage`         | External linkage on declarations no header declares     | `.clang-tidy`                 |
|  [08]   | `misc-use-anonymous-namespace`      | `static` at namespace scope                             | `.clang-tidy`                 |
|  [09]   | `google-global-names-in-headers`    | `using` declarations in headers                         | `.clang-tidy`                 |
|  [10]   | `clang-tidy-config`                 | Invalid `.clang-tidy` options or `CustomChecks` queries | `.config/hk.pkl`              |
|  [11]   | `tests-layout`                      | `add_library` in benchmark manifests                    | `nx.json` `conformance.rules` |
