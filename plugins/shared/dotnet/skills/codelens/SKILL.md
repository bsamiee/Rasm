---
name: codelens
description: "Use when reading, diagnosing, or refactoring a file in a .NET solution, covering the roslyn-codelens MCP server"
---

# [DOTNET_CODELENS]

Covers the roslyn-codelens MCP server over a loaded solution. Tools resolve every symbol through the compilation, and text search matches characters and misses aliases, partial types, generic instantiations, and metadata symbols.

## [01]-[TOOL_SELECTION]

Before a text search on a `.cs`, `.razor`, or `.cshtml` file, the target decides the tool:
1. C# symbol (type, member, or namespace) -> `search_symbols` or `find_references`
2. Attribute -> `find_attribute_usages`
3. Reflection pattern -> `find_reflection_usage`
4. String literal, comment, or other plain text -> `rg`

Before reading a `.cs` file, the wanted view decides:
1. File structure -> `get_file_overview` or `get_type_overview`
2. One method's shape -> `analyze_method`
3. Source of one or more members -> `get_method_source` with every name in one call
4. Exact lines to edit -> a file read of those lines

## [02]-[TOOL_INDEX]

Rows cover needs that overlap across tools or sit behind a parameter:

| [INDEX] | [NEED]                                        | [TOOL]                                              |
| :-----: | :-------------------------------------------- | :-------------------------------------------------- |
|  [01]   | Sites writing a member                        | `find_references` with `kinds` `write`, `readwrite` |
|  [02]   | Type context, hierarchy, and file diagnostics | `get_type_overview`                                 |
|  [03]   | Signature, callers, and outgoing calls        | `analyze_method`                                    |
|  [04]   | Callers or callees past one hop               | `get_call_graph`                                    |
|  [05]   | Files and projects one change reaches         | `analyze_change_impact`                             |
|  [06]   | Consumers a new API breaks                    | `find_breaking_changes`                             |
|  [07]   | Ways to construct a type                      | `get_instantiation_options`                         |
|  [08]   | Coupling no reference reports                 | `find_reflection_usage`                             |
|  [09]   | Exceptions escaping one method                | `get_exception_flow`                                |
|  [10]   | Swallowed exceptions                          | `find_catch_blocks`                                 |
|  [11]   | Order of refactoring work in one project      | `get_complexity_metrics` with `metric` `cognitive`  |
|  [12]   | Hotspots across every quality check           | `get_project_health`                                |
|  [13]   | Public members no test reaches                | `find_uncovered_symbols`                            |
|  [14]   | Assembly name of a package                    | `get_nuget_dependencies`                            |
|  [15]   | Body of a package member                      | `peek_il`                                           |
|  [16]   | Expected symbol missing from results          | `list_solutions`, reading `skippedProjects`         |

## [03]-[TOOL_REFERENCE]

### [03.1]-[SYMBOL_NAVIGATION]

- `search_symbols` — case-insensitive substring lookup over types, methods, properties, and fields
- `resolve_stack_trace` — file, line, and symbol per frame of a pasted trace, in trace order
    - Demangles async and iterator state machines, lambdas, and local functions
    - Source frames get the exact location when the trace holds `in file:line`, and their declaration site otherwise
    - Frames in a referenced assembly resolve with `origin="metadata"`, every other frame with `origin="unresolved"`
    - Unparsable frame-like lines stay in place as `kind="unknown"`

Reference kinds:
- `write` covers assignment targets and `out` arguments, `readwrite` compound assignment, `++`, `--`, and `ref` arguments
- `method_group` is a method used as a delegate, `type_check` covers `is` and `case` patterns, `cast` covers `(T)x` and `x as T`
- `declaration` covers variable, parameter, return, and field type positions
- Receivers count as `read`, and `_map[k] = v` and `_map.Add(k, v)` read `_map` while its contents change

### [03.2]-[READING_TYPES_AND_MEMBERS]

- `get_file_overview` — types and diagnostics of a file, `.razor` and `.cshtml` resolve to their generated C# document
- `get_symbol_context` — namespace, base type, interfaces, injected dependencies, and public members
- `get_call_graph` — callees by default, `direction` `callers` or `both` walks inbound
    - Callees resolve to their declared signature, and `find_implementations` finds run-time overrides
- `get_method_source` — declaration source of one or many members in one call
    - Nested types take their full name, constructors `Type.Type`, and a method name returns all overloads
    - Indexers take `Type.this` or `Type.this[]`
    - Each item holds a status (`ok`, `notFound`, `ambiguous`, `metadata`, `unsupportedKind`), and other items still resolve
    - `metadata` items hold `origin` for `peek_il`
- `get_operators` — user-defined operators and conversions declared on the type itself, synthesized record equality and checked variants included
- `get_extension_methods` — extension members of a type from its solution and referenced assemblies
    - Applicability follows the compiler's reduction: `this IEnumerable<T>` applies to `string`, `this IEnumerable<string>` does not
    - `isStatic: true` marks a static extension member called on the type (`int.Zero`), `false` an instance call
    - Results ignore `using` scope and hold each `namespace` to import
- `get_instantiation_options` — `constructors`, `factories`, `diRegistrations`, and `requiredMembers` of a type
    - `factories` are static members anywhere in the solution that return the type, or `Task<T>` and `ValueTask<T>` of it under `isAsync`
    - `fromProject` computes `accessible` from that project and honors `InternalsVisibleTo`, `accessible: null` means not computed
    - Interfaces, abstract classes, and static classes report `instantiable: false`, and `find_implementations` follows
- `get_public_api_surface` — public and protected members declared in production projects, inherited and generated members excluded
- `find_breaking_changes` — current public API against a baseline `.dll` or a JSON snapshot of `get_public_api_surface`
    - Return type, `sealed`, and nullable annotation changes go undetected, and an empty diff leaves compatibility unknown

### [03.3]-[USAGE_AND_DEPENDENCIES]

- `find_reflection_usage` — `Activator.CreateInstance`, `MethodInfo.Invoke`, and assembly scanning
- `get_di_registrations` — `IServiceCollection` registrations in generic, `typeof` pair, and factory forms
- `find_obsolete_usage` — call sites of `[Obsolete]` symbols, packages included, grouped by message and severity
- `find_tests_for_symbol` — xUnit, NUnit, and MSTest methods that exercise a production symbol
    - `transitive` walks through helper methods up to a `maxDepth` of 5
- `get_test_summary` — test methods per project with the production symbols each one references
- `find_uncovered_symbols` — public methods and properties no test reaches within 3 helper hops, sorted by cyclomatic complexity

### [03.4]-[DIAGNOSTICS_AND_REFACTORING]

- `get_diagnostics` — `unreliable` in its summary means the solution loaded degraded, and items can name errors no real build reports
    - `rebuild_solution` then a rerun clears `unreliable`, and a block that persists leaves diagnostics to the build
    - Blocks naming `CodeStyle` assemblies alone drop no generated source, compiler items stay exact
- `apply_code_action` — runs a refactoring by the title `get_code_actions` returns and updates the in-memory snapshot on success
    - Titles match by case-insensitive substring in both directions, and `title` in the result names the action that ran
    - Apply refuses files changed on disk after the snapshot loaded and names them, and `rebuild_solution` then a rerun resolves them
- `rename_symbol` — solution-wide rename of a type or member, in place of a code action
    - Constructors rename through their containing type, and locals and parameters stay with a file edit
    - `renameInStrings=true` reaches names inside string literals
    - Generic types accept the arity-free name: `Data.Repository` finds `Repository<T>`
- `change_signature` — parameter edits on a source method or constructor and on each call site, in place of a code action
    - Type names target their primary constructor, positional records included
    - `Warnings` lists positional patterns, deconstructions, and serialized names a record edit leaves unchanged
    - `add` states a `callSiteValue` for existing calls, or a `defaultValue` that leaves them unchanged
    - `cascadedTo` lists rewritten overrides and interface implementations in the preview
- `analyze_data_flow` — variables declared, read, written, captured, and flowing in or out of a statement range
- `analyze_control_flow` — reachability, return statements, and exit points over a statement range

Code generation titles `get_code_actions` returns:
- Members: "Implement interface", "Implement abstract members", "Generate constructor", "Generate Equals and GetHashCode"
- Rewrites: "Extract method", "Inline variable"

#### [03.4.1]-[ANALYZER_TRUST]

`get_diagnostics` returns compiler diagnostics until `includeAnalyzers=true`, which an analyzer diagnostic needs before `get_code_fixes`. `dotnet build <project>` decides whether a project builds.

Solutions named on the server's command line are trusted for the session, every other solution needs `trust_solution`. `get_code_fixes` loads the fix providers as analyzer code and answers `SolutionNotTrusted` on an untrusted solution, compiler diagnostics included.

`analyzerPolicy` in the trust file (`roslyn-codelens/trust.json` under the user's application data directory, read at server start) selects the analyzer assemblies that load. `nuget-and-solution-bin`, the default, accepts `~/.nuget/packages`, the SDK directory, and a `bin` or `obj` path under the solution, `strict` drops the solution paths, `all` accepts every path. `nuget-and-solution-bin` spells `~/.nuget/packages` literally and reads no `globalPackagesFolder` from `NuGet.config`. Package analyzers restored to a relocated folder load under `all` alone, and `get_diagnostics` misses their diagnostics under the other policies.

Analyzers run under `.editorconfig` severities with no analyzer option values. Style analyzers that read an option (`IDE0055` formatting) report against Roslyn defaults, their `get_diagnostics` items are no finding. `dotnet format style <project> --verify-no-changes` decides style findings and `dotnet format whitespace <project> --verify-no-changes` formatting findings, each without `--verify-no-changes` writes its fixes.

Analyzer assemblies built against a newer Roslyn than the server bundles do not load, and `unreliable.loadDiagnostics` in a `get_diagnostics` summary names each one as `ReferencesNewerCompiler`. Under a preview SDK, `get_diagnostics` omits `CodeStyle` (`IDE*`) diagnostics until a server release bundles the SDK's Roslyn, and `dotnet format style --verify-no-changes` reports them, as a build reports `IDE*` rules only under `EnforceCodeStyleInBuild=true`, which the SDK defaults to `false`.

When a call returns `SolutionNotTrusted`, confirm with the user that analyzer DLLs can run in-process, then call `trust_solution` and rerun the call. `scope` `persistent` writes the path to the trust store, and `addRoot` with a directory trusts every solution below it.

### [03.5]-[EXCEPTION_ANALYSIS]

- `get_exception_flow` — `escapes`, the `path`, and the catch site per exception raised by a method or its callees
    - `origin` is `thrown` for a source throw site, or `documented` for an `exception` XML tag on a metadata callee
    - Catches with a `when` filter count as passed, and `hasFilter: true` marks an exception that met one
    - Throws inside a lambda or local function are excluded, and `find_throw_sites` includes them
- `find_throw_sites` — throws of one exception type across the solution
    - `includeDerived` matches subclasses, a rethrowing `throw;` resolves to the enclosing catch's type
- `find_catch_blocks` — each `catch` for a type with `hasFilter`, `rethrows`, and `isEmpty`
    - `includeBaseClauses` adds `catch (Exception)` and general `catch`
    - Silent swallowing reads as `isEmpty: true, rethrows: false`

Exception tools read explicit `throw` statements, and implicit run-time exceptions (null dereference, division by zero) and reflection-invoked throws stay unreported. `get_exception_flow` resolves each call to its declared symbol and models an `async` method as synchronous, which matches an awaited call and misses fire-and-forget (`_ = M();`).

### [03.6]-[CODE_QUALITY]

- `get_project_health` — counts and top hotspots per quality dimension, `hotspotsPerDimension` at 0 gives counts alone
- `find_unused_symbols` — symbols with no reference, with exclusion counts in `summary.filteredOut`
    - Test methods, MCP tool entry points, source-generator output, MEF-composed services, and interop-laid-out fields are excluded
- `find_async_violations` — sync-over-async, `async void` outside an event handler, missing `await`, and fire-and-forget tasks
- `find_disposable_misuse` — method locals at risk of leaking (warning) and discarded disposable factory calls (error)
    - Ownership transfer through an argument goes undetected
- `find_god_objects` — types over every size threshold and one coupling threshold, which leaves out a large isolated class
- `check_architecture` — layering rules supplied inline over namespaces or projects
    - `forbid` (`Api.*` to `Infrastructure.*`) catches the expected violation, `allowOnly` (`Api.*` to `Application.*`) catches the rest
    - `allowOnly` checks edges into solution code alone, framework namespaces and generator output stay unchecked unless `forbid` names them

`get_complexity_metrics` rows hold complexity per member (methods, constructors, properties, indexers, operators):
- `complexity` — cyclomatic, the number of independent paths through the member
- `cognitive` — how hard the member is to follow, 0 when nothing branches, ranks refactoring work
    - Nesting costs extra, a whole `switch` costs 1, `else`/`else if` cost 1 with no nesting penalty
    - Flat 20-case dispatch and 4 nested `if` levels share one cyclomatic number and differ in cognitive
- `maxNesting` — deepest control structure, lambda and local-function bodies included

`metric` selects the number that `threshold` and the sort use.

### [03.7]-[SOURCE_GENERATORS]

Location-returning results hold an `isGenerated` flag, and the next compile rewrites generator output. Read the flag before editing a match. `get_generated_code` returns generated source by generator or by file path.

### [03.8]-[EXTERNAL_ASSEMBLIES]

Assemblies resolve when the loaded solution references them, and others need a `PackageReference` or a `Reference` in a project, then `rebuild_solution`:
- `get_nuget_dependencies` — exact assembly names the other tools take
- `inspect_external_assembly` — namespace tree with type counts, then one namespace under `mode: "namespace"` with `namespaceFilter`
- `peek_il` — IL of a method by fully qualified name with parameter types

External types resolve by name in `go_to_definition`, `get_symbol_context`, `get_type_overview`, and `get_type_hierarchy`, and `find_references`, `find_callers`, and `find_implementations` find the code that uses them.

### [03.9]-[SOLUTION_MANAGEMENT]

Solutions named on the server's command line load with the first one active. With none named, the server loads the `.sln` or `.slnx` found walking up from the working directory. `ROSLYN_CODELENS_OPEN_PROJECT_TIMEOUT_SECONDS` (default `300`) bounds each project's load, a project over it joins `skippedProjects` with `kind: "Timeout"` and the rest of the solution loads. Each loaded solution has one workspace the server serves to every client, a rebuild reaches every client. Writing, creating, deleting, or renaming a `.cs`, `.csproj`, `.props`, or `.targets` file recompiles on the next tool call: a `.cs` edit recompiles its project and dependents, any other change reopens the solution.

- `rebuild_solution` — full reload: reopen the solution, recompile every project, rebuild every index
    - Serves changes the watcher misses: a moved or renamed directory, a `.slnx` edit, and a restore that changed packages or analyzers
- `list_solutions` — loaded solutions and the active one, with `kind` and `reason` per entry of `skippedProjects`
- `start_background_task` — queues `rebuild_solution`, the one tool it accepts, and `get_task_status` reads its result

## [04]-[RESPONSE_ENVELOPE]

Every list-returning tool wraps its results in one envelope:

```json
{
    "items": [...],
    "totalCount": 142,
    "truncated": false,
    "limit": 500,
    "summary": { ... }
}
```

When `truncated` is `true`, `items` holds the top N in the tool's own sort order (severity-first, worst-first, or by-project). Raise `limit` when missing items change the answer.

Summaries that decide a next step:
- `find_references` — counts `byProject` and `byKind`
- `find_unused_symbols` — `filteredOut` counts per exclusion (tests, MCP tools, generated code, composition, interop)
- `find_uncovered_symbols` — `riskHotspotCount` counts uncovered members with complexity 5 or more
- `get_complexity_metrics` — `max`, `avg`, and `overThreshold` of the selected `metric`, and `maxCognitive`

## [05]-[ERROR_CODES]

Tools that cannot proceed answer `isError: true` with a JSON body of `{ code, message, details? }`, and `code` names the cause to fix:

| [INDEX] | [CODE]               | [MEANING]                                       |
| :-----: | :------------------- | :---------------------------------------------- |
|  [01]   | `SymbolNotFound`     | Type, method, or property did not resolve       |
|  [02]   | `SolutionNotTrusted` | Analyzers requested before `trust_solution` ran |
|  [03]   | `AmbiguousMatch`     | Many matches, listed in `details.matches`       |
|  [04]   | `FileNotFound`       | File path or baseline does not exist            |
|  [05]   | `ProjectNotFound`    | Solution name did not match                     |
|  [06]   | `InvalidArgument`    | Malformed or unsupported caller input           |
|  [07]   | `Internal`           | Unexpected, `message` has the exception text    |
