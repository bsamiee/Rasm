# [FILE_ORGANIZATION]

Organize packages by the capabilities callers use, files by subject and declarations by their role in that subject.

## [01]-[BOUNDARIES]

Each boundary answers a different question.

| [INDEX] | [BOUNDARY] | [DECISION]                                                 |
| :-----: | :--------- | :--------------------------------------------------------- |
|  [01]   | Category   | Field of work                                              |
|  [02]   | Package    | What a consumer installs and depends on                    |
|  [03]   | Target     | What a build compiles or distributes together              |
|  [04]   | Module     | Which declarations a language groups for lookup and access |
|  [05]   | Folder     | Which subjects readers look for together                   |
|  [06]   | File       | Which declarations readers need together                   |
|  [07]   | Section    | Which role a group of declarations serves                  |
|  [08]   | Subsection | Which members of that group belong together                |

Boundaries can coincide. A Python or TypeScript file can define a module. A Swift target compiles many files into one module. A C# namespace can span assemblies. A C++ header can contribute declarations to many translation units.

## [02]-[CATEGORIES]

Choose the narrowest field that covers a package. Use one term across languages, with separate categories for fields practitioners distinguish, like typography and graphics.

- Group libraries by language, field and package. Group products by field, then by host where products share a host
- Group packages for a host with its own interpreter or workspace by field within that host
- Keep manifests and source in packages. Category folders contain packages or narrower fields
- Name each package for its subject. Let parent folders supply the field and platform

## [03]-[PACKAGES]

Give a library one complete capability an outside project can use. Keep each product's content, settings, defaults and choice of implementations in its composition.

- Libraries depend on libraries. Products compose libraries into programs, plug-ins and applications
- Put reusable behavior in the library that owns its inputs, even for a single caller
- Expose choices of size, style, format and policy as parameters. Keep variants of one operation behind one signature
- Merge packages always used together or dependent on each other's implementation details
- Split independent capabilities where consumers choose between them. Use features, extras or subpaths for optional dependencies
- Keep a shared contract independent of its drivers. Each driver owns its configuration, dependencies and implementation
- Put build tools distributed with a library beside it. Give independent tools their own packages

## [04]-[ENTRIES]

Provide each target with the entry its host or language loads. Keep implementation in the modules that own each capability.

- Library entries declare public modules and contracts. Re-export names to hide implementation choices or give a common operation a direct import
- Program entries parse arguments, run the program once and translate the result into an exit status
- Host entries register commands, callbacks and extensions under the names the host loads
- Targets in one package consume each other's public API. Compile shared code in one target

## [05]-[MODULES]

Keep a concept whole. A record, its cases, constructors, operations, conformances and private dependencies belong together.

- Put a private step beside its caller. Give a distinct algorithm, codec or resource lifetime its own module when it has an independent contract
- Keep a shared type with the concept it describes. Give it a module when callers use its operations independently
- Combine modules that differ only in a parameter, an input count or a single case
- Group overloads and specializations with their primary declaration. Keep declarations and out-of-line definitions in corresponding files
- Name each operation for its result. Keep it with the subject it acts on

## [06]-[FOLDERS]

Keep a sparse package flat. Put the manifest, entries and package's primary concept at its root. Open a folder when related modules share a narrower subject.

- Divide each level by one distinction. Use a plural for kinds of one concept and a noun for parts of a subsystem
- Name folders by subject. Keep vendors, formats and processing stages within the domain they serve
- Nest subdomains with siblings of their own. Lift a single remaining module into its parent
- Declare a concept shared by implementations one level above them. Put a step used by one module in that module
- Keep assets beside their reader. Inline a small value read once when its format has no independent use
- Match test and benchmark paths to the code they exercise. Keep shared harnesses with the suites that use them
- Ship alternative implementations consumers use for testing alongside the implementations they replace

## [07]-[VISIBILITY]

Choose the public API by what external callers need to accomplish. Keep each capability reachable even when no local caller uses it. Give implementation details the narrowest scope their readers share.

- Mark privacy by name only where names control access or signal it by convention
- Give a shared operation a public contract when another library needs it. Merge the libraries when their private state must be shared
- Keep failures with the operations callers can recover from. Group failures with the same recovery choices and retain their distinct causes
- Return a dependency's error directly when it describes the failure. Add typed context where the operation knows it

## [08]-[DECLARATION_ORDER]

Language rules, dependencies and observable order take precedence over layout. Preserve initialization, field layout, overload resolution, conditional compilation, registration and side effects. Keep each directive, attribute, decorator and documentation block attached to its declaration.

Start with the preamble. Keep shebangs, file metadata, module documentation, compiler directives, imports, includes, namespace openings and file attributes in their required positions. Keep conditional imports and shell options with them. Files containing only a preamble need no divider.

[SECTIONS]: Use each applicable role once per scope in this order.

| [INDEX] | [LABEL]          | [CONTENTS]                                                                 |
| :-----: | :--------------- | :------------------------------------------------------------------------- |
|  [01]   | `[MODULES]`      | Module tree and partitions                                                 |
|  [02]   | `[VALUES]`       | Independent data, shared settings, state and lookup tables                 |
|  [03]   | `[TYPES]`        | Type declarations, constraints, schemas and implementations of those types |
|  [04]   | `[OPERATIONS]`   | Functions, operators and groups of methods that act on other types         |
|  [05]   | `[FIXTURES]`     | Shared inputs, setup, teardown and test doubles                            |
|  [06]   | `[TESTS]`        | Suites and cases grouped by behavior                                       |
|  [07]   | `[BENCHMARKS]`   | Workloads and measurements grouped by operation                            |
|  [08]   | `[COMPOSITION]`  | Dependency assembly, registrations and application configuration           |
|  [09]   | `[ENTRY_POINTS]` | Program execution, host entry functions and shader stages                  |
|  [10]   | `[EXPORTS]`      | Separate lists of public names                                             |

Classify a declaration by its role. A function bound with `const` is an operation. A class containing test cases belongs to tests. A schema and its inferred type describe one type. Keep values and helpers used by a single group with that group.

- Place prerequisites before their first required use. Keep a value derived from a declaration beside or after that declaration
- Open `[TYPES]` with independent type aliases. Use `[ALIASES]` before any classes when the section has subdivisions
- Follow with constraints and contracts (interfaces, protocols or traits), then concrete types and their implementations
- Keep inferred types beside their schemas, enums with their cases, unions with their variants and types with their factories and conformances
- Within a type, order nested declarations and cases, stored state, construction, derived properties, operations and cleanup
- Order related operations by lifecycle or domain sequence. Lead with the public operation and follow with its private steps where lookup permits
- Keep setup, exercise and cleanup in execution order. Group cases by the behavior they exercise and benchmarks by the operation they measure
- Alphabetize interchangeable names within a group. Keep a meaningful sequence, including precedence, pipeline stages and positional data

## [09]-[SUBSECTIONS]

Divide a section, type or collection when its members serve distinct purposes. Name the distinction a reader uses to find a member. Start with the first group and cover every peer at that level.

- Choose one basis per scope. Group a codec's operations by direction (`[ENCODING]`, `[DECODING]`) or by format when each format has both
- Use declaration kinds where they explain the division (`[PROTOCOLS]`, `[STRUCTURES]`). Prefer subjects when different kinds implement one feature
- Keep fields with the members that initialize or derive them. Keep a private helper beside its only caller
- Use parallel nouns from the language or domain. Omit words supplied by the enclosing type, section or setting
- Merge groups with the same purpose. A single group takes no subsection. Independent types and jobs can reuse the same labels
- Keep a declaration intact. A long expression, signature or function body gains no divider from its length

## [10]-[DIVIDERS]

Open every populated section with a full divider. Use the language's comment marker, one space, `---`, one space and a label in brackets. Fill to column 90 with a space and dashes. Subsections stop at the closing bracket. Indent both forms with their contents.

```text
// --- [OPERATIONS] ----------------------------------------------------------------------

// --- [ENCODING]

<encoding functions>

// --- [DECODING]

<decoding functions>
```

- Write labels in uppercase with underscores between words. Use the same term for the same role across files
- Leave one blank line on each side, including between a section and its first subsection. Start and end files without blank lines
- Keep spacing a formatter requires at a block opening or declaration. Preserve whitespace that belongs to a literal
- Include closing delimiters in the width. CSS uses `/* --- [LABEL] … */`. XML uses `<!-- [LABEL] ─── -->` and `<!-- [GROUP] -->`
- Use native structure in formats without comments. Keep generated files, patches, snapshots and literal inputs in their producer's format

## [11]-[PUBLIC_NAMES]

Keep visibility on declarations. Use a closing section for a separate export list. Preserve module directives in their required positions.

| [INDEX] | [MECHANISM]                    | [PLACEMENT]                                                                                |
| :-----: | :----------------------------- | :----------------------------------------------------------------------------------------- |
|  [01]   | Python                         | End with `__all__` for wildcard imports. Other names remain available by explicit import   |
|  [02]   | JavaScript and TypeScript      | Close with named exports. Mark type-only names. Preserve evaluation of default expressions |
|  [03]   | Rust                           | Lead with `mod` and `pub mod`. Mark items with `pub` and close with public `pub use` lists |
|  [04]   | C++ modules                    | Put `export import` with imports first. Mark public declarations in the module interface   |
|  [05]   | C, Objective-C and C++ headers | Declare the API in headers. Keep linkage, module maps and symbol visibility distinct       |
|  [06]   | Swift, C# and Java             | Apply access modifiers to declarations. Java exports packages in its module descriptor     |
|  [07]   | Metal                          | Keep attributes on functions. Put `kernel`, `vertex` and `fragment` stages after helpers   |

Bash `export` sets the environment for child processes. Place it before the commands that need it. jq modules expose definitions, and a main filter follows the definitions it uses. SQL defines objects in a schema. Order DuckDB macros, queries and writes by their dependencies.

## [12]-[CONFIGURATION]

Keep settings in the file their tool reads. Group related tables and items under their shared purpose. Use native names for sections and existing group labels for subdivisions.

- Put identity and defaults first, then inputs and dependencies, then work and outputs. Preserve evaluation order and overrides
- Group a catalog by capability. Alphabetize independent groups by label and rows by package identifier, ignoring case and version
- Keep version constraints, features, platform markers and trailing explanations with their rows. Sort independent feature names together
- Group editor settings by tool or key prefix and order each group by the complete key. Keep overrides after their defaults
- Keep TOML keys under their table header and array entries under their key. Put a divider for a whole table before its header
- Use JSON objects and arrays as groups. Add dividers only when the reader accepts comments
- Keep YAML documents separate. Group workflow jobs by dependency and steps by purpose. Preserve sequences, anchors and block scalars
- Group MSBuild properties, item definitions, items and targets by purpose. Keep imports, conditions and dependent updates in evaluation order
- Keep CMake discovery before consumers, target declarations with sources and links, and installation after target definitions
- Keep Nix bindings beside their consumers. Put Pkl imports and `amends` declarations before overrides
- Preserve CSS layer order, the cascade and document order in markup
- Use native formatters for layout and import sorting. Limit automatic sorting to interchangeable entries within one group
