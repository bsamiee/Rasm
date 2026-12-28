# [SWIFT]

Division of Swift code into categories, modules, files, and folders, with the shader sources and companion targets each module holds.

Use [API design](../API.md) for what callers need from a module, [File organization](../FileOrganization.md) for rules every language shares, and [Swift](../Swift.md) for manifests, settings, and Metal compilation.

## [01]-[CATEGORIES]

Library paths read `libs/swift/<category>/<Module>/`, and a category is a folder SwiftPM never reads, grouping modules of one field outside every name and import:
- Modules join the category of their concept's field, whatever target kind SwiftPM declares them as
- Platform terms (`macos`) name a category for modules driving that platform's own services (window server, desktop spaces, app hosting)
- Modules of a portable concern (files, processes, concurrency) take their field category, whatever platform API they call

| [INDEX] | [SMELL]                                      | [REBUILD]                                 |
| :-----: | :------------------------------------------- | :---------------------------------------- |
|  [01]   | Platform category holding a portable concern | Module moves to the category of its field |

## [02]-[MODULES]

SwiftPM products assemble targets for clients. Each library module owns an importable SDK surface and keeps its implementation in the same module.
- Split a module when clients need an independently useful layer or a separate linkage, framework, or host dependency
- Publish client-facing libraries, plugins, and each C module a public signature names as products
- Keep macro implementations, plugin executables, and native targets behind an implementation as dependencies
- Keep one target for Swift and native implementation of one API when SwiftPM supports mixed sources
- Give independently consumed native layouts their own module
- Give a dynamic library for a foreign host its own package, depending inward on library products

| [INDEX] | [SMELL]                                              | [REBUILD]                                                             |
| :-----: | :--------------------------------------------------- | :-------------------------------------------------------------------- |
|  [01]   | Module reading another's `package` members wholesale | One concept split: modules merge, or the read part becomes public API |
|  [02]   | Value module importing a UI framework for one view   | View moves to the dependency-split module beside it                   |

## [03]-[ENTRY_FILES]

Modules have no entry file: the compiler reads every source of a target folder into one namespace, `import <Module>` exposes its `public` declarations, and no file lists, gathers, or forwards that API:
- Give each operation one entry point on its owning type. Platform adapters call that operation directly and own the host lifecycle
- Use typed options for variants of one operation. Use a protocol when clients can supply an implementation through its public requirements
- Modules are the namespace and nested types state ownership, so type names carry no family prefix
- Caseless `enum` types hold members an attribute requires (`@resultBuilder`) or none (a phantom stage type)
- Modules expose their own `public` declarations alone, as `@_exported import` turns a module into a barrel of another's API
- Executable and plugin targets hold one `@main` type in a file of its name, as `main.swift` runs top-level statements in file order
- Macro targets hold one `@main` `CompilerPlugin` listing every macro type, and each `public macro` sits beside the type its expansion serves
- Multi-file apps exclude `@main` into the app project for test imports; single-file headless apps keep `@main` in their library target
- Expose independent dimensions, timings, and limits as typed inputs with usable defaults, options changed together as one value
- Views take data, bindings, and content in `init`. Appearance and behavior a parent can set come from modifiers and environment values

| [INDEX] | [SMELL]                                                 | [REBUILD]                                                        |
| :-----: | :------------------------------------------------------ | :--------------------------------------------------------------- |
|  [01]   | Module-named file of constants, re-exports, or helpers  | Each declaration moves to the file of its reader                 |
|  [02]   | Caseless `enum` of static functions (`enum Geometry`)   | Methods of their receiver type, or a struct of shared parameters |
|  [03]   | Family prefix as a namespace (`ImageCrop`, `ImageBlur`) | Nested types of the type owning the family                       |
|  [04]   | Role-named entry file (`plugin.swift`, `main.swift`)    | `@main` type in a file of its name                               |
|  [05]   | Type, overload, or factory per variant of one concept   | One operation with typed options or a shared protocol            |
|  [06]   | `@_exported import` of a dependency                     | Clients import that module themselves                            |
|  [07]   | Initializer taking an argument per option               | Options value, view modifier, or environment value               |
|  [08]   | Second initializer repeating a parameter list           | One initializer over the value that differs                      |

## [04]-[VISIBILITY]

Access levels draw each module's API at the narrowest level reaching its readers:
- `internal` is the default and takes no keyword
- `private` marks members their declaring type and its extensions in one file read, as one file holds one concept
- `package` marks declarations used by sibling modules with the same package identity
- App library targets read libraries through `public` API alone, as an outside app reaches nothing more
- `public` marks the SDK contract, each public type declaring the `init` clients call, as memberwise ones stay `internal`
- `open` marks a class whose contract is subclassing by clients
- Suites reach `internal` members through `@testable import`, so no declaration widens for a test
- Import each module where its declarations are used. Match import access to the widest signature that names its types
- Keep native implementation details and private frameworks internal. Expose SDK types directly when their semantics belong in the client contract
- Dynamic member lookup can leave an internal member's name reachable, returning the raw host value. Publish the member applying library semantics

| [INDEX] | [SMELL]                                                   | [REBUILD]                                                |
| :-----: | :-------------------------------------------------------- | :------------------------------------------------------- |
|  [01]   | `@_spi`, `@_implementationOnly`                           | `package`, `internal` import                             |
|  [02]   | `fileprivate` member a sibling type of its file reads     | `private`, the reading type nested in its owner          |
|  [03]   | `public` member outside the client contract (step, cache) | `internal`, or `package` when a sibling module reads it  |
|  [04]   | ABI record exposed through a Swift convenience API        | Internal layout with a domain value at the call boundary |
|  [05]   | Declaration widened to `package` for a suite              | `@testable import` in the suite                          |
|  [06]   | App target reading a library's `package` member           | `public` API an outside app calls alike                  |

## [05]-[FILES]

Name files for the types or domain operations they own. Keep shared invariants and their implementation together.
- Keep a type's conformances and extensions with its declaration. Split independent behavior where it owns a lifetime, resource, or operation
- Extensions of another module's type sit in the file of the concept reading them, `private` where that file alone reads them
- Extensions forming the module's own public API on another module's type sit in one file named for that type

| [INDEX] | [SMELL]                                                                 | [REBUILD]                                    |
| :-----: | :---------------------------------------------------------------------- | :------------------------------------------- |
|  [01]   | Conformance or helper file (`Comparable.swift`, `<Type>+Codable.swift`) | Members move to the file of their type       |
|  [02]   | File gathering unrelated public types (`Shapes.swift`)                  | Files named for their independent operations |
|  [03]   | Foreign-type file holding members one other file reads                  | Members move into that file as `private`     |

## [06]-[FOLDERS]

Folders inside a target change no name, access level, or import, as every file joins one module namespace, so folders serve readers alone:
- Place the library entry type at target root and its independent domains in subfolders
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

Swift-owned Metal sources sit in their module's `Metal/` folder. Load `default.metallib` from `Bundle.module` in the module that builds it.

- Headers sit at the deepest `Metal/` level holding every source including them, and a domain of sibling sources takes a subfolder
- `Metal/` subfolders take the `snake_case` form of the Swift domain folder dispatching their sources (`Viewport/`, `viewport/`)
- Structures Swift and MSL share sit once in a C header module with `static_assert` size, alignment, and offset checks on both sides
- Keep shared MSL operations with their native owner and publish them as MSL headers. Expose host declarations through the Clang module map
- Keep native kernels in their CMake package and reach them through a C or `.systemLibrary` target
- Keep exported shader symbols unique within each metallib. Select them from typed operations at the dispatch boundary

| [INDEX] | [SMELL]                                                      | [REBUILD]                                              |
| :-----: | :----------------------------------------------------------- | :----------------------------------------------------- |
|  [01]   | Feature-owned shader in a lower-level module                 | Shader moves to the feature module                     |
|  [02]   | `.metal` source beside the folder of its domain              | Source joins that folder                               |
|  [03]   | Stage or drawer folder (`compute/`, `render/`, `shared/`)    | Domain folders, shared headers at their readers' level |
|  [04]   | Layout struct declared in Swift and again in MSL             | One C header both import                               |
|  [05]   | Copy of a C++ package's shader or header under `libs/swift/` | Target declared at the package's path                  |

## [08]-[COMPANION_TARGETS]

Targets SwiftPM declares by kind serve library modules and sit in the category of the field they serve:
- A compiled Clang target publishes `include/` by default. Set `publicHeadersPath` when public headers already have a common root. Keep private headers outside the exported set
- A `.systemLibrary` target starts at the folder containing `module.modulemap`. Its headers describe existing declarations. The module map alone supplies no implementation
- Platform symbols no SDK module exports take one header-only `.systemLibrary` per platform, so its clients link no private framework
- Private framework calls share one weak-linked Objective-C++ `<Platform>SPI` target (`include/module.modulemap` and `.apinotes`), kept `internal`
- Modules declaring macros take one `.macro` target in their category folder, as each macro target builds an executable linking swift-syntax
- Macros more than one module expands sit in the lowest module they all import, so one macro target serves them
- Build tool plugins and their executables sit in the field category of the sources they compile, one plugin serving every module holding them
- Swift functions a foreign host calls sit in one module per dynamic library the host loads, published as a `.dynamic` product
- Dynamic library modules import their C header from a C module beside them, so `@implementation` checks each prototype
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

Put typed failures with their owning operation. Reuse a failure type when callers have the same recovery choices, and declare common context once.
- Use `swift:coding` for typed failure design and host error conversion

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
- Domain folders take no word of their module, as the module already names their field
- Acronyms take one case by position (`utf8Bytes`, `URLFinder`, `isASCII`), and imported C fields, labels and key paths keep their names
- Flags are an `OptionSet`, empty as `[]`. A `none` case names a state of its own, spelled `Overlay.none` where `.none` could mean `Optional.none`

| [INDEX] | [SMELL]                                                                           | [REBUILD]                         |
| :-----: | :-------------------------------------------------------------------------------- | :-------------------------------- |
|  [01]   | Module or error sharing a dependency's or SDK's name (`Logging`, `EncodingError`) | Field term no dependency declares |

## [11]-[ENFORCEMENT]

| [INDEX] | [CHECK]                         | [REFUSES]                                             | [SOURCE]                            |
| :-----: | :------------------------------ | :---------------------------------------------------- | :---------------------------------- |
|  [01]   | `InternalImportsByDefault`      | Public signatures naming an internally imported type  | `swiftSettings` in `Package.swift`  |
|  [02]   | `MemberImportVisibility`        | Members of modules a file leaves unimported           | `swiftSettings` in `Package.swift`  |
|  [03]   | `no-leading-underscore`         | `_`-prefixed Swift declarations outside SDK witnesses | `tools/ast-grep/rules/swift/`       |
|  [04]   | `no-reexported-import`          | `@_exported import`                                   | `tools/ast-grep/rules/swift/`       |
|  [05]   | `no-type-alias-swift`           | `typealias` renaming a type                           | `tools/ast-grep/rules/swift/`       |
|  [06]   | `no-module-alias`               | SwiftPM package and module remapping                  | `tools/ast-grep/rules/swift/`       |
|  [07]   | `no-main-bundle-shader-library` | `ShaderLibrary.default` in a library module           | `tools/ast-grep/rules/swift/metal/` |
|  [08]   | `packageAccess: false`          | App targets reading a library's `package` members     | App rows in `Package.swift`         |
