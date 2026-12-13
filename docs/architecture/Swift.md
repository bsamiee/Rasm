# [SWIFT]

Division of Swift code into categories, modules, files, and folders, with the shader sources and companion targets each module holds.

Use [File organization](../FileOrganization.md) for rules every language shares, and [Swift](../Swift.md) for manifests, settings, and Metal compilation.

## [01]-[CATEGORIES]

Library paths read `libs/swift/<category>/<Module>/`, and a category is a folder SwiftPM never reads, grouping modules of one field outside every name and import:
- Modules join the category of their concept's field, whatever target kind SwiftPM declares them as
- Platform terms (`macos`) name a category for modules driving that platform's own services (window server, desktop spaces, app hosting)
- Modules of a portable concern (files, processes, concurrency) take their field category, whatever platform API they call

| [INDEX] | [SMELL]                                      | [REBUILD]                                 |
| :-----: | :------------------------------------------- | :---------------------------------------- |
|  [01]   | Platform category holding a portable concern | Module moves to the category of its field |

## [02]-[MODULES]

SwiftPM compiles each target into one module, one namespace behind one `import`, and one root package holds every library target, so modules are the packages that draw each SDK boundary:
- Second targets enter where SwiftPM or linkage requires one: C-family sources, a macro, a build tool plugin, an executable, a dynamic library
- Second Swift modules enter where a dependency stack (UI framework, private framework, heavy remote package) would reach clients never calling it
- Products publish each module a client outside the package imports (package, app project) as a library of its name, and each build tool plugin
- Macro, plugin executable, and C targets publish no product, as clients reach them through the module depending on them

| [INDEX] | [SMELL]                                              | [REBUILD]                                                             |
| :-----: | :--------------------------------------------------- | :-------------------------------------------------------------------- |
|  [01]   | Module reading another's `package` members wholesale | One concept split: modules merge, or the read part becomes public API |
|  [02]   | Value module importing a UI framework for one view   | View moves to the dependency-split module beside it                   |

## [03]-[ENTRY_FILES]

Modules have no entry file: the compiler reads every source of a target folder into one namespace, `import <Module>` exposes its `public` declarations, and no file lists, gathers, or forwards that API:
- Engine and client modules enter through one root type named for their concern, and modules of independent concepts through each concept's type
- Variants of one concept are constrained static members of its protocol (`.bordered`) passed to one generic `init` or modifier
- Modules are the namespace and nested types state ownership, so type names carry no family prefix
- Caseless `enum` types hold members an attribute requires (`@resultBuilder`) or none (a phantom stage type)
- Modules expose their own `public` declarations alone, as `@_exported import` turns a module into a barrel of another's API
- Executable and plugin targets hold one `@main` type in a file of its name, as `main.swift` runs top-level statements in file order
- Macro targets hold one `@main` `CompilerPlugin` listing every macro type, and each `public macro` sits beside the type its expansion serves
- App products with tests keep their `@main` type in the app project, excluded from the app's library target holding every other source, while single-file headless apps keep `@main` in their library target so workspace builds check them
- Library views, panels, and engines parameterize visual tokens, dimensions, timings, and limits through typed options structs or `@Entry` environment values with platform HIG defaults, leaving product styling to app composition roots

| [INDEX] | [SMELL]                                                 | [REBUILD]                                                        |
| :-----: | :------------------------------------------------------ | :--------------------------------------------------------------- |
|  [01]   | Module-named file of constants, re-exports, or helpers  | Each declaration moves to the file of its reader                 |
|  [02]   | Caseless `enum` of static functions (`enum Geometry`)   | Methods of their receiver type, or a struct of shared parameters |
|  [03]   | Family prefix as a namespace (`ImageCrop`, `ImageBlur`) | Nested types of the type owning the family                       |
|  [04]   | Role-named entry file (`plugin.swift`, `main.swift`)    | `@main` type in a file of its name                               |
|  [05]   | Type, overload, or factory per variant of one concept   | Constrained static member per variant on one generic entry       |
|  [06]   | `@_exported import` of a dependency                     | Clients import that module themselves                            |

## [04]-[VISIBILITY]

Access levels draw each module's API at the narrowest level reaching its readers:
- `internal` is the default and takes no keyword
- `private` marks members their declaring type and its extensions in one file read, as one file holds one concept
- `package` marks declarations sibling modules read, reaching every target `Package.swift` declares and no outside package
- App library targets read libraries through `public` API alone, as an outside app reaches nothing more
- `public` marks the SDK contract, each public type declaring the `init` clients call, as memberwise ones stay `internal`
- `open` marks a class whose contract is subclassing by clients
- Suites reach `internal` members through `@testable import`, so no declaration widens for a test
- Imports stay `internal`, widening to `package import` or `public import` where a signature of that level names the imported module's types
- C and private framework modules stay behind an `internal` import, Swift values wrapping their types out of every public interface

| [INDEX] | [SMELL]                                                   | [REBUILD]                                               |
| :-----: | :-------------------------------------------------------- | :------------------------------------------------------ |
|  [01]   | `@_spi`, `@_implementationOnly`                           | `package`, `internal` import                            |
|  [02]   | `fileprivate` member a sibling type of its file reads     | `private`, the reading type nested in its owner         |
|  [03]   | `public` member outside the client contract (step, cache) | `internal`, or `package` when a sibling module reads it |
|  [04]   | `public import` of a C module                             | `internal` import, Swift values wrapping its types      |
|  [05]   | Declaration widened to `package` for a suite              | `@testable import` in the suite                         |
|  [06]   | App target reading a library's `package` member           | `public` API an outside app calls alike                 |

## [05]-[FILES]

Files hold one primary type, named for it, with its extensions, conformances, and nested types:
- Conformances and extensions of a module's own type sit in that type's file
- Extensions of another module's type sit in the file of the concept reading them, `private` where that file alone reads them
- Extensions forming the module's own public API on another module's type sit in one file named for that type

| [INDEX] | [SMELL]                                                                 | [REBUILD]                                           |
| :-----: | :---------------------------------------------------------------------- | :-------------------------------------------------- |
|  [01]   | Conformance or helper file (`Comparable.swift`, `<Type>+Codable.swift`) | Members move to the file of their type              |
|  [02]   | File named for none of its public types (`Shapes.swift`)                | File per public type, or one generic type over them |
|  [03]   | Foreign-type file holding members one other file reads                  | Members move into that file as `private`            |

## [06]-[FOLDERS]

Folders inside a target change no name, access level, or import, as every file joins one module namespace, so folders serve readers alone:
- Target root holds the error file and the root type
- File names stay unique across a module's folders, as SwiftPM refuses 2 sources of one name in a module
- `include/` and `Metal/` are the folders SwiftPM and the shader build read, and targets hold no `Sources/` folder
- Doubles a client's tests use are module types named for what they are (`InMemory<Concept>`)
- Resources sit at their readers' level, `.xcstrings` and `.xcassets` with no manifest row, other types under one `.process` or `.copy` row

| [INDEX] | [SMELL]                                                              | [REBUILD]                                                |
| :-----: | :------------------------------------------------------------------- | :------------------------------------------------------- |
|  [01]   | File beside a folder of its stem (`Overlay.swift` beside `Overlay/`) | File moves into the folder its parts fill                |
|  [02]   | `Shaders/` folder of library loading and dispatch                    | Loading at root, dispatch in its feature's domain folder |
|  [03]   | `Resources/` folder                                                  | Each resource at the level of its readers                |

## [07]-[SHADERS]

Metal sources sit in the `Metal/` folder of the module whose Swift encodes their dispatch, and that module loads their `default.metallib` from `Bundle.module`, as the main bundle's default library holds no library module's shaders:
- Headers sit at the deepest `Metal/` level holding every source including them, and a domain of sibling sources takes a subfolder
- `Metal/` subfolders take the `snake_case` form of the Swift domain folder dispatching their sources (`Viewport/`, `viewport/`)
- Structures Swift and MSL share sit once in a C header module both import, with `static_assert` size, alignment, and offset checks compiled on both sides
- Shaders and headers a C++ package owns stay at its path and reach Swift through a `.systemLibrary` or C target declared there, taking `clang-tidy` checks from that CMake project alone
- Metallibs link every source of their module and of its direct C dependencies, so entry point names stay unique across them

| [INDEX] | [SMELL]                                                      | [REBUILD]                                              |
| :-----: | :----------------------------------------------------------- | :----------------------------------------------------- |
|  [01]   | Feature shaders in an engine module another one dispatches   | Shader moves to the module dispatching it              |
|  [02]   | `.metal` source beside the folder of its domain              | Source joins that folder                               |
|  [03]   | Stage or drawer folder (`compute/`, `render/`, `shared/`)    | Domain folders, shared headers at their readers' level |
|  [04]   | Layout struct declared in Swift and again in MSL             | One C header both import                               |
|  [05]   | Copy of a C++ package's shader or header under `libs/swift/` | Target declared at the package's path                  |

## [08]-[COMPANION_TARGETS]

Targets SwiftPM declares by kind serve library modules and sit in the category of the field they serve:
- C-family targets hold sources at target root, and public headers, `module.modulemap`, and `.apinotes` in `include/`, which SwiftPM reads by default
- Header-only C modules are `.systemLibrary` targets at their module map's folder
- Platform symbols no SDK module exports take one header-only `.systemLibrary` per platform, so its clients link no private framework
- Private framework calls share one Objective-C++ `<Platform>SPI` target (`include/module.modulemap` and `<Platform>SPI.apinotes`) weak-linking each framework, kept behind `internal import` by its Swift wrapper module
- Modules declaring macros take one `.macro` target in their category folder, as each macro target builds an executable linking swift-syntax
- Macros more than one module expands sit in the lowest module they all import, so one macro target serves them
- Build tool plugins and their executables sit in the field category of the sources they compile, one plugin serving every module holding them
- Swift functions a foreign host calls carry `@c` in one module per dynamic library the host loads, published as a `.dynamic` product
- Dynamic library modules import their C header from a C module beside them, so `@c @implementation` checks each prototype
- Syntax helpers of a macro target and tool code of a plugin stay `internal` to their target, with no support target beside them

| [INDEX] | [SMELL]                                                            | [REBUILD]                                                    |
| :-----: | :----------------------------------------------------------------- | :----------------------------------------------------------- |
|  [01]   | Macro targets split by role or concern, or a `MacroSupport` target | One macro target per declaring module, helpers `internal`    |
|  [02]   | Private framework declarations split across targets per framework  | One target declaring every private framework call            |
|  [03]   | Plugin and its tool in a kind category (`plugins/<Name>Plugin`)    | Both in the category of the field whose sources they compile |
|  [04]   | Clang target with `src/`, or public headers at root                | Sources at root, headers and module map in `include/`        |
|  [05]   | C target compiling a placeholder source to exist                   | `.systemLibrary` over the module map                         |
|  [06]   | `@c` exports spread over modules one host loads                    | One dynamic library module holding them                      |

## [09]-[ERRORS]

Each module with a failure of its own declares one error type in a file of its name at target root, over a reason enum of typed cases:
- Error shapes every module shares (a protocol, `public macro` lines) form a domain of the lowest module all import for its own concern
- Modules with no such shared import declare their error whole, as a module made to hold error shapes is a drawer
- Use `swift:coding` for reason cases and host failure conversion

## [10]-[NAMES]

Names take their field's term, casing from `docs/Naming.md`, and the form below:

| [INDEX] | [NAME]                                | [FORM]                                                                                     |
| :-----: | :------------------------------------ | :----------------------------------------------------------------------------------------- |
|  [01]   | Category                              | Lowercase kebab-case field term, one across languages                                      |
|  [02]   | Module, its target, folder, product   | UpperCamelCase field term, no category word or repository prefix                           |
|  [03]   | Dependency-split module               | `<Module>` with the layer it adds (`<Module>UI`)                                           |
|  [04]   | Domain folder                         | UpperCamelCase plural for like concepts (`Overlays`), mass noun for an activity (`Motion`) |
|  [05]   | File                                  | `<Type>.swift` of its primary type, or of the foreign type it extends                      |
|  [06]   | Error                                 | `<Concept>Error`, module's concept in singular (`FileError` in `Files`), no SDK type name  |
|  [07]   | Macro target                          | `<Module>Macros` of the module declaring its macros                                        |
|  [08]   | Build tool plugin, its executable     | Artifact the plugin writes, operation the executable runs                                  |
|  [09]   | C module of a library or platform     | `C<Library>` or `C<Platform>` of the declarations it holds                                 |
|  [10]   | Objective-C++ module of private calls | `<Platform>SPI`                                                                            |
|  [11]   | C module of shared layouts            | `<Concept>Layout` of the structures it declares                                            |
|  [12]   | C module of `@c` exports              | `<Module>ABI` of the dynamic library it declares                                           |
|  [13]   | Folder and source inside `Metal/`     | `snake_case` field term                                                                    |
|  [14]   | MSL entry point                       | `<package>_<kernel>` of the module or package owning its source                            |

- Module names stay unique across the package graph and SDK frameworks, as SwiftPM refuses 2 modules of one name and a module shadows an SDK one
- Module names differ from every type they hold, as `<Module>.<Member>` resolves inside a type of the module's name
- Domain folders take no word of their module, no kind, and no catch-all, as the module already names their field

| [INDEX] | [SMELL]                                                                           | [REBUILD]                          |
| :-----: | :-------------------------------------------------------------------------------- | :--------------------------------- |
|  [01]   | Module or error sharing a dependency's or SDK's name (`Logging`, `EncodingError`) | Field term no dependency declares  |
|  [02]   | Adjective domain folder (`Procedural/`)                                           | Noun the field names the domain by |

## [11]-[ENFORCEMENT]

| [INDEX] | [CHECK]                            | [REFUSES]                                             | [SOURCE]                             |
| :-----: | :--------------------------------- | :---------------------------------------------------- | :----------------------------------- |
|  [01]   | `InternalImportsByDefault`         | Public signatures naming an internally imported type  | `swiftSettings` in `Package.swift`   |
|  [02]   | `MemberImportVisibility`           | Members of modules a file leaves unimported           | `swiftSettings` in `Package.swift`   |
|  [03]   | `no-leading-underscore`            | `_`-prefixed Swift declarations outside SDK witnesses | `tools/ast-grep/rules/swift/syntax/` |
|  [04]   | `no-reexported-import`             | `@_exported import`                                   | `tools/ast-grep/rules/swift/syntax/` |
|  [05]   | `no-typealias`                     | `typealias` renaming a type                           | `tools/ast-grep/rules/swift/syntax/` |
|  [06]   | `no-shader-library-default-in-lib` | `ShaderLibrary.default` in a library module           | `tools/ast-grep/rules/swift/metal/`  |
