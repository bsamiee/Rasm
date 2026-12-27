# [CPP]

Division of C, C++, Objective-C, Objective-C++, and MSL into categories, CMake packages, targets, files, and folders, and the surface each level exposes.

Use [API design](../API.md) for what callers need from a package, [File organization](../FileOrganization.md) for rules every language shares, and [C++](../Cpp.md) for presets, toolchains, member manifests, and publishing.

## [01]-[CATEGORIES]

Paths read `libs/cpp/<category>/<package>/<domain>/<file>`, and GPU code joins the field it computes, as Metal is a mechanism and names no category or package.

## [02]-[PACKAGES]

Each package has a `CMakeLists.txt` calling `project()`. Nx builds the project. Consumers of an installed package find its exported targets through one `find_package` call. Split a package when independent readers would otherwise inherit unrelated dependencies.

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
- Link dependencies used by the target alone as `PRIVATE`, by consumers alone as `INTERFACE` and by both as `PUBLIC`
- For CMake config exports, include packages supplying link-only dependencies of static libraries in `package_dependencies`

| [INDEX] | [SMELL]                                                         | [REBUILD]                                                           |
| :-----: | :-------------------------------------------------------------- | :------------------------------------------------------------------ |
|  [01]   | C++ class, exception, or `std::` type in shared library exports | C entries over fixed-width scalars, opaque handles, and a status    |
|  [02]   | Composing package holding domain code                           | Code in the component package owning its concern                    |
|  [03]   | Manifest globbing sibling folders (`file(GLOB ../*/*.h)`)       | Components list C headers in `HEADERS`, composer reads `HEADER_SET` |
|  [04]   | Package split by file kind (headers in one, units in another)   | One package per concern, file sets separating roles                 |
|  [05]   | Second target per file role no reader links apart (`-headers`)  | One target, file sets separating roles                              |
|  [06]   | `PUBLIC` link only the implementation needs                     | `PRIVATE`                                                           |
|  [07]   | Hand-written `<Package>Config.cmake` or `Find` module           | Config `install(EXPORT)` or `install(PACKAGE_INFO)` writes          |

## [03]-[ENTRY_FILES]

C++ reads no file as a package root, so `CMakeLists.txt` roots each package and a source entry file exists only where a reader requires one:
- `CMakeLists.txt` declares targets, links and file sets by role. Put the main public headers in the default `HEADERS` set
- Carry changes to a public operation through its declaration, publication, and every consumer that exposes it
- Manifests glob their own folder with `CONFIGURE_DEPENDS` where extension decides role, and list files where one extension takes 2 roles
- A Clang importer needs a module map for the headers it imports. Ship a custom `module.modulemap` in the `clang_module` file set beside the headers it names
- Put `<Module>.apinotes` in that set when an import needs extra information such as enum closure, ownership or receiver placement
- `module.cppm` exists where a package is a named module, holding `export module <category>.<package>;` and `export import :<concept>;` per partition
- Declare package-wide causes in `errors.hpp`. Keep operation-specific detail with the operation
- Declare each C status once in a public header. Components sharing a status include its owner's `errors.h`
- Templates reporting a caller's errors constrain the supplied type to the cases they use
- Executables hold `int main` alone in a `main` unit, decoding arguments, running the composed program once, and returning its outcome as exit status

| [INDEX] | [SMELL]                                                           | [REBUILD]                                           |
| :-----: | :---------------------------------------------------------------- | :-------------------------------------------------- |
|  [01]   | Umbrella header including every header of its package             | Consumers include each concept header they read     |
|  [02]   | `export import` of another package's module                       | Consumer imports that module itself                 |
|  [03]   | Aggregate `.metal` including every kernel source                  | Each `.metal` in `kernels` compiling alone          |
|  [04]   | Module map or API notes outside the package they describe         | Beside the package's manifest                       |
|  [05]   | Components repeating the same status definitions                  | One declaration in their shared interface           |

## [04]-[MODULES_AND_HEADERS]

Each package presents one form, headers or a named module, decided by its readers and the compilers building them:
- Use headers for a shared C ABI or host and shader layout. A Swift import can use a Clang module map over the same headers. A textual include or binding generator can read them directly
- Packages built in the `unreal` family stay headers, as CMake scans no engine-built source for modules
- Packages C++ alone reads, built and consumed outside the `unreal` family, are named modules with interface units in a `CXX_MODULES` file set
- Presets turn `CMAKE_CXX_SCAN_FOR_MODULES` off, so CMake scans `CXX_MODULES` file sets alone, and `package.cmake` installs no `CXX_MODULES` file set
- One header-reading consumer keeps a package on headers, and a package turning into a module rebuilds every consumer in the same change
- Partitions take one concept each, `<concept>.cppm` exporting it, and out-of-line definitions sit in `<concept>.cpp` as implementation units
- Module units import `std` and other named modules, and include headers in the global module fragment alone

| [INDEX] | [SMELL]                                                       | [REBUILD]                                             |
| :-----: | :------------------------------------------------------------ | :---------------------------------------------------- |
|  [01]   | Package exposing a module and headers for one surface         | One form, chosen by its readers                       |
|  [02]   | Named module an Objective-C++ or `unreal`-family unit imports | Headers                                               |
|  [03]   | Partition holding unrelated concepts                          | Partition per concept, primary interface listing them |
|  [04]   | Standard header included in a module unit                     | `import std;`                                         |

## [05]-[FILES]

Extensions state the language of a file and the readers it serves:

| [INDEX] | [EXTENSION] | [HOLDS]                                                      | [READERS]                               |
| :-----: | :---------- | :----------------------------------------------------------- | :-------------------------------------- |
|  [01]   | `.h`        | C and Objective-C declarations, host and shader layouts      | The languages the header supports       |
|  [02]   | `.hpp`      | C++ declarations and templates, including ARC-managed fields | C++ or Objective-C++, per header        |
|  [03]   | `.cpp`      | C++ units and module implementation units                    | Every compiler family                   |
|  [04]   | `.mm`       | Objective-C++ units using both languages                     | Objective-C++ compiler                  |
|  [05]   | `.m`        | Objective-C units, including C entries over frameworks       | Objective-C compiler                    |
|  [06]   | `.metal`    | MSL kernels and stitchable functions                         | Metal compiler                          |
|  [07]   | `.cppm`     | Named module interface units                                 | C++ in the `llvm` family                |

- Headers declare one concept each, C headers included, and its units sit beside it under one stem (`<concept>.h` beside `<concept>.mm`)
- Include a sibling by filename. Across directories use `<category>/<package>/<path>` from the common include root in the checkout and the installation
- Link the owning target before including headers from its interface file sets

| [INDEX] | [SMELL]                                                                    | [REBUILD]                                                 |
| :-----: | :------------------------------------------------------------------------- | :-------------------------------------------------------- |
|  [01]   | C++ syntax visible to C readers of a `.h` file                             | C++ declarations in `.hpp`                                |
|  [02]   | `.mm` unit needing only portable C++                                        | `.cpp` for portable code                                  |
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
|  [06]   | Packages linking this one       | Interface header file sets                          |
|  [07]   | Shaders alone                   | `msl_headers` file set                               |
|  [08]   | Swift's Clang importer          | `clang_module` file set                              |
|  [09]   | Metal compilers of consumers    | `kernels` file set                                   |
|  [10]   | Foreign runtimes                | Public C declarations and matching exported symbols |
|  [11]   | C++ importers of a named module | `export` declarations of interface units             |

- Installation follows the target's interface file sets. Module maps select declarations for import, and linker prefixes filter exported symbols
- Helpers a header's templates share go to `private` static members of their type, as an unnamed namespace in a header copies into every unit
- C++ declarations sit in namespace `<category>::<package>`, and domain folders add no segment, so a folder move renames no symbol

| [INDEX] | [SMELL]                                                                     | [REBUILD]                                                 |
| :-----: | :-------------------------------------------------------------------------- | :-------------------------------------------------------- |
|  [01]   | `detail` namespace, `_` prefixed name, or `internal/` folder                | Narrowest mechanism in the table above                    |
|  [02]   | `static` function or variable at C++ namespace scope                        | Unnamed namespace                                         |
|  [03]   | Namespace naming the repository (`<prefix>::`, `<prefix>::<category>`)      | `<category>::<package>`                                   |
|  [04]   | Nested namespace collecting unrelated free functions (`helpers::`, `ops::`) | Each function in its concept's header                     |
|  [05]   | Package including `private_headers` from outside its shared library         | Interface header set on the linked target                |
|  [06]   | `using` declaration in a header                                             | Name spelled where it is read                             |

## [07]-[FOLDERS]

Header, units, and kernels of one concept sit together in its domain folder, file sets in place of folders separating their roles:

| [INDEX] | [SMELL]                                                                | [REBUILD]                                              |
| :-----: | :--------------------------------------------------------------------- | :----------------------------------------------------- |
|  [01]   | Kind folder (`include/`, `src/`, `internal/`, `shaders/`, `kernels/`)  | Concept's folder holding each kind of its files        |
|  [02]   | Stage or `shared` folder beside domain folders (`compute/`, `render/`) | Domain folders, shared headers at their readers' level |

## [08]-[OBJECTIVE_C_AND_MSL]

Objective-C, Objective-C++, and MSL files sit in the package of their domain beside the C and C++ they share:
- Put portable C++ in `.cpp` units and keep C and portable C++ headers readable on their own
- Keep Objective-C syntax, typed SDK declarations, and ARC ownership available to Objective-C++ readers in `.hpp` and `.mm` files
- `.m` units define C declarations over Apple frameworks where no C++ takes part
- Shared host/shader layouts sit in freestanding C `.h` files with `static_assert` size, alignment, and `__builtin_offsetof` checks beside `.metal`
- Packages hold the kernels and MSL headers of their domain, which consumers compile into their own `.metallib` through the `kernels` file set
- Kernels sit in the package that links every other package they include, so links between packages run one way
- `.metal` files hold one effect family each, in domain folders named for the effect (optics, color, procedural)

| [INDEX] | [SMELL]                                                          | [REBUILD]                                              |
| :-----: | :--------------------------------------------------------------- | :----------------------------------------------------- |
|  [01]   | GPU code in a `metal` or `shaders` package apart from its domain | Package of the domain the kernels compute              |
|  [02]   | `.metal` file mixing unrelated passes                            | One file per effect family                             |
|  [03]   | Layout struct declared in MSL and again in C++                   | One C layout header both include                       |
|  [04]   | Objective-C declarations in a portable header                  | Objective-C++ header for readers using the SDK         |

## [09]-[C_ABI]

C headers declare the interface used by foreign bindings:
- Keep every declaration visible to a C reader valid in C. An Objective-C header can also end in `.h`. Keep it outside the C interface or make its Objective-C declarations visible only in that language
- Decode ownership, extents, and tags at the entry. Reuse value records shared across readers
- Derive status and error detail from one outcome. Document which statuses supply a caller-owned error and how callers release it
- For a dynamically acquired function table, declare the operations once and derive the prototypes and fields together. Match the expected interface digest in the resolver before a caller reads the table
- Keep the loaded image alive through the last native call, asynchronous completion and resource release

| [INDEX] | [SMELL]                                                         | [REBUILD]                                |
| :-----: | :-------------------------------------------------------------- | :--------------------------------------- |
|  [01]   | C++ in a public C header (namespaces, templates, `std::` types) | `.hpp` beside it, the C header keeping C |
|  [02]   | C entry holding domain logic                                    | C++ core the entry calls                 |
|  [03]   | Raw ownership or tags repeated through C++ cores                | Decoded values from the C entry          |
|  [04]   | Status and error detail classified independently               | One outcome with cause and context       |

## [10]-[NAMES]

Names derive from the path, `<library>` being an installed package's name after `<prefix>-` with `_` for `-`, and `<Library>` its form in each name's casing:

| [INDEX] | [NAME]                            | [FORM]                                                                                |
| :-----: | :-------------------------------- | :------------------------------------------------------------------------------------ |
|  [01]   | Category                          | Field term in kebab case, one across languages, `_` for `-` in namespaces and modules |
|  [02]   | Package, domain folder            | Field noun in `snake_case`, no parent's word                                          |
|  [03]   | File                              | Concept it holds in `snake_case`, other than its folder's name                        |
|  [04]   | Installed project, primary target | `<prefix>-<package>`, unique across Nx projects of every language                     |
|  [05]   | Component project, primary target | `<prefix>-<category>-<package>`                                                       |
|  [06]   | Composing project, shared library | `<prefix>-<category>`                                                                 |
|  [07]   | Second target                     | `<primary target>-<part>`, the part naming what its reader links it for               |
|  [08]   | Imported target                   | `<project>::<target>`                                                                 |
|  [09]   | Namespace                         | `<category>::<package>`                                                               |
|  [10]   | Named module, partition           | `<category>.<package>`, `:<concept>`                                                  |
|  [11]   | Clang module, API notes           | `<Library>Layout` for shader layouts, `<Library>` otherwise, `<Module>.apinotes`      |
|  [12]   | Package-wide error type           | `<Library>_error` in `errors.hpp`, a case per cause a caller handles apart            |
|  [13]   | MSL function a host finds by name | `<package>_<name>`                                                                    |

- `<prefix>` is the owner's identity in CMake package and target names
- MSL functions a host finds by name open with the package word, as one `.metallib` links the kernels of every package it compiles
- Composing package folders name the concept they hold (the library's session and lifecycle), as a folder named for the category repeats it
- Use [Naming](../Naming.md) for identifier casing and exported C names

| [INDEX] | [SMELL]                                                                        | [REBUILD]                                      |
| :-----: | :----------------------------------------------------------------------------- | :--------------------------------------------- |
|  [01]   | Repository word in a folder, file, or MSL function                             | Concept name                                  |
|  [02]   | Package-wide cause named only `Error` or `Status`                                | `<Library>_error`                              |

## [11]-[ENFORCEMENT]

| [INDEX] | [CHECK]                             | [REFUSES]                                             | [SOURCE]                   |
| :-----: | :---------------------------------- | :---------------------------------------------------- | :------------------------- |
|  [01]   | `CMAKE_LINK_LIBRARIES_ONLY_TARGETS` | Link items naming a library in place of a target      | Root `CMakeLists.txt`      |
|  [02]   | Header units                        | Headers failing alone, C++ in `.h` files              | `package.cmake` lint trees |
|  [03]   | Package consumer suite              | Mach-O exports differing from C declarations         | `exports.cmake`            |
|  [04]   | `misc-include-cleaner`              | Unused includes, names reached through another header | `.clang-tidy`              |
|  [05]   | `misc-header-include-cycle`         | Include cycles                                        | `.clang-tidy`              |
|  [06]   | `misc-use-internal-linkage`         | External linkage on declarations no header declares   | `.clang-tidy`              |
|  [07]   | `misc-use-anonymous-namespace`      | `static` at namespace scope                           | `.clang-tidy`              |
|  [08]   | `google-global-names-in-headers`    | `using` declarations in headers                       | `.clang-tidy`              |
