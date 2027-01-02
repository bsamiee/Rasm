# [TYPESCRIPT]

Follow the workspace manifest and the consuming project's runtime and compiler settings for TypeScript and JavaScript targets.

## [01]-[SKILLS]

Use the coding skill for the language and the focused skills for the work the target does.

| [INDEX] | [TARGET]                        | [SKILLS]                          | [CONDITION]                                      |
| :-----: | :------------------------------ | :-------------------------------- | :----------------------------------------------- |
|  [01]   | Any TypeScript                  | `typescript:typescript-coding`               | Every target, whatever it imports                |
|  [02]   | Node runtime, configs, builds   | `typescript:node`                 | `node:*`, `package.json`, `tsconfig`, builds     |
|  [03]   | HTTP, RPC, sockets, GraphQL     | `typescript:transport`            | Network APIs, clients, servers, sockets          |
|  [04]   | Web, SSR, CSS, OpenTUI, UI kit  | `typescript:typescript-ui`                   | `effect/ui*`, reactivity, UI rendering           |
|  [05]   | Platform, SQL, AI, CLI, crypto  | `typescript:effect`               | Effect domain modules or hand-rolled equivalents |
|  [06]   | Runtime inspection and profiles | `typescript:typescript-debugging`            | Runtime failures, leaks, compiler profiles       |
|  [07]   | Host application scripts        | `<host>:coding`                   | Imports host SDK or application globals          |
|  [08]   | Tests                           | `typescript:typescript-testing`, `code:test` | Test suite, or pass changing one                 |

`typescript:typescript-coding` routes language forms and effects to their relevant references.

## [02]-[SOURCES]

Follow `package.json` exports to the declaration selected by the consuming project. A subpath can expose operations absent from the root. For Effect, read the relevant domain and platform declarations, including the schemas, combinators, and errors they share.

- Built-ins: use the target's TypeScript libraries, runtime types, and ambient host declarations to determine which globals exist
- Workspace: follow internal imports to their source. Published declarations describe the public surface and can lag an edit
- Dependencies: compare the project's direct dependencies with catalog entries when a capability falls outside current imports

## [03]-[MAPPING]

Resolve references through the language service, including re-exports, type queries, and dynamic imports. Trace keys, error tags, and module paths used as text across manifests, generated inputs, and consumers.

Read similar names together. A schema, its inferred type, and its constructors can share a declaration. Keep independent behavior and distinguish a missing property from a property set to `undefined`.

For nested callbacks, trace the returned expression, effects, and recovery scope. A shared resource must remain live through its last use.

## [04]-[MECHANISMS]

TypeScript states each domain concept once through schemas, tagged unions, and classes. Reductions collapse utility modules, repeated types, and branch chains into single declarations. Root compiler settings (`erasableSyntaxOnly`, `verbatimModuleSyntax`, `exactOptionalPropertyTypes`, `noUncheckedIndexedAccess`, `noImplicitOverride`, `noPropertyAccessFromIndexSignature`) enforce erasable ESM output.

[NAMES]:
- Module exports: name the primary class, service, or schema and keep its companion declarations in the same file
- Companion types: share one identifier between value and type (`type X = typeof X.Type` beside `const X`, `export { X }`)
- Zero aliasing: omit `import`/`export { X as Y }`, `import * as`, `export *`, and destructure renames (`{ root: cwd }`)
- Literal ownership: define finite string unions once through `Schema.Literals`, reusing `.literals` for config and ordering

[DERIVATION]:
- Schema types: read a record as `typeof X.Type`, and keep `Schema.Opaque` or `Schema.Class` for members, a brand, or a type callers name
- Union variants: read a case as `typeof X.cases.Y.Type` from a schema union and `Data.TaggedEnum.Value<U, 'Tag'>` from a data enum
- Service shapes: read shapes through `MyService['Service']` instead of duplicating interfaces or calling `Context.Service.Shape<typeof S>`
- Entity projections: replace parallel wire, insert, update, and public structs with `Model.Class` and `VariantSchema.make`
- Algebraic instances: derive `Order`, `Equivalence`, `Reducer`, and `Differ` from schemas, structs, and `Newtype` helpers

[RESULTS]:
- Total outcomes: replace nullable flags and sentinel returns with `Option`, `Result`, and `Effect`
- Domain errors: merge sibling classes into one `Schema.TaggedError` over a `reason` union, one static deriving `message`, never a call-site sentence
- Recovery: handle failures via `Effect.catchTag`, `catchReason`, `catchReasons`, `unwrapReason`, and `catchFilter`
- Scoped cleanup: use `Effect.acquireRelease` or `Effect.acquireDisposable` in `Effect.scoped` when release belongs to that scope
- Narrower lifetime: keep `Effect.acquireUseRelease` when the resource must be released at the end of one operation

[EXPRESSIONS]:
- Exhaustive dispatch: replace `if`/`else`, `switch`, and nested ternaries with `Match` (`tagsExhaustive`, `whenFilter`, `fn`) or handler tables
- Filter algebra: replace ad-hoc guards and casts with `Filter` and `Predicate` combinators
- Iteration: replace loops, `let`, and `.push` accumulators with `Array.map`, `filterMap`, `mapAccum`, `unfold`, `Stream.paginate`, and `Reducer`
- Traced effects: wrap operations with `Effect.fn`, `Effect.fnUntraced`, or `Effect.fnUntracedEager`, attaching transforms as trailing arguments

Host rules apply where a runtime or compiler restricts syntax:
- Erasable syntax: `enum`, runtime `namespace`, and constructor parameter properties fail compilation under `erasableSyntaxOnly`
- Exact optionality: keep omitted keys (`Schema.optionalKey`) distinct from `undefined` (`Schema.optional`) under `exactOptionalPropertyTypes`
- Host compatibility: verify Web, Worker, and embedded host globals against target runtime types before using runtime-specific built-ins

## [05]-[PATTERNS]

TypeScript code repeats patterns below, each a candidate the map confirms before any rebuild. Rows hold defects checkers miss, from language nature first and code idioms second:

| [INDEX] | [PATTERN]                     | [LOOK_FOR]                                     | [REBUILD]                                            |
| :-----: | :---------------------------- | :--------------------------------------------- | :--------------------------------------------------- |
|  [01]   | Forwarded or renamed members  | `detect: X.detect`, `read: readClipboard`      | Declare in place or read through the owner           |
|  [02]   | Positional parameter lists    | Arguments callers distinguish only by position | Options record keyed by role                         |
|  [03]   | Product facts in shared libs  | Hardcoded product names, schemas, or paths     | Parameterize operations over caller data/seams       |
|  [04]   | Redundant service layers      | Single-impl `Context.Service`, no resource     | Replace with pure functions                          |
|  [05]   | Parallel name families        | Sibling `Foo`, `FooSchema`, `makeFoo`, `isFoo` | One schema `Foo` with its `make` and `Schema.is`     |
|  [06]   | Parallel tag maps and scans   | Repeated `Array.find` or split tag maps        | Index via `Record.fromIterableBy` or one table       |
|  [07]   | Non-shrinking error recovery  | Partial `catchReason` leaving wrapper in `E`   | Exhaust reasons, add `orElse`, or `unwrapReason`     |
|  [08]   | Match-per-step pipes          | Pipe of `Match` or `Option.match` per step     | `zipWith`, `tap`, `filterOrFail`, `catchTag`, `when` |
|  [09]   | Redundant boundary decoding   | Re-validating domain values via `Struct`       | Decode once at boundary, pass domain values          |
|  [10]   | Duplicated entity DTOs        | Separate create, update, wire, and DB structs  | Derive via `Model.Class` or `VariantSchema`          |
|  [11]   | Hand-rolled domain algorithms | Custom diffs, tries, graphs, semver, ratios    | `TextDiff`, `Trie`, `Graph`, `SemVerRange`           |
|  [12]   | Ad-hoc locks and caches       | Module `Map` caches, locks, polling loops      | `Effect.tx`, `Cache`, `RcMap`, `Pool`                |
|  [13]   | Class behind another's static | `static readonly Line = Line`, `Line` private  | Export the class, or make it a schema value          |

Rows hold under conditions below:
- Single-implementation services: keep `Context.Service` when tests substitute doubles or startup acquires a scoped handle
- Host callbacks: keep parameter lists the host fixes (`String.replaceAll` replacers, visitors, device callbacks, and overrides)
- Explicit boundary codecs: keep a second decode only when crossing a trust boundary (network, disk, host IPC)
