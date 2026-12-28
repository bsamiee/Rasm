# [CPP]

Division of C, C++, Objective-C, Objective-C++, and MSL into categories, CMake packages, targets, files, and folders, and the surface each level exposes.

Use [API design](../API.md) for what callers need from a package, [File organization](../FileOrganization.md) for rules every language shares, and [C++](../Cpp.md) for presets, toolchains, member manifests, and publishing.

## [01]-[CATEGORIES]

Paths read `libs/cpp/<category>/<package>/<domain>/<file>`. GPU code joins the field it computes, as Metal is a mechanism and names no category, package, record or function.

## [02]-[PACKAGES]

Each package has a `CMakeLists.txt` calling `project()`. Nx builds the project. Consumers of an installed package find its exported targets through one `find_package` call. Use [file organization](../FileOrganization.md#02-packages) to divide a concept into packages, targets and folders. Processes load one copy of a library holding a host's state, so a host's native code is one package at `libs/cpp/<host>` with a folder per subject.

Library kind follows what a package compiles on the building platform, so a package compiling units on one platform alone changes kind there:

| [INDEX] | [COMPILES]                                                   | [KIND]      |
| :-----: | :----------------------------------------------------------- | :---------- |
|  [01]   | No unit: templates, inline functions, C layouts, MSL headers | `INTERFACE` |
|  [02]   | Units C++ packages and executables link                      | `STATIC`    |
|  [03]   | Units a shared library and its suites both link              | `OBJECT`    |
|  [04]   | Units a foreign runtime loads (.NET, Swift, plug-in host)    | `SHARED`    |

- Shared libraries export C alone, as each one in the `llvm` family links its own hidden libc++ and a C++ type crossing it meets a second copy
- They link packages `PRIVATE` and install the headers their own include. Link `PUBLIC` a shared library whose functions they call, as readers need both files
- Foreign runtimes load one shared library for the packages they use together, built by a composing package that links them
- Packages it links keep their version, library kind and install, as C++ and Swift read them directly
- Composing packages hold the library's lifecycle and its session, and domain code stays in the package owning it
- C entries taking that session sit in the composing package, and every other C entry sits in the unit of the concept it reaches
- Host packages compile every unit in one `OBJECT` target, export C from a `SHARED` one, and link suites to the first for private headers

Packages declare one primary target named for the package, and a second target only where part of the same concern reaches its readers apart:
- Second targets enter for another library kind, or for declarations that build where their code cannot
- `<primary target>-abi` holds the headers of a package that need no SDK
- Link dependencies used by the target alone as `PRIVATE`, by consumers alone as `INTERFACE` and by both as `PUBLIC`
- For CMake config exports, include packages supplying link-only dependencies of static libraries in `package_dependencies`

| [INDEX] | [SMELL]                                                             | [REBUILD]                                                        |
| :-----: | :------------------------------------------------------------------ | :--------------------------------------------------------------- |
|  [01]   | C++ class, exception, or `std::` type in shared library exports     | C entries over fixed-width scalars, opaque handles, and a status |
|  [02]   | Composing package holding domain code                               | Code in the package owning its concern                           |
|  [03]   | Manifest globbing sibling folders (`file(GLOB ../*/*.h)`)           | Composer reads `HEADER_SET` of the targets it links              |
|  [04]   | Package split by file kind (headers in one, units in another)       | One package per concern, file sets separating roles              |
|  [05]   | Second target per file role no reader links apart (`-headers`)      | One target, file sets separating roles                           |
|  [06]   | Projects of one shared library reading each other's private headers | One package with a folder per subject                            |
|  [07]   | `PUBLIC` link only the implementation needs                         | `PRIVATE`                                                        |
|  [08]   | Hand-written `<Package>Config.cmake` or `Find` module               | Config `install(EXPORT)` or `install(PACKAGE_INFO)` writes       |

## [03]-[ENTRY_FILES]

C++ reads no file as a package root, so `CMakeLists.txt` roots each package and a source entry file exists only where a reader requires one:
- `CMakeLists.txt` declares targets and links
- `target_interface(<target>)` publishes each `.h` and `.metal` of the folder and the module map
- Carry changes to a public operation through its declaration, publication, and every consumer that exposes it
- Extensions decide each file's role, so a new header or kernel enters no list. Glob units and `.hxx` headers with `CONFIGURE_DEPENDS`
- Swift reads a package through one `module.modulemap` with `umbrella "."`, a `use` per module it includes and `export *`
- Name C++ headers `.hxx`, as Clang collects `.h`, `.hh` and `.hpp` below an umbrella. A map excludes a `.h` of another target alone
- Declarations state what each language takes from them, in the forms of [imports](#10-imports). Packages here hold no API notes
- Declare package-wide causes in `errors.hxx`. Keep operation-specific detail with the operation
- Declare each C status once in a public header. Packages sharing a status include its owner's header
- Templates reporting a caller's errors constrain the supplied type to the cases they use
- Executables hold `int main` alone in a `main` unit, decoding arguments, running the composed program once, and returning its outcome as exit status

| [INDEX] | [SMELL]                                                   | [REBUILD]                                       |
| :-----: | :-------------------------------------------------------- | :---------------------------------------------- |
|  [01]   | Header including every header of its package              | Consumers include each concept header they read |
|  [02]   | Aggregate `.metal` including every kernel source          | Each `.metal` in `kernels` compiling alone      |
|  [03]   | Module map outside the package it describes | Beside the package's manifest                   |
|  [04]   | Module map listing each header it covers                  | `umbrella "."` with `exclude header` rows       |
|  [05]   | Packages of one library repeating its status definitions  | One declaration in their shared interface       |

## [04]-[HEADERS]

Packages publish headers, which Objective-C++ units, Metal, Swift and binding generators read alike:
- Every `.h` is public and compiles alone as C, so it holds what a host language or another package reads
- Headers for shaders alone close their whole body behind `#ifdef __METAL_VERSION__`, includes too, and a C importer reads nothing from them
- `.hxx` headers only the package's own units include go in `private_headers`
- Put a header one file includes into that file
- Named C++ modules reach none of those readers, `package.cmake` installs no `CXX_MODULES` file set, and presets turn `CMAKE_CXX_SCAN_FOR_MODULES` off

## [05]-[FILES]

Extensions state the language of a file and the readers it serves:

| [INDEX] | [EXTENSION] | [HOLDS]                                                      | [READERS]                        |
| :-----: | :---------- | :----------------------------------------------------------- | :------------------------------- |
|  [01]   | `.h`        | C declarations, host and shader layouts, MSL operations      | Languages the header supports    |
|  [02]   | `.hxx`      | C++ declarations and templates, including ARC-managed fields | C++ or Objective-C++, per header |
|  [03]   | `.cpp`      | Portable C++ units                                           | Every compiler family            |
|  [04]   | `.mm`       | Objective-C++ units using both languages                     | Objective-C++ compiler           |
|  [05]   | `.m`        | Objective-C units, including C entries over frameworks       | Objective-C compiler             |
|  [06]   | `.metal`    | MSL entry points, with the operations one file uses          | Metal compiler                   |

- Headers declare one concept each, C headers included, and its units sit beside it under one stem (`<concept>.h` beside `<concept>.mm`)
- Include a sibling by filename and every other header as `<category>/<package>/<path>`, which resolves in the checkout and the installation
- Include the header of each name a file uses, in Metal sources too. Headers passing on another package's names mark that include `// IWYU pragma: export`
- Use `#import` for a header that declares Objective-C and `#include` for one C can read
- Put annotation macros between a member's name and its array bound (`planes MEANING("...")[6]`), as C rejects them after the bound
- Link the owning target before including headers from its interface file sets

| [INDEX] | [SMELL]                                                                   | [REBUILD]                                                 |
| :-----: | :------------------------------------------------------------------------ | :-------------------------------------------------------- |
|  [01]   | `.mm` unit needing only portable C++                                      | `.cpp` for portable code                                  |
|  [02]   | Relative include crossing packages (`"../../<package>/<file>.h"`)         | `<category>/<package>/<file>.h` after linking its package |
|  [03]   | Header declaring entries of many concepts, one unit per concept beside it | `<concept>.h` per concept beside its unit                 |

## [06]-[VISIBILITY]

Each declaration takes the narrowest scope its readers need, stated once by the mechanism owning that scope:

| [INDEX] | [READERS]                    | [MECHANISM]                                         |
| :-----: | :--------------------------- | :-------------------------------------------------- |
|  [01]   | One function                 | Lambda or local type inside it                      |
|  [02]   | Members of one type          | `private` members                                   |
|  [03]   | One unit                     | Unnamed namespace                                   |
|  [04]   | Units of one package         | `private_headers` file set                          |
|  [05]   | Packages linking this one    | Interface header file sets                          |
|  [06]   | Shaders alone                | Body closed behind `__METAL_VERSION__`              |
|  [07]   | Swift's Clang importer       | `documents` file set                                |
|  [08]   | Metal compilers of consumers | `kernels` file set                                  |
|  [09]   | Foreign runtimes             | Public C declarations and matching exported symbols |

- Module maps exclude what an importer cannot read, and `target_exports(<target> <prefix>)` hides every symbol without the prefix
- Helpers a header's templates share go to `private` static members of their type, as an unnamed namespace in a header copies into every unit
- C++ namespaces are `<category>::<package>`, or `<host>::<subject>` in a host's package (`rhino::widgets`)
- Keep shader overloads for C records at global scope beside the records so templates find them by argument-dependent lookup
- Subjects are the folders directly under such a package. Folders inside them, and inside any other package, add no segment
- Names no other file reads move into the file that uses them, and the operation above them offers what they did

| [INDEX] | [SMELL]                                                                     | [REBUILD]                                 |
| :-----: | :-------------------------------------------------------------------------- | :---------------------------------------- |
|  [01]   | `detail` namespace, `_` prefixed name, or `internal/` folder                | Narrowest mechanism in the table above    |
|  [02]   | `static` function or variable at C++ namespace scope                        | Unnamed namespace                         |
|  [03]   | Namespace naming the repository, or a segment per folder                    | `<category>::<package>`                   |
|  [04]   | Nested namespace collecting unrelated free functions (`helpers::`, `ops::`) | Each function in its concept's header     |
|  [05]   | Package including `private_headers` from outside its shared library         | Interface header set on the linked target |
|  [06]   | `using` declaration in a header                                             | Name spelled where it is read             |

## [07]-[FOLDERS]

Header, units, and kernels of one concept sit together in its domain folder, file sets in place of folders separating their roles. Package roots hold the manifest, module map and the package's primary concept:

| [INDEX] | [SMELL]                                                                | [REBUILD]                                              |
| :-----: | :--------------------------------------------------------------------- | :----------------------------------------------------- |
|  [01]   | Kind folder (`include/`, `src/`, `internal/`, `shaders/`, `kernels/`)  | Concept's folder holding each kind of its files        |
|  [02]   | Stage or `shared` folder beside domain folders (`compute/`, `render/`) | Domain folders, shared headers at their readers' level |
|  [03]   | Folder with one module                                                 | Module in the parent folder                            |
|  [04]   | Header beside the folder of its name (`<name>.h`, `<name>/`)           | Header in the folder, or the folder's subject          |

## [08]-[OBJECTIVE_C_AND_MSL]

Objective-C, Objective-C++, and MSL files sit in the package of their domain beside the C and C++ they share:
- Keep Objective-C syntax, typed SDK declarations, and ARC ownership available to Objective-C++ readers in `.hxx` and `.mm` files
- `.m` units define C declarations over Apple frameworks where no C++ takes part
- Shared host/shader layouts sit in freestanding C `.h` files with `static_assert` size, alignment, and `__builtin_offsetof` checks beside `.metal`
- Packages hold the kernels and MSL headers of their domain, which consumers compile into their own `.metallib` through the `kernels` file set
- Kernels sit in the package that links every other package they include
- `graphics/emulation` compiles `.metal` sources as C++ for a processor. Suites and products call its `target_metal_sources`
- `.metal` files hold one effect family each, in domain folders named for the effect (camera, color, patterns)
- One operation has one entry point. Direction, format, radius, pass and variant are function constants, template arguments or fields of its record
- Pass order belongs to the library that owns the operation and is data a caller encodes or schedules, written by portable C++ beside its record

| [INDEX] | [SMELL]                                                          | [REBUILD]                                 |
| :-----: | :--------------------------------------------------------------- | :---------------------------------------- |
|  [01]   | GPU code in a `metal` or `shaders` package apart from its domain | Package of the domain the kernels compute |
|  [02]   | `.metal` file mixing unrelated passes                            | One file per effect family                |
|  [03]   | Layout struct declared in MSL and again in C++                   | One C layout header both include          |

## [09]-[C_ABI]

C headers declare the interface used by foreign bindings:
- Keep every declaration a C reader sees valid in C. Name an SDK object's type under `__OBJC__` and give other readers the pointer
- Libraries open on the queue or session their caller owns, and share one status, error and pacing record
- Functions of a handle end on `_open` or `_create`, `_edit`, `_read` and `_destroy`
- Take pace by value with each call and memory in bytes, 0 leaving either to the library
- Long work reads `cancelled`, which any thread sets, and writes the `share` it finished, so no binding enters a callback
- Work recorded into a caller's commands returns one object holding what they use, which the caller releases once they end
- Decode ownership, extents, and tags at the entry. Reuse value records shared across readers
- Derive status and error detail from one outcome. Document which statuses supply a caller-owned error and how callers release it
- Declare each function in full in its C header. A runtime table lists only the names and derives each field from the declaration with `__typeof__(&function) _Nonnull`
- Compare the interface digest once with `<library>_interface_verify` before reading the table with `<library>_interface_read()`. Read and destroy handles through the table of the library that created them
- Keep the loaded image alive through the last native call, asynchronous completion and resource release

| [INDEX] | [SMELL]                                                         | [REBUILD]                                |
| :-----: | :-------------------------------------------------------------- | :--------------------------------------- |
|  [01]   | C++ in a public C header (namespaces, templates, `std::` types) | `.hxx` beside it, the C header keeping C |
|  [02]   | C entry holding domain logic                                    | C++ core the entry calls                 |
|  [03]   | Raw ownership or tags repeated through C++ cores                | Decoded values from the C entry          |
|  [04]   | Status and error detail classified independently                | One outcome with cause and context       |

### [09.1]-[HOST_APPLICATIONS]

Hosts bind their SDK to a main thread and close documents at any time. Native code of a host decides both once, for every entry:
- Lookups of a document, view or object refuse other threads. Wrap work that looks nothing up in one function with the same check
- Refuse a change or a drawing of a document that is closing, and keep reading it, as its listeners do until it is gone
- Name a view by what the caller holds: the serial number of a window, a document with a viewport's identity, or a pointer the host lent
- Send results of variable count through one receiver. A null receiver skips the list where a call also answers something else
- Hold a temporary change of the host (a pause, a held update) as one lease that restores it when its handle is released
- Share an event source or loop while anyone holds it, by a weak reference to the owner in use
- Open every callback table with `on`, `released` and `context`. Destroy what a host callback can still reach on the main thread

## [10]-[IMPORTS]

Swift, C#, Python and shaders read one C declaration, so each fact stands on it once. `data/parameters/parameter.h` declares the forms:

| [INDEX] | [FORM]                                                    | [STATES]                                         | [READ_AS]                                             |
| :-----: | :-------------------------------------------------------- | :----------------------------------------------- | :---------------------------------------------------- |
|  [01]   | `PRESET(<record>, <look>) = {...};`                       | Named value of a record                          | `<record>_<look>`, in Swift `<record>.<look>`         |
|  [02]   | `PRESETS(<record>, <look>) = {...};`                      | Named list of records                            | The same                                              |
|  [03]   | `CONSTANT <type> <name> = ...;`                           | Named number or vector                           | Global of that name                                   |
|  [04]   | `MEMBER(<record>, <name>(self:...:))` before a function   | Operation on a record                            | Method or `init` of the record in Swift               |
|  [05]   | `MEMBER(<record>, <name>)` after an enumerator            | Limit or count that belongs to a record          | Static member of the record in Swift                  |
|  [06]   | `PROPERTY(<record>, <name>)` before a function            | Value computed from one record                   | Property of the record in Swift                       |
|  [07]   | `typedef struct REFERENCE <object> <object>;`             | Opaque object, closed by the function named here | Class in Swift, pointer to its own type in C#, Python |
|  [08]   | `SENDABLE` after `REFERENCE`                              | Object any thread may use                        | `Sendable` class                                      |
|  [09]   | `typedef struct EQUATABLE <record> {`                     | Record callers compare                           | `Equatable` in Swift                                  |
|  [10]   | `MEANING("...")`, `PARAMETER(...)` and others with words  | What a member is for                             | `[Description]` of a public C# record, the listing    |

- Presets open with their record's name, as enumerators open with their enum's, and a look opens with a letter
- Members carry at most one annotation with words, as C# refuses a second description
- Names keep their C spelling in every language. Rename the declaration where one language wants a better word
- Leave out `SENDABLE` where the header says one thread at a time uses the object
- Headers Apple systems alone read can count elements with `__counted_by` and mark a borrow `__noescape`, as other compilers lack `<ptrcheck.h>`. Swift then takes a `Span`
- Accept a null address for an empty buffer, as an empty `Span` can have no address
- Close an enum on its declaration with `__attribute__((enum_extensibility(closed)))` when its producer guarantees every case. Preserve unknown values of any other
- Function pointers in a table can lose the bounds and ownership the importer derives from a declaration
- Exported functions take numbers, packed vectors, records and pointers. C# and Python cannot pass a `simd_*` value

```c
MEANING("Same shape at another size") MEMBER(pixel_extent, scaled(self:by:)) static inline pixel_extent pixel_extent_scaled(const pixel_extent extent, const float factor) {
    const pixel_extent scaled = {extent.width * factor, extent.height * factor};
    return scaled;
}
```

`self:` marks the receiver, so Swift calls `extent.scaled(by: factor)`, and the linker still resolves `pixel_extent_scaled`.

C# also runs `static inline` bodies of a set with `Bodies="true"`, translated by ClangSharp. Write them in the C both compile:
- Choose between two truths with `&&` and `||`, as `?:` over them tests a number in C# (`(a && b) || (!a && c)`)
- Give a local array its values where it is declared, and flatten an array of arrays
- Take a new name in the outer scope for one an inner scope before it used
- Read a lane of a packed vector by name (`base.w`), as a binding generator sees a record where `[3]` has no meaning
- Declare a pointer where the address of an element is taken. Name a value before reading one of its members
- End a function on a result every path reaches, as C# never trusts a `switch` over an enum to be complete
- Call `__builtin_<name>f`, or `PRECISE(<name>)` in code a shader shares. A new function takes a row under `Function Bodies` in `ClangSharp.targets`
- Close code over `simd_*` operators behind `#if __STDC_HOSTED__ || defined(__METAL_VERSION__)`

## [11]-[NAMES]

Names derive from the path, `<library>` being the package folder's name, or the category's for a composing package, and `<Library>` its form in each name's casing:

| [INDEX] | [NAME]                                 | [FORM]                                                                                |
| :-----: | :------------------------------------- | :------------------------------------------------------------------------------------ |
|  [01]   | Category                               | Field term in kebab case, one across languages, `_` for `-` in namespaces and modules |
|  [02]   | Package, domain folder                 | Field noun in `snake_case`, no parent's word                                          |
|  [03]   | File                                   | Concept it holds in `snake_case`, other than its folder's name                        |
|  [04]   | Installed project, primary target      | `<prefix>-<package>`, unique across Nx projects of every language                     |
|  [05]   | Composing project, shared library      | `<prefix>-<category>`                                                                 |
|  [06]   | Second target                          | `<primary target>-<part>` (`-abi`), never a kind of file                              |
|  [07]   | Imported target                        | `<project>::<target>`                                                                 |
|  [08]   | Namespace                              | `<category>::<package>`, `<host>::<subject>` in a host package                        |
|  [09]   | Clang module                           | `<Library>Layout` for shader layouts, `<Library>` otherwise                           |
|  [10]   | Package-wide error type                | `<Library>_error` in `errors.hxx`, a case per cause a caller handles apart            |
|  [11]   | C record, enum, entry, MSL entry point | `<package word>_<name>`, never a mechanism (`metal_`, `shader_`)                      |

- `<prefix>` is the owner's identity in CMake package and target names
- Package words are singular nouns (`vector_contours`, `material_kiln`). Unprefixed names meet a caller's own, in C and in one `.metallib`
- Packages publish one Clang module, named for the package whichever of its targets holds the map
- Composing package folders name the concept they hold (the library's session and lifecycle), as a folder named for the category repeats it
- Types a C reader sees are `snake_case` (`material_kiln`), and types C++ or shaders alone read are `Leading_upper` (`Surface_state`)
- Template parameters are `PascalCase` and macros `UPPER_CASE`. Types take no `_t` suffix, as POSIX reserves it
- C enumerators open with their enum's name (`rhino_status_done`), presets with their record's (`shading_conductor_gold`), and C functions that act end on a verb (`rhino_font_metrics_read`)
- Flag enums end on `_flags` with `__attribute__((flag_enum))`, which binds as `[Flags]` in C# and an option set in Swift
- Objective-C classes and protocols open with 3 or more capitals. SDK names and overrides keep their spelling
- Use [Naming](../Naming.md) for the casing every language shares

| [INDEX] | [SMELL]                                                           | [REBUILD]            |
| :-----: | :---------------------------------------------------------------- | :------------------- |
|  [01]   | Repository word in a folder, file, or MSL function                | Concept name         |
|  [02]   | Package-wide cause named only `Error` or `Status`                 | `<Library>_error`    |
|  [03]   | Target naming a kind of file (`-shaders`, `-layouts`, `-headers`) | `<prefix>-<package>` |

## [12]-[ENFORCEMENT]

| [INDEX] | [CHECK]                             | [REFUSES]                                             | [SOURCE]                   |
| :-----: | :---------------------------------- | :---------------------------------------------------- | :------------------------- |
|  [01]   | `CMAKE_LINK_LIBRARIES_ONLY_TARGETS` | Link items naming a library in place of a target      | Root `CMakeLists.txt`      |
|  [02]   | Header units                        | Headers failing alone, C++ in `.h` files              | `package.cmake` lint trees |
|  [03]   | Package consumer suite              | Mach-O exports differing from C declarations          | `exports.cmake`            |
|  [04]   | `misc-include-cleaner`              | Unused includes, names reached through another header | `.clang-tidy`              |
|  [05]   | `misc-header-include-cycle`         | Include cycles                                        | `.clang-tidy`              |
|  [06]   | `misc-use-internal-linkage`         | External linkage on declarations no header declares   | `.clang-tidy`              |
|  [07]   | `misc-use-anonymous-namespace`      | `static` at namespace scope                           | `.clang-tidy`              |
|  [08]   | `google-global-names-in-headers`    | `using` declarations in headers                       | `.clang-tidy`              |
