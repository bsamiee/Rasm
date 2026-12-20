# [FILE_ORGANIZATION]

Code divides into categories, packages, modules, and folders by rules every language shares, and each source file into sections and member groups. Language guides apply these rules through their own module system and practice.

## [01]-[TERMS]

Guides name each level by their language's word, mapped to one shared term:

| [INDEX] | [LANGUAGE] | [PACKAGE]                  | [MODULE]              | [ENTRY_FILE]                    | [EXPORT]                        |
| :-----: | :--------- | :------------------------- | :-------------------- | :------------------------------ | :------------------------------ |
|  [01]   | TypeScript | `pnpm` workspace member    | `.ts` file            | None, `exports` map             | Subpath's named exports         |
|  [02]   | Rust       | Cargo package with targets | Module in a crate     | Target root in `Cargo.toml`     | Public module or item           |
|  [03]   | Python     | `uv` workspace member      | `.py` file            | `__init__.py`                   | `__all__` name                  |
|  [04]   | Swift      | Library target, one module | `.swift` file         | None                            | `public` declaration            |
|  [05]   | C#         | Assembly                   | `.cs` file            | Project file                    | `public` type                   |
|  [06]   | C++        | CMake project              | Header with its units | `CMakeLists.txt`, `module.cppm` | `HEADERS` header, `export` item |

- Products are packages under `products/` composing libraries into a program, plug-in, extension, or app
- Product paths read `products/<category>/<family>/<product>`, a family folder grouping products of one host tool (`nx`, `oxlint`, `roslyn`)
- Family folders hold no manifest or source, so a second product joins beside the first
- Repository checks read `tools/<checker>`, and checker products an outside project could load read `products/developer/<host>/<product>`

## [02]-[CATEGORIES]

Library paths read `libs/<language>/<category>/<package>/<domain>/<module>`, each level naming one thing:
- Categories take the term practitioners use for a field, one term across every language, and hold package folders with no manifest or source
- Packages join the narrowest category whose field contains their own, and a package of a field no category contains opens that field's category
- Fields nested in a category rise to their own once they hold packages practitioners name apart from the parent field (typography out of graphics)
- Host API packages group under their host. A host with its own interpreter and workspace can group its packages by field at `<language>/<host>/<category>/<package>`
- Platforms holding many host applications take one group level, `<platform>/<set>/<package>`, each set named by the platform's own term
- Package folders take the concept word alone, as the category states the field

| [INDEX] | [SMELL]                                                                  | [REBUILD]                                            |
| :-----: | :----------------------------------------------------------------------- | :--------------------------------------------------- |
|  [01]   | Category named for a mechanism (`runtime`, `core`, `shared`, `services`) | Each package moves to the field it serves            |
|  [02]   | Category as a drawer (`data` of records, faults, and codecs)             | Packages move to their fields, `data` holding stores |
|  [03]   | Category gathering packages by kind (`macros`, `plugins`)                | Each package joins the field it serves               |
|  [04]   | Category holding unrelated fields                                        | Packages move to their fields, a nested field rises  |
|  [05]   | Package folder repeating its category (`<category>/<category>`)          | Folder takes the concept word                        |
|  [06]   | Packages of one field spread over categories                             | One category holding the field's packages            |
|  [07]   | Category of one package whose field another category contains            | Package joins that category                          |
|  [08]   | Manifest or source in a category folder                                  | Code moves into a package of its field               |

## [03]-[PACKAGES]

Packages hold one whole concern of their field as an SDK an outside project could consume:
- Packages hold capability, and values one consumer chooses (sizes, styles, labels, paths, theme seeds, product facts) are parameters with defaults
- Products hold content, configuration, and composition, and a tool running on its own is a product
- Capability a second product would need sits in its field's package on first write
- Libraries depend on libraries alone and products on libraries, so no library names a product and no product reads another
- Packages grow deep, and one consumer's reach splits none
- Parts serving another field's concern move to that field's package, and siblings splitting one concern merge
- Dependencies some consumers never load stay behind the package's own confinement mechanism where the language has one (feature, extra, subpath)
- Languages confining dependencies by package alone split a second package, the concept's name staying on the part every consumer loads
- Code sits by what it is: reusable capability in a library, a program in a product, a repository check in `tools/`, test support in `tests/support/`
- Build-time tools a library's package ships (a generator, a file writer its build files run) sit beside that library

Storage packages in `libs/dotnet/data/` separate operations from dependencies each engine loads:
- `Rasm.Storage` owns `Operation<T>`, `StoreAddress` and `StoreInterpreter`. Add shared operations beside the values they read and write
- Keep each driver with its address and interpreter in `Rasm.Sqlite`, `Rasm.S3` or an engine folder of `Rasm.Databases`
- Override `Connect` on the address. Declare `Capabilities` on its interpreter and implement the matching operations and scopes
- Keep Rhino bindings in `libs/dotnet/rhino/Rasm.RhinoCommon.Documents/` beside their owners in `Attachments/`, `Files/` and `States/`

| [INDEX] | [SMELL]                                                              | [REBUILD]                                                     |
| :-----: | :------------------------------------------------------------------- | :------------------------------------------------------------ |
|  [01]   | Siblings always depended on together, or reaching into each other    | One package                                                   |
|  [02]   | Package per technical role (`core`, `common`, `types`, `models`)     | Merged into the package of its concept                        |
|  [03]   | Package of errors or helpers other packages call                     | Failures with their owners, helpers folded into readers       |
|  [04]   | Package split for one consumer                                       | Merged package, domain folders dividing it                    |
|  [05]   | Package holding one concept, or one part of a concern (a key layout) | Package of the field's whole concern, or folded into a reader |
|  [06]   | Fixed size, style, label, or path inside a library                   | Parameter with a default                                      |
|  [07]   | Library named for one product, or holding one product's content      | Content moves to the product, capability takes its field name |
|  [08]   | Library depending on a product, or a product on another              | Shared capability moves to its field's library                |
|  [09]   | Program (executable, binary, host plug-in) under `libs/`             | Product composing the libraries it links                      |

## [04]-[ENTRY_FILES]

Module systems, hosts and builds read the entry file first. Give each independently compiled target the entry its language requires.
- Declare the public modules, primary contract or host hooks at the entry. Keep each capability in the module that implements it
- Choose public paths by how callers construct and use the API. A re-export can hide a private implementation or simplify a common import
- Each entry serves one target. A program using a library in the same package imports the library through its public API
- Program entries parse arguments, run the composed program once, and convert its failure to an exit status
- Host entries (plug-in, extension, build tool plugin) register what the host loads and compose library workflows
- Files a host's manifest names take the role name the host documents

| [INDEX] | [SMELL]                                                     | [REBUILD]                                                |
| :-----: | :---------------------------------------------------------- | :------------------------------------------------------- |
|  [01]   | Entry mixing unrelated models and operations                | Move each capability to its owning module                |
|  [02]   | Barrel forwarding every declaration indiscriminately        | Expose the capabilities callers select                   |
|  [03]   | Program or host entry holding arguments, commands, or steps | Concept modules of the package, the entry composing them |
|  [04]   | Targets compiling the same module tree                      | One owner, other targets importing its contract          |

## [05]-[MODULES]

Modules hold one concept whole: its primary type with every member, extension, and implementation, types only it names, and steps only it reads:
- Concepts are things a consumer names: a record with its operations, a union with its cases, a service with its composition
- Members of a module share its subject, and a member whose subject is another concept belongs to that concept's module
- Keep a step near its caller. A private submodule can still own a distinct algorithm, codec or resource lifetime
- Types serving 2 or more concepts join the module of the concept they describe, and take a module of their own once they hold operations
- Modules differing by one value (singular and plural, single and batch) merge into one concept taking that value
- Narrow modules (one algorithm, one shape case) mark a missing higher concept, which replaces their cluster with one deeper module

| [INDEX] | [SMELL]                                                         | [REBUILD]                               |
| :-----: | :-------------------------------------------------------------- | :-------------------------------------- |
|  [01]   | Module named for a kind or role (`types`, `shared`, `impls`)    | Items join their concept's module       |
|  [02]   | Module of one helper, conversion, conformance, or value         | Items join their reader or their type   |
|  [03]   | Module mixing unrelated concepts                                | Module per concept                      |
|  [04]   | Sibling modules for one and many (`executor`, `batch-executor`) | One module taking the count             |
|  [05]   | Cluster of narrow modules, each one case of a concept           | One deeper module of the higher concept |

## [06]-[EXPORTS]

Start with the tasks callers need to complete. Give them direct, composable operations that handle the difficult steps and let them choose the result. Build missing behavior where the domain belongs. Judge a change by the capability callers gain and the repeated work it removes.
- Public modules can expose a contract while their implementations stay private
- Each export holds one concept, and members of other subjects belong to their own concept's export
- Surface shrinks as logic rebuilds into fewer, deeper members, never as names nest under a wrapper
- Variants of one concept are values one entry takes, in place of an export per variant

Names can share a module when they serve one concept:

| [INDEX] | [SMELL]                                                           | [REBUILD]                                         |
| :-----: | :---------------------------------------------------------------- | :------------------------------------------------ |
|  [01]   | Forwarding module mirroring another module in full                | Readers use the module that owns the concept      |
|  [02]   | Object, namespace, or static class collecting unrelated functions | Members of the concept they serve, or module each |
|  [03]   | Names nested under a wrapper to shorten an export list            | Logic rebuilt into fewer, deeper members          |
|  [04]   | Export serving disjoint callers                                   | Module per concept                                |
|  [05]   | Export, overload, or factory per variant of one concept           | One entry taking the variant                      |

## [07]-[FOLDERS]

Package roots hold the manifest, target entries and the root concept. Group related modules by domain.
- Sparse packages stay flat, and a folder opens once 2 or more modules group under one domain term of the field
- Modules sit in the domain folder their subject names, whatever folders read them
- Each level divides by one axis: kinds of one concept under its plural (`providers`), or parts of one subsystem under its noun (`font`)
- Vendors, tools, formats, and stages name a module inside the domain they serve
- Kinds in a folder implement the concept the level above declares, and steps they share are that concept's members
- Folders nest where a domain holds sub-domains with siblings of their own
- Packages reorganize as they grow: a flat root mixing domains gains folders, and a folder losing its siblings lifts into its parent
- Assets and data files sit beside the module reading them, and small data one module reads once stays a value in that module
- Suites, fixtures, harnesses, and benchmarks sit under `tests/` at the package's path, and packages hold no test folder, module, or feature
- Test doubles consumers use are implementations named for what they are (`memory`), beside the implementations they stand in for

Root modules beside a domain folder move by case:
- Subject is the package's own -> root concept, one per package
- Read by 2 or more domains, subject of the root concept -> member of the root concept
- Read by 2 or more domains, subject of its own -> domain folder named for that subject, beside modules sharing it
- Read by one module -> folded into that reader
- Operates on one domain's concept -> that domain's folder

| [INDEX] | [SMELL]                                                               | [REBUILD]                                                 |
| :-----: | :-------------------------------------------------------------------- | :-------------------------------------------------------- |
|  [01]   | `src/`, `internal/`, `lib/`, `testing/`, or catch-all folder          | Package root, or folder named for its concept             |
|  [02]   | Folder holding one module                                             | Module lifts, or the domain term widens over its siblings |
|  [03]   | Module named for its folder (`<domain>/<domain>`)                     | Concept declared one level up, kinds implementing it      |
|  [04]   | Kind folder (`models`, `extensions`, `helpers`) beside domain folders | Modules join the domain folders of their concepts         |
|  [05]   | Vendor, tool, format, or stage folder beside domain folders           | Modules join the domain they serve                        |
|  [06]   | Level mixing axes (a stage folder holding a consumer feature)         | One axis per level                                        |
|  [07]   | Root of modules on unrelated subjects beside domain folders           | Each module moves by the root module cases                |
|  [08]   | Chain of single-child folders                                         | Flattened to the level holding siblings                   |
|  [09]   | Data file one module reads once (`<name>.txt` beside its reader)      | Value in that module                                      |

## [08]-[VISIBILITY]

Define public visibility by the capability the package offers an external caller. Keep that capability reachable even when the repository has no consumer. Give implementation details the scope their readers need through the language's own visibility mechanism.
- Names, files, and folders carry no privacy marker where a modifier, export list, or export map already draws the scope
- Languages marking privacy by name mark it once, at the narrowest scope, never again at folder, module, and member
- Libraries reach each other through designed public API, and a sibling's need for a private member widens that member into the contract

| [INDEX] | [SMELL]                                                               | [REBUILD]                                 |
| :-----: | :-------------------------------------------------------------------- | :---------------------------------------- |
|  [01]   | `internal`, `private`, or `detail` folder or namespace, `Impl` suffix | Language mechanism at the narrowest scope |
|  [02]   | Marker repeated at folder, module, and name                           | One marker at the narrowest scope         |
|  [03]   | Library granting another library access to its private members        | Designed public member, or one package    |

## [09]-[ERRORS]

Failures belong to the operation or domain whose callers can act on them. A shared recovery contract belongs at the package root.
- Return a dependency error directly when it describes the whole failure. Add context where the operation knows it
- Reasons carry typed values, and a reason holds no message or subject string
- Base errors every package's error builds on sit in the package owning the capability they add (formatting, diagnostics)
- Packages extending a dependency's types and adding no failure of their own return that dependency's error and declare none

| [INDEX] | [SMELL]                                               | [REBUILD]                                       |
| :-----: | :---------------------------------------------------- | :---------------------------------------------- |
|  [01]   | Errors with identical recovery choices                | One type with the distinct causes               |
|  [02]   | Error package, module, or folder other packages share | Failures in the domain that owns them           |
|  [03]   | One error type per message or call site               | Typed context on the operation's failure        |
|  [04]   | Error helpers in a module of their own                | Each helper in the module of the type it serves |
|  [05]   | Error whose reasons only wrap a dependency's error    | Dependency's error returned unchanged           |

## [10]-[NON_SOURCE_FILES]

Configuration, patches, and generated files sit where their tool reads them:
- Settings and flags go in the configuration file their tool already reads, in place of a new file beside the code (`compile_flags.txt`)
- Tool configuration sits under `.config/`, and patches under `.config/patches/<tool>/`, vcpkg overlay ports aside
- Generated sources stay untracked output of the target generating them
- One subject takes one folder or one file, and a folder and file covering one concept merge

## [11]-[SOURCE_FILES]

Source files group declarations into sections and a type's members into groups named by what they do, `<marker>` is the language's line comment:
- Group project file items and dependency rows by responsibility and order each group consistently

```text
<preamble>

<marker> --- [<SECTION>] -----------------------------------------------------------------

<type>

    <marker> --- [<GROUP>]

    <member>
```

[SECTIONS]: Sections follow table order, and a file omits a section it holds no declaration for

| [INDEX] | [LABEL]         | [HOLDS]                                                        |
| :-----: | :-------------- | :------------------------------------------------------------- |
|  [01]   | `[TYPES]`       | Aliases, interfaces, protocols, delegates, enums               |
|  [02]   | `[CONSTANTS]`   | Literals, limits, and error codes reading no later declaration |
|  [03]   | `[MODELS]`      | Records, unions, value objects, schemas, data classes          |
|  [04]   | `[ERRORS]`      | Error variants                                                 |
|  [05]   | `[SERVICES]`    | Types owning a resource, handle, or host dependency            |
|  [06]   | `[OPERATIONS]`  | Pure transforms, effects, and algorithms over models           |
|  [07]   | `[COMPOSITION]` | Host entry points, command registration, layers, wiring        |
|  [08]   | `[EXPORTS]`     | Export lists, `__all__`                                        |

[DIVIDERS]: One label names one concept in every file
- Keep source code free of comments other than section and subsection dividers
- Give a configuration or manifest row at most one trailing comment, stating what it supplies or why it departs from the tool default
- Open a section with a full divider: comment marker, `---`, one `[UPPER_SNAKE]` label, dashes to column 90
- Open a subsection with a divider without dashes, indented with its members, when one type or section holds more than one member group
- Set one blank line above and below every divider, under a root element or opening brace too, except where the formatter removes it
- Place every declaration under a divider, the preamble (imports, namespace, shebang, `set` flags, assembly attributes) precedes the first one
- Place every member of a subdivided type or section under a `[<GROUP>]` subsection that names what its members do
- Keep a type's fields in one group with the members that only set or compute them, and each constant in the group reading it
- Place every declaration and table of one concept in one section, each group under a subsection in place of a separate section
- Add a `[<SECTION>]` label the table lacks only when it names its declarations better, placed after the closest table section
- Keep a type's members, nested types, union cases, companion factories, and bindings destructured from them in the section of the type
- Order inside a section by type, then dependency, then domain order (lifecycle, severity, case order), then public before private
- Place a registry, lookup table, or decoder that reads a later declaration in a section after it, `[CONSTANTS]` holds no such value

[LANGUAGES]: Each language maps its constructs to the same labels
- C#: a static class of extension or IO functions is `[OPERATIONS]`, a `PlugIn` or `Command` subclass `[COMPOSITION]`
- C#: static fields keep declaration order when a later initializer reads an earlier field
- Python: `TYPE_CHECKING` blocks and conditional imports join the preamble, `__all__` under `[EXPORTS]` closes a module other modules import
- TypeScript: runtime schemas and data classes are `[MODELS]`, Effect services `[SERVICES]`, `Layer` values `[COMPOSITION]`
- Swift: `@main` types are `[COMPOSITION]`, an `extension` sits in the section of the type it extends
- Rust: traits and unit enums are `[TYPES]`, payload enums `[MODELS]`, error enums `[ERRORS]`
- Rust: `impl` blocks sit in the section of their type, a lint pass declaration and its `impl` together in `[COMPOSITION]`
- Rust: `mod` and `pub mod` declare the module tree. Group selective `pub use` declarations with their subject or under `[EXPORTS]`
- C++: concepts and unit enumerations are `[TYPES]`, classes and aggregates `[MODELS]`, refusal enumerations `[ERRORS]`
- C++: module declarations, the global module fragment, imports, and includes join the preamble, `export import` lines are `[EXPORTS]`
- MSL: `[[kernel]]` functions are `[COMPOSITION]`, `[[stitchable]]` and `[[visible]]` functions `[OPERATIONS]`, `constant` values `[CONSTANTS]`
- CMake: `find_package` calls are `[DEPENDENCIES]`, targets with their sources and links `[TARGETS]`, `install` calls `[INSTALL]`
- CMake: config-file `find_*` and `find_package_handle_standard_args` calls are `[RESULTS]`, imported targets `[TARGETS]`, version files `[VERSION]`
- Bash: `readonly` values are `[CONSTANTS]`, `declare -Ar` maps `[TABLES]`, `main` `[COMPOSITION]`
- SQL: types and domains are `[TYPES]`, tables `[MODELS]`, functions `[OPERATIONS]`, indexes, triggers, and grants `[COMPOSITION]`
- XML: a divider fills with `─` to column 90 (`<!-- [ITEMS] ─── -->`), as XML forbids `--` inside a comment
- Configuration files: sections name the tool or table they configure (`[RUFF]`, `[TOOLS]`)
