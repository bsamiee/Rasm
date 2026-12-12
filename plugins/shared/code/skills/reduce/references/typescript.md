# [TYPESCRIPT]

TypeScript targets hold `.ts`, `.mts`, `.cts`, and `.tsx` files of projects the workspace manifest lists. Placeholders: `<project>` names a project folder holding `package.json`, `<target>` names a target folder under `<roots>`, `<paths>` files each pass touches, `<dir>` session scratch folder, `<roots>` folders holding TypeScript code, and `<config>` the checker configuration folder.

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

TypeScript targets read core packages, standard library declarations, and host SDKs every session at lockfile-resolved releases, whatever the target imports. Package reads, one command per step:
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
rg '^export (declare )?(const|function|class|type|interface|namespace)' node_modules/<pkg>/dist/<module>.d.ts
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
rg -n '^export (const|function|class|type|interface)\s+\w+' <paths> | sort
rg -n '^export const [A-Z0-9_]+\b' <paths>
rg -n "from ['\"].*<module>['\"]" <roots>
rg -nw '<name>' .
jscpd --config <config>/jscpd.json --similarity 0.6 --min-nodes 60 --format typescript --reporters json --output <dir>/jscpd <roots>
jq -r --arg t "$PWD/<target>/" '[.duplicates[] | select((.firstFile.name | startswith($t)) or (.secondFile.name | startswith($t)))] | sort_by(-(.lines * .similarity))[] | "\(.lines)\t\(.similarity)\t\(.firstFile.name):\(.firstFile.start)\t\(.secondFile.name):\(.secondFile.start)"' <dir>/jscpd/jscpd-report.json
rg -n '\b(if|switch|for|while|catch)\s*\(|\b(else|try|do)\s*\{' <paths>
```

Command outputs read by their own rules:
- Outline: run once over all target paths together to load rule catalogs once
- Importers: confirm text matches with compiler symbol resolution (`tsc --noEmit` after trial edits or language-service references)
- Clones: `jscpd` exits 1 whenever a duplicate prints; parse `<dir>/jscpd/jscpd-report.json` regardless
- Nesting: pair the branch regex with AST or linter max-depth checks to catch nested ternaries and deep callbacks

## [04]-[MECHANISMS]

TypeScript states each domain concept once through algebraic classes, schemas, and expression combinators. Reductions collapse multi-export utility modules, `typeof` cascades, and branching statements into single declarations. Root compiler settings (`erasableSyntaxOnly`, `verbatimModuleSyntax`, `exactOptionalPropertyTypes`, `noUncheckedIndexedAccess`, `noImplicitOverride`, `noPropertyAccessFromIndexSignature`) enforce erasable ESM output.

[NAMES]:
- Single export: export one primary class, service, schema, or namespace object per file, keeping companion helpers as statics
- Companion types: share one identifier between value and type (`class X extends Schema.Opaque<X>()(…) {}`, `export { X }`)
- Zero aliasing: omit `import`/`export { X as Y }`, `import * as`, `export *`, and destructure renames (`{ root: cwd }`)
- Literal ownership: define finite string unions once through `Schema.Literals`, reusing `.literals` for config and ordering

[DERIVATION]:
- Schema classes: replace `Schema.Struct` with `typeof X.Type` by `Schema.Opaque`, `Schema.Class`, or `Schema.TaggedClass`
- Union variants: extract cases through `Data.TaggedEnum.Value<U, 'Tag'>` and `Item['field']`, deleting `typeof X.cases.Y.Type` cascades
- Service shapes: read shapes through `MyService['Service']` instead of duplicating interfaces or calling `Context.Service.Shape<typeof S>`
- Entity projections: replace parallel wire, insert, update, and public structs with `Model.Class` and `VariantSchema.make`
- Algebraic instances: derive `Order`, `Equivalence`, `Reducer`, and `Differ` from schemas, structs, and `Newtype` helpers

[RESULTS]:
- Total outcomes: replace nullable flags and sentinel returns with `Option`, `Result`, and `Effect`
- Domain errors: merge sibling classes into one `Schema.TaggedError` over a `reason` union, one static deriving `message`, never a call-site sentence
- Recovery: handle failures via `Effect.catchTag`, `catchReason`, `catchReasons`, `unwrapReason`, and `catchFilter`
- Scoped cleanup: replace `Effect.acquireUseRelease` with `Effect.acquireRelease` or `Effect.acquireDisposable` inside `Effect.scoped`

[EXPRESSIONS]:
- Exhaustive dispatch: replace `if`/`else`, `switch`, and nested ternaries with `Match` (`tagsExhaustive`, `whenFilter`, `fn`) or handler tables
- Filter algebra: replace ad-hoc guards and casts with `Filter` and `Predicate` combinators
- Iteration: replace loops, `let`, and `.push` accumulators with `Array.map`, `filterMap`, `mapAccum`, `unfold`, `Stream.paginate`, and `Reducer`
- Traced effects: wrap operations with `Effect.fn`, `Effect.fnUntraced`, or `Effect.fnUntracedEager`, attaching transforms as trailing arguments

Host rules apply where a runtime or compiler restricts syntax, each proved by one probe build:
- Erasable syntax: `enum`, runtime `namespace`, and constructor parameter properties fail compilation under `erasableSyntaxOnly`
- Exact optionality: keep omitted keys (`Schema.optionalKey`) distinct from `undefined` (`Schema.optional`) under `exactOptionalPropertyTypes`
- Host compatibility: verify Web, Worker, and embedded host globals against target runtime types before using runtime-specific built-ins

## [05]-[PATTERNS]

TypeScript code repeats patterns below, each a candidate the map confirms before any rebuild. Rows hold defects checkers miss, from language nature first and code idioms second:

| [INDEX] | [PATTERN]                     | [LOOK_FOR]                                     | [REBUILD]                                            |
| :-----: | :---------------------------- | :--------------------------------------------- | :--------------------------------------------------- |
|  [01]   | Shuffled indirection          | Single-caller forwarding helpers or aliases    | Delete wrapper and update callers directly           |
|  [02]   | Forwarded or renamed members  | `detect: X.detect`, `read: readClipboard`      | Declare in place or read through the owner           |
|  [03]   | Positional parameter lists    | Over 3 positional or `(...[a, b, c])`          | Options record keyed by role                         |
|  [04]   | Product facts in shared libs  | Hardcoded product names, schemas, or paths     | Parameterize operations over caller data/seams       |
|  [05]   | Redundant service layers      | Single-impl `Context.Service`, no resource     | Replace with pure functions or statics               |
|  [06]   | Parallel name families        | Sibling `Foo`, `FooSchema`, `makeFoo`, `isFoo` | Collapse into `Schema.Opaque` or `Schema.Class`      |
|  [07]   | Parallel tag maps and scans   | Repeated `Array.find` or split tag maps        | Index via `Record.fromIterableBy` or one table       |
|  [08]   | Non-shrinking error recovery  | Partial `catchReason` leaving wrapper in `E`   | Exhaust reasons, add `orElse`, or `unwrapReason`     |
|  [09]   | `Effect.void` branch arms     | `Effect.void` as ternary or `Match` arm        | `if (flag) { yield* effect; }`                       |
|  [10]   | Match-per-step pipes          | Pipe of `Match` or `Option.match` per step     | `zipWith`, `tap`, `filterOrFail`, `catchTag`, `when` |
|  [11]   | Redundant boundary decoding   | Re-validating domain values via `Struct`       | Decode once at boundary, pass domain classes         |
|  [12]   | Duplicated entity DTOs        | Separate create, update, wire, and DB structs  | Derive via `Model.Class` or `VariantSchema`          |
|  [13]   | Hand-rolled domain algorithms | Custom diffs, tries, graphs, semver, ratios    | `TextDiff`, `Trie`, `Graph`, `SemVerRange`           |
|  [14]   | Ad-hoc locks and caches       | Module `Map` caches, locks, polling loops      | `Effect.tx`, `Cache`, `RcMap`, `Pool`                |

Rows hold under conditions below:
- Single-implementation services: keep `Context.Service` when tests substitute doubles or startup acquires a scoped handle
- Imperative host adapters: leave `void` statements intact only where foreign callback signatures forbid returning values
- Host callbacks: keep parameter lists a host fixes past 3 (`String.replaceAll` replacers, visitor and device callbacks, `override` members)
- Explicit boundary codecs: keep a second decode only when crossing a trust boundary (network, disk, host IPC)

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
