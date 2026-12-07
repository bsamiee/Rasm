# [TYPESCRIPT]

TypeScript targets hold `.ts`, `.mts`, `.cts`, and `.tsx` files of projects the workspace manifest lists. Placeholders: `<project>` names a project folder holding `package.json`, `<paths>` files each pass touches, `<dir>` session scratch folder, `<roots>` folders holding TypeScript code, and `<config>` the checker configuration folder.

## [01]-[SKILLS]

Core TypeScript skills load for every target regardless of imports, and focused skills load for each domain the target touches or writes by hand:

| [INDEX] | [TARGET]                        | [SKILLS]                          | [CONDITION]                                      |
| :-----: | :------------------------------ | :-------------------------------- | :----------------------------------------------- |
|  [01]   | Any TypeScript                  | `typescript:coding`               | Every target, whatever it imports                |
|  [02]   | Node runtime, configs, builds   | `typescript:node`                 | `node:*`, `package.json`, `tsconfig`, builds     |
|  [03]   | HTTP, RPC, sockets, GraphQL     | `typescript:transport`            | Network APIs, clients, servers, sockets          |
|  [04]   | Web, SSR, CSS, OpenTUI, UI kit  | `typescript:ui`                   | `effect/ui*`, reactivity, UI rendering           |
|  [05]   | Platform, SQL, AI, CLI, crypto  | `typescript:effect`               | Effect domain modules or hand-rolled equivalents |
|  [06]   | Runtime inspection and profiles | `typescript:debugging`            | Runtime failures, leaks, compiler profiles       |
|  [07]   | Host application scripts        | `<host>:coding`                   | Imports host SDK or application globals          |
|  [08]   | Tests                           | `typescript:testing`, `code:test` | Test suite, or pass changing one                 |

`typescript:coding` states core language and `effect` forms across its references, each read whole with it.

## [02]-[SOURCES]

TypeScript targets read core packages, standard library declarations, and host SDKs every session at lockfile-resolved releases, whatever the target currently imports. Package reads, one command per step:
1. Version: exact package release resolved in the workspace lockfile and `node_modules/<pkg>/package.json`
2. Exports: every public subpath and entry point in `node_modules/<pkg>/package.json`
3. Core modules: full inventory of `node_modules/effect/dist/*.d.ts` and `effect/schema` before writing helpers by hand
4. Domain modules: full `.d.ts` declarations for each module naming a target job's domain
5. Standard library: V8 and DOM built-in declarations (`lib.esnext*.d.ts`, `@types/node`) for capabilities restated by hand
6. Host SDK: host ambient types and `.d.ts` declarations the target calls or wraps
7. Workspace: internal libraries the target imports, each resolved to its source and read whole
8. Central manifest: workspace dependency catalog and `<project>/package.json` read whole to replace custom wrappers with installed capabilities

```bash
jq -r '.version' node_modules/effect/package.json
jq -r '.exports | keys[]' node_modules/effect/package.json
fd -e d.ts . node_modules/effect/dist
rg '^export declare (const|function|class|type|interface)' node_modules/<pkg>/dist/<module>.d.ts
jq '{dependencies, peerDependencies, devDependencies}' <project>/package.json
```

Reads follow conditions below:
- Subpaths: read `effect/schema`, `effect/http*`, `effect/rpc`, `effect/ui*`, and `@effect/platform-node/*` from exact subpath `.d.ts` files
- Workspaces: resolve workspace package imports to source files in place of compiled `dist/` outputs

## [03]-[MAPPING]

Maps list what each file declares and exports, who imports each symbol, and where duplication or nesting concentrates, one command per step over `<paths>`:
1. Levels: declarations per file at each visibility level, narrowing what a pass collapses
2. Name families: names differing by case, plural, or builder/runner suffixes, read whole before pruning
3. Constants: exported constants traced to every reader and to the declaration owning each value
4. Importers: files importing each module and members read, verified by compiler symbol resolution
5. Text: sites spelling a key, path, literal, or error tag across code, docs, skills, and manifests
6. Like work: clone pairs touching the target across `<roots>`, ranked by lines times similarity
7. Nesting: control-flow depth past one level, deepest first

```bash
ast-grep outline <paths> --view expanded
rg -nw '<name>' .
jscpd --config <config>/jscpd.json --similarity 0.6 --min-nodes 60 --format typescript --reporters json --output <dir>/jscpd <roots>
jq -r --arg t "$PWD/<target>/" '[.duplicates[] | select((.firstFile.name | startswith($t)) or (.secondFile.name | startswith($t)))] | sort_by(-(.lines * .similarity))[] | "\(.lines)\t\(.similarity)\t\(.firstFile.name):\(.firstFile.start)\t\(.secondFile.name):\(.secondFile.start)"' <dir>/jscpd/jscpd-report.json
rg -n '\b(if|else|switch|for|while)\s*\(' <paths>
```

Command outputs read by their own rules:
- Outline: run once over all target paths together to load rule catalogs once
- Clones: `jscpd` exits 1 whenever a duplicate prints; parse `<dir>/jscpd/jscpd-report.json` regardless
- Nesting: imperative `if`/`else`, `switch`, `for`, and `while` sites outside host adapters are primary reduction candidates

## [04]-[MECHANISMS]

TypeScript states each domain concept once through algebraic classes, schemas, and expression combinators. Reductions collapse multi-export utility modules, `typeof` cascades, and branching statements into single declarations. Root compiler settings (`erasableSyntaxOnly`, `verbatimModuleSyntax`, `exactOptionalPropertyTypes`, `noUncheckedIndexedAccess`, `noImplicitOverride`, `noPropertyAccessFromIndexSignature`) enforce erasable ESM output.

[NAMES]:
- Single export: export one primary class, service, schema, or namespace object per file, keeping companion helpers as statics
- Companion types: share one identifier between value and type (`class X extends Schema.Opaque<X>()(…) {}`, `export { X }`)
- Zero aliasing: omit `import`/`export { X as Y }`; use `effect` barrels and namespace imports for non-barrel subpaths (`@effect/platform-node/*`)
- Literal ownership: define finite string unions once through `Schema.Literals`, reusing `.literals` for config and ordering

[DERIVATION]:
- Schema classes: replace `Schema.Struct` with `typeof X.Type` by `Schema.Opaque`, `Schema.Class`, or `Schema.TaggedClass`
- Union variants: extract cases through `Data.TaggedEnum.Value<U, 'Tag'>` and `Item['field']`, deleting `typeof X.cases.Y.Type` cascades
- Service shapes: read shapes through `MyService['Service']` instead of duplicating interfaces or calling `Context.Service.Shape<typeof S>`
- Entity projections: replace parallel wire, insert, update, and public structs with `Model.Class` and `VariantSchema.make`
- Algebraic instances: derive `Order`, `Equivalence`, `Reducer`, and `Differ` from schemas, structs, and `Newtype` helpers

[RESULTS]:
- Total outcomes: replace nullable flags and sentinel returns with `Option`, `Result`, and `Effect`
- Domain errors: consolidate sibling error classes into one `Schema.TaggedError` carrying a typed `reason` union and `ErrorReporter` metadata
- Recovery: handle failures via `Effect.catchTag`, `catchReason`, `catchReasons`, `unwrapReason`, and `catchFilter`
- Scoped cleanup: replace `Effect.acquireUseRelease` with `Effect.acquireRelease` or `Effect.acquireDisposable` inside `Effect.scoped`

[EXPRESSIONS]:
- Exhaustive dispatch: replace `if`/`else`, `switch`, and nested ternaries with `Match` (`tagsExhaustive`, `whenFilter`, `fn`) or handler tables
- Filter algebra: replace ad-hoc guards and casts with `Filter` and `Predicate` combinators
- Iteration: replace loops and `.push` accumulators with `Array.map`, `filterMap`, `mapAccum`, `unfold`, `Stream.paginate`, and `Reducer`
- Traced effects: wrap operations with `Effect.fn`, `Effect.fnUntraced`, or `Effect.fnUntracedEager`, attaching transforms as trailing arguments

Host rules apply where a runtime or compiler restricts syntax, each proved by one probe build:
- Erasable syntax: `enum`, runtime `namespace`, and constructor parameter properties fail compilation under `erasableSyntaxOnly`
- Exact optionality: keep omitted keys (`Schema.optionalKey`) distinct from `undefined` (`Schema.optional`) under `exactOptionalPropertyTypes`
- Host compatibility: verify Web, Worker, and embedded host globals against target runtime types before using runtime-specific built-ins

## [05]-[PATTERNS]

TypeScript code repeats patterns below, each a candidate the map confirms before any rebuild. Rows hold defects checkers miss, from language nature first and code idioms second:

| [INDEX] | [PATTERN]                 | [LOOK_FOR]                                       | [REBUILD]                                          |
| :-----: | :------------------------ | :----------------------------------------------- | :------------------------------------------------- |
|  [01]   | Imperative branching      | `if`/`else`, `switch`, nested ternaries          | `Match`, `Option.match`, `Result.match`, table     |
|  [02]   | `typeof` type cascades    | `typeof X.Type`, `X.cases.Y.Type`                | `Schema.Opaque`, `Class`, `TaggedEnum.Value`       |
|  [03]   | Symbol aliasing           | `import { A as B }`, `export { A as B }`         | Direct names, `effect` barrels, subpath namespaces |
|  [04]   | Multi-export modules      | Utility files exporting unrelated helpers        | One primary export, helpers as statics             |
|  [05]   | Inline acquire-release    | `Effect.acquireUseRelease` calls                 | `acquireRelease` or `acquireDisposable`, `scoped`  |
|  [06]   | Library runtime execution | `Effect.runSync` or `runPromise` outside roots   | Return `Effect`, execute once at entry points      |
|  [07]   | Readonly wrappers         | `Readonly<{ … }>` around object types            | `readonly` modifiers on fields directly            |
|  [08]   | Unchecked guard access    | `Option.isSome(x)` then `x.value`                | `Option.match`, `map`, `flatMap`, `getOrElse`      |
|  [09]   | Mutable loops             | `for`/`while` pushing into local arrays          | `Array.map`, `filterMap`, `mapAccum`, `Reducer`    |
|  [10]   | Duplicated entity DTOs    | Separate create, update, wire, and DB structs    | `Model.Class` or `VariantSchema.make`              |
|  [11]   | Stringly error reasons    | Free-form `reason: string`, manual `_tag` checks | `Schema.TaggedError` with typed `reason` union     |
|  [12]   | Hand-rolled utilities     | Custom diffs, globs, semver, ratios, codegen     | `TextDiff`, `JsonPatch`, `Glob`, `SemVerRange`     |
|  [13]   | Ad-hoc locks and caches   | Module `Map` caches, manual lock ordering        | `Effect.tx` (`Tx*`), `Cache`, `RcMap`, `Pool`      |

Leave imperative statements intact only at thin host-callback adapters where a foreign signature requires synchronous `void` return.

## [06]-[CHECK]

Checks run per pass, each command in its own background call, `<fix>` and `<check>` naming the repository's own fix and check commands:

```bash
<fix> <paths>
<check> <paths>
<host validator over a fresh build>
```

- Scope: repository-wide checks (clone and unused-export scans) stay out of pass checks, as they report findings outside pass paths
- Build: `<check>` runs formatting, linting, typechecking, and tests over each project a change reaches, dependents included
- Manifest: `<paths>` holding `package.json`, `tsconfig*.json`, or lockfiles -> run repository-wide checks
- Host: host-targeted code in `<paths>` -> run the host validator over a fresh build
