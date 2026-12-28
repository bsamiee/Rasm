# [FILE_ORGANIZATION]

Organize packages by the capabilities callers use, files by subject and declarations by their role in that subject. Use `docs/architecture/` for the entry files, paths and access levels of one language.

## [01]-[CATEGORIES]

Libraries sit by language, category and package. A category is a field its practitioners recognize, and the package joins it for what installing the package gives a caller. Views and controls are `ui`, and kernels computing a picture for any host are `graphics`.

- List the folders under every `libs/<language>` first. One field has one category word in every language
- Choose the narrowest field covering the package, and separate fields practitioners distinguish, like typography and graphics
- Name a category for a field, never for a kind of file (`stubs`), a mechanism (`metal`) or the callers it has today
- Packages binding one host sit in a category named for it (`rhino`), divided by field when the host has an interpreter of its own (`blender`)
- Products sit by the platform they run on or the application they extend, and developer tools by their host
- Category folders hold packages, narrower fields and settings their packages share

## [02]-[PACKAGES]

Give a library one complete capability an outside project can use. Products compose libraries into programs, plug-ins and applications, and hold their own content, settings, defaults and choice of implementations.

- Put reusable behavior in the library owning its inputs, even for a single caller. Expose choices of size, style, format and policy as parameters
- Keep packages side by side, none in the folder of another
- Keep a shared contract independent of its drivers. Each driver owns its configuration, dependencies and implementation
- Put build tools distributed with a library beside it. Give independent tools their own packages

Divide a concept by its callers. Write what someone installs each part to do, then list the packages, host SDKs and native libraries that caller loads:

| [INDEX] | [CASE]                                                                  | [DIVISION]                             |
| :-----: | :---------------------------------------------------------------------- | :------------------------------------- |
|  [01]   | Part needs a dependency its neighbors' callers never use                | Optional part, or a package of its own |
|  [02]   | Neighbors load dependencies the part never uses                         | Package of its own, below them         |
|  [03]   | Parts share a dependency, and different callers install them            | Package each                           |
|  [04]   | Parts have the same callers, and call each other or share private state | One package                            |
|  [05]   | Part adds no dependency, and its readers already load the package       | Folder                                 |

- Dependencies worth dividing for are host SDKs, UI toolkits, native libraries, storage engines and exporters
- Optional parts are an extra in Python, a feature in Rust, a subpath in TypeScript and a second target in C++ and Swift. C# has packages alone
- Lightest part, which every other part references, keeps the concept's name and holds what they all read

Parts reference lighter parts alone, and folders of a package follow the same rule. Break a circle at the member that closes it:
- Type both read -> the lighter part
- Case of a closed type naming the heavier part -> type of the heavier part
- Behavior the heavier part supplies -> function or open value the lighter part declares and receives
- Operation of the heavier part on the lighter one's type -> extension or function in the heavier part

## [03]-[ENTRIES]

Provide each target with the entry its host or language loads. Keep implementation in the modules that own each capability.

- Point a library entry at the module that defines the operation. Re-export selected names where the language publishes through a parent (Rust)
- Program entries parse arguments, run the program once and translate the result into an exit status
- Host entries register commands, callbacks and extensions under the names the host loads
- Programs, plug-ins and extensions publish the entry their host loads and nothing else, as no project imports them

## [04]-[MODULES]

Keep a concept whole. A record, its cases, constructors, operations, conformances and private dependencies belong together.

- Put a step beside its caller, and a declaration one file reads into that file
- Give an algorithm, codec or resource lifetime its own module when it has a contract of its own, even with one caller
- Keep a shared type with the concept it describes. Give it a module when callers use its operations independently
- Combine modules that differ only in a parameter, an input count or a single case
- Group overloads and specializations with their primary declaration. Give a header and its out-of-line definitions one file stem
- Publish a module's concept with the types its signatures name, declared at the top level of the module or namespace
- Nest a public type in another as a case of a closed set, or in Swift as a part its owner alone gives a meaning

Failures sit with the operations raising them, or in the package's errors file in C++, C#, Python and TypeScript:
- Group failures with the same recovery choices and retain their distinct causes
- Return a dependency's error directly when it describes the failure. Add typed context where the operation knows it

## [05]-[FOLDERS]

Keep a sparse package flat. The manifest, entries, errors file and primary concept sit at its root, and a folder opens once a second module shares a narrower subject.

- Name a folder for its subject. Kinds of file (`shaders`), mechanisms (`compute`), steps of the work (`finish`) and catch-alls (`shared`) name none
- Give a subject one folder, and a type the folder of its subject whichever folder reads it. `Effects/Warping` beside `Warping` splits one subject
- Give the subject the same word in every language, its shader and test folders included
- Divide each level by one distinction. Use a plural for kinds of one concept and a noun for parts of a subsystem
- Lift a module left alone in its folder into the parent
- Move a file beside a folder of its stem into that folder, or name the folder for the kinds it holds. Rust alone pairs `index.rs` with `index/`
- Declare a concept shared by folders one level above them
- Keep assets beside their reader. Inline a small value read once when its format has no independent use
- Match test and benchmark paths to the code they exercise. Keep shared harnesses with the suites that use them
- Keep alternative implementations consumers use for testing beside the implementations they replace

## [06]-[DECLARATION_ORDER]

Language rules, dependencies and observable order take precedence over layout. Preserve initialization, field layout, isolation, overload resolution, conditional compilation, side effects and member order that generated output shows. Keep attributes, documentation blocks and scoped directives attached to the declarations they govern.

Start with the preamble in its required order: shebang, shell options, file metadata, module documentation, file directives, imports, includes, C++ `using` declarations, and namespace and linkage openings. Files containing only a preamble need no divider.

[SECTIONS]: Use each applicable role once per file or inline module in this order. Namespace blocks in one file share its sections. The shader part of a C header (`#ifdef __METAL_VERSION__`) opens sections of its own in the same order.

| [INDEX] | [LABEL]          | [CONTENTS]                                                                           |
| :-----: | :--------------- | :----------------------------------------------------------------------------------- |
|  [01]   | `[MODULES]`      | Module tree and partitions                                                           |
|  [02]   | `[VALUES]`       | Independent data, presets, shared settings, state, lookup tables, function constants |
|  [03]   | `[TYPES]`        | Type declarations, constraints, schemas and implementations of those types           |
|  [04]   | `[OPERATIONS]`   | Functions, operators and members added to types declared elsewhere                   |
|  [05]   | `[FIXTURES]`     | Case inputs, builders, setup, teardown and test doubles                              |
|  [06]   | `[TESTS]`        | Suites and cases a runner executes, grouped by behavior                              |
|  [07]   | `[BENCHMARKS]`   | Workloads and measurements grouped by operation                                      |
|  [08]   | `[COMPOSITION]`  | Dependency assembly, registrations, exported function tables, app configuration      |
|  [09]   | `[ENTRY_POINTS]` | What a host finds by name or attribute (`main`, plug-in types, kernels, stages)      |
|  [10]   | `[EXPORTS]`      | Separate lists of public names                                                       |

These labels are the whole set. Subjects within a role (`[PRESETS]` in `[VALUES]`, `[FILM]` in `[OPERATIONS]`) are subsections.

Classify declarations by role:
- Functions bound with `const`, function objects and classes grouping static functions are operations, and a view declared as a type is a type
- C functions a header declares are operations, exported or not
- Macros take the role of what they declare or compute. Textual macros precede the modules using them
- Names listed for export close the file in Python (`__all__`), JavaScript, TypeScript and Rust (`pub use`). Other languages mark each declaration
- Definitions precede their callers in Bash, jq, mq and SQL, and the main filter or query comes last

Order declarations within a role:
- Place prerequisites first, including base classes, decorators, eager annotations, defaults and functions with deduced return types
- Put `[TYPES]` before `[VALUES]` when the values are instances of the file's types, and a constant a type needs (an array extent) beside that type
- Open `[TYPES]` with `type` declarations (TypeScript, Python), then contracts (interfaces, protocols, traits), then concrete types
- Keep inferred types beside their schemas, cases with their enums and variants with their unions
- Within a type, order nested declarations and cases, stored state, construction and destruction, derived properties, operations and explicit cleanup
- Order related operations by lifecycle or domain sequence. Lead with the public operation and follow with its private steps where lookup permits
- Match companion declarations and annotations to the groups and order of the interface they describe
- Alphabetize interchangeable names within a group. Preserve precedence, pipeline stages, positional data and observable iteration order

## [07]-[SUBSECTIONS]

Use a subsection to distinguish groups a reader would look for separately. A named type, table or job identifies its own contents, and blank lines separate short runs of related declarations.

- Choose one level of subdivision, the declarations of a section or the members of one declaration, and cover every sibling
- Name subjects when different kinds implement one feature, and kinds when they explain the groups (`[PROTOCOLS]`, `[STRUCTURES]`)
- Group a codec by direction (`[ENCODING]`, `[DECODING]`) or by format when each format has both directions
- Use parallel nouns, the same label for the same purpose across files, and no word the enclosing scope or the next name supplies
- Leave opening declarations, state and construction unlabeled, and place shared prerequisites before the first group

## [08]-[DIVIDERS]

Open every populated section with a full divider. Use the language's comment marker, one space, `---`, one space and a label in brackets. Fill to column 90 with a space and dashes. Subsections stop at the closing bracket. Indent both forms with their contents.

```text
// --- [OPERATIONS] ----------------------------------------------------------------------

// --- [ENCODING]

<encoding functions>

// --- [DECODING]

<decoding functions>
```

- Write labels in uppercase with underscores between words
- Leave one blank line above and below each divider, including between a section and its first subsection. Omit gaps at file edges
- Place dividers between complete declarations, stages or groups of entries, and before a block they cover in full
- Include closing delimiters in the width. CSS uses `/* --- [LABEL] … */`. XML uses `<!-- [LABEL] ─── -->` and `<!-- [GROUP] -->`
- Omit dividers where the format groups its entries (Clang module maps, YAML keys of API notes), and in formats without comments
- Keep generated files, patches, snapshots and literal inputs in their producer's format

## [09]-[CONFIGURATION]

Keep settings in the file their tool reads. Discovery files sit at the root, and standalone tool settings in `.config` where the reader supports it.

- Name sections and groups in the format's own terms, and omit a label repeating the only group's element name
- Put identity and defaults first, then inputs and dependencies, then work and outputs
- Preserve evaluation order (MSBuild imports and conditions, CMake discovery and targets, CSS layers, YAML anchors, search paths, overrides)
- Combine settings with the same scope and precedence. Keep fragments with distinct conditions separate
- Group a catalog by capability and a consumer's references by kind and condition
- Alphabetize independent groups by label and rows by package identifier or complete key, ignoring case and version
- Keep repeated records in one field order, with version constraints, features, platform markers and trailing explanations on their rows
- Put a divider for a whole TOML table before its header, and keep keys under their table
- Group workflow jobs by dependency and steps by purpose
- Nest sibling files under their reader in VS Code, and give the children of a removed parent to a reader in the same folder
