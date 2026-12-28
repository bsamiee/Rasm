# [NAMING]

Names of identifiers, files and folders in every language. Use `docs/architecture/` for the prefixes and endings of one language.

## [01]-[RULES]

Names follow these rules in every language:
- Use the field's documented terms, one word per concept and one concept per word across files, packages and languages
- Name values and types with nouns
- Name an operation that acts with a verb (`write`), and one that only returns a value for its result (`extent`, `rotated`)
- Write a predicate as an assertion about its subject (`contains`, `fits`, `isEmpty`)
- Leave out words readers see beside the name at its use, from its package, folder, namespace or type
- Keep a word where the name is read alone, as an import (`render_jobs`) or a C function (`material_bake`)
- Name the capability callers use. A mechanism (`metal`, `shader`, `runtime`) names only what callers drive as that mechanism
- Leave out words for a kind of thing (`-shaders`, `_parameters`, `Plugin`), except those the architecture guide lists
- Qualify a broad word by its kind where its package holds other kinds (`CaptureSession`)
- Name a file for its primary declaration, or for the concept its declarations share
- Name a file or folder without catch-all words (`utils`, `helpers`, `types`), `src` or `internal`
- Give a C# type another name than its namespace, and a Rust module another than its parent
- Use the host's own terms for its subsystems in a package that binds a host or SDK
- Keep the spelling of SDK types, generated bindings, host filenames and overrides
- Rename with the language's rename tool, and change every reference, string, file and folder in one commit

## [02]-[TRADE_TERMS]

Trade terms already have a meaning outside this repository. Coined terms have one only here, even when the word is in a dictionary.

Before giving a name, state in one plain sentence what the thing is or does, and look that sentence up, as a search for your own word finds only your own meaning. Read these in order, and stop at the first that covers the subject:
1. Documentation of the SDK or host the code calls
2. Standard or language reference of the field
3. Textbook, paper or established library of the field

Then compare your word with what that source says:

| [INDEX] | [SOURCE_SAYS]                     | [DO]                  | [EXAMPLE]                                                                 |
| :-----: | :-------------------------------- | :-------------------- | :------------------------------------------------------------------------ |
|  [01]   | Same word, same meaning           | Keep it, however rare | `arris` for the edge of a brick, `lane` for a SIMD element                |
|  [02]   | Same word, another meaning        | Take the source's     | `lane` for waiting work becomes `queue`                                   |
|  [03]   | Another word for this             | Take the source's     | `strewing` instances becomes `scattering`, `sight` becomes `night_vision` |
|  [04]   | Word for one host's version alone | Keep it in that host  | `gumball` in Rhino packages, `gizmo` in Blender ones                      |
|  [05]   | No word                           | Say it plainly        | `shortest_edge` for the length of the shortest edge                       |

- Metaphors, shortened words, steps of the work and product names fail this test. A vendor's feature name (`MetalFX`) names that feature alone
- Everyday words fail it too when they hide the subject. What a judge gets at once is a `Session` in perceptual studies, and `Packet` says nothing
- Look up a word already in the code when a practitioner of the field would ask what it means there

## [03]-[REPOSITORY_WORDS]

Repository and product words appear in package IDs, and as the one leading segment of an import path or namespace. No other declared name, string, message, settings key, folder or file holds them, except files and folders a tool names from the package ID:

| [INDEX] | [LANGUAGE] | [PACKAGE_ID]                                | [IMPORT_PATH_OR_NAMESPACE] |
| :-----: | :--------- | :------------------------------------------ | :------------------------- |
|  [01]   | C#         | `Rasm.Imaging`, its project folder and file | `Rasm.Imaging.Files`       |
|  [02]   | Python     | `rasm-records`, `rasm-blender-<package>`    | `rasm.<package>` for both  |
|  [03]   | Rust       | `rasm-drawing`                              | `rasm_drawing`             |
|  [04]   | TypeScript | `@rasm/records`                             | `@rasm/records/<module>`   |
|  [05]   | CMake      | `rasm-scheduling`, its primary target       | None in C++, C or MSL      |
|  [06]   | Swift      | `Rasm`                                      | None, modules omit it      |

- IDs are unique across languages, as Nx and registries share them. Packages that only run in a host have the host's name in their ID
- C++ namespaces take `<category>::<package>`. C declarations and shader functions a host finds by name open with the package's word (`material_bake`)
- Products take their own name as package ID, folder, bundle, command and leading namespace segment. Types inside omit it
- Environment variables of a command open with its name (`MAHAK_LIBRARY`)
- Environment variables of a library, macros, metadata keys and log fields name their concept

## [04]-[CASING]

Names take these forms, which a checker enforces in every language but Bash:

| [INDEX] | [LANGUAGE]  | [TYPES]                    | [FUNCTIONS]       | [VARIABLES]  | [CONSTANTS]  | [ENUM_MEMBERS] | [FILES]      |
| :-----: | :---------- | :------------------------- | :---------------- | :----------- | :----------- | :------------- | :----------- |
|  [01]   | C#          | `PascalCase`               | `PascalCase`      | `camelCase`  | `PascalCase` | `PascalCase`   | `PascalCase` |
|  [02]   | C           | `snake_case`               | `snake_case`      | `snake_case` | `snake_case` | `snake_case`   | `snake_case` |
|  [03]   | C++, MSL    | `Leading_upper_snake_case` | `snake_case`      | `snake_case` | `snake_case` | `snake_case`   | `snake_case` |
|  [04]   | Objective-C | `<PFX>PascalCase`          | `camelCase`       | `camelCase`  | As C         | As C           | `snake_case` |
|  [05]   | Swift       | `PascalCase`               | `camelCase`       | `camelCase`  | `camelCase`  | `camelCase`    | `PascalCase` |
|  [06]   | Python      | `PascalCase`               | `snake_case`      | `snake_case` | `UPPER_CASE` | `UPPER_CASE`   | `snake_case` |
|  [07]   | Rust        | `PascalCase`               | `snake_case`      | `snake_case` | `UPPER_CASE` | `PascalCase`   | `snake_case` |
|  [08]   | TypeScript  | `PascalCase`               | `camelCase`       | `camelCase`  | `UPPER_CASE` | None           | `kebab-case` |
|  [09]   | Java        | `PascalCase`               | `camelCase`       | `camelCase`  | `UPPER_CASE` | `UPPER_CASE`   | `PascalCase` |
|  [10]   | Bash        | `PascalCase` tables        | `<Record>.<verb>` | `snake_case` | `UPPER_CASE` | None           | `kebab-case` |

- Types a C reader sees in a header are C (`material_kiln`), and types behind `__cplusplus` or `__METAL_VERSION__` are C++ (`Surface_state`)
- C# properties, events and record parameters take the form of functions, and Swift and Python properties that of variables
- Private data is `_camelCase` in C# and Objective-C, `s_camelCase` in C# when static, `snake_case_` in C++ and `#camelCase` in TypeScript
- Private names open with `_` in Python, which has no access modifier. Other languages leave them unmarked
