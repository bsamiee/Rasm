# [FILE_ORGANIZATION]

Source files group declarations into sections and a type's members into groups named by what they do, `<marker>` is the language's line comment:
- Group project file items and dependency rows by responsibility and order each group consistently

```text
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
- Rust: `impl` blocks sit in the section of their type, a lint pass `impl` in `[COMPOSITION]`
- Rust: `mod` lines are `[COMPOSITION]`, `pub use` lists `[EXPORTS]`
- C++: concepts and unit enumerations are `[TYPES]`, classes and aggregates `[MODELS]`, refusal enumerations `[ERRORS]`
- C++: module declarations, the global module fragment, imports, and includes join the preamble, `export import` lines are `[EXPORTS]`
- MSL: `[[kernel]]` functions are `[COMPOSITION]`, `[[stitchable]]` and `[[visible]]` functions `[OPERATIONS]`, `constant` values `[CONSTANTS]`
- CMake: `find_package` calls are `[DEPENDENCIES]`, targets with their sources and links `[TARGETS]`, `install` calls `[INSTALL]`
- CMake: config-file `find_*` and `find_package_handle_standard_args` calls are `[RESULTS]`, imported targets `[TARGETS]`, version files `[VERSION]`
- Bash: `readonly` values are `[CONSTANTS]`, `declare -Ar` maps `[TABLES]`, `main` `[COMPOSITION]`
- SQL: types and domains are `[TYPES]`, tables `[MODELS]`, functions `[OPERATIONS]`, indexes, triggers, and grants `[COMPOSITION]`
- XML: a divider fills with `─` to column 90 (`<!-- [ITEMS] ─── -->`), as XML forbids `--` inside a comment
- Configuration files: sections name the tool or table they configure (`[RUFF]`, `[TOOLS]`)
