---
name: coding
description: "Write and review TypeScript with Effect, Schema, algebraic data types, pure expression control flow, and single-export module design"
---

# [TYPESCRIPT_CODING]

Core TypeScript and `effect` design rules: algebraic domain models, total expression control flow, typed failures, scoped resources, and single-export modules.

[REFERENCES]:
- [01]-[TYPES](references/types.md): Nominal types, algebraic unions, type derivation, variance, and compiler-checked generics
- [02]-[SCHEMA](references/schema.md): Validation, codecs, model variants, recursive unions, optionality, and schema compilation
- [03]-[EXPRESSIONS](references/expressions.md): Pipelines, pattern matching, filter and predicate algebras, dispatch tables, and traced functions
- [04]-[RESULTS](references/results.md): Typed outcomes, error reporting, reason handling, traversal accumulation, and boundary wrapping
- [05]-[DATA](references/data.md): Pure state transitions, persistent collections, optics, orders, reducers, domain values, and diffs
- [06]-[SERVICES](references/services.md): Service keys, configuration providers, scoped lifetimes, layer graphs, and managed runtimes
- [07]-[CONCURRENCY](references/concurrency.md): Fibers, streams, software transactional memory, coordination, caches, schedules, and execution plans
- [08]-[ALGORITHMS](references/algorithms.md): Graphs, tries, hash rings, codegen, tree indexing, fixed points, and span edits

## [01]-[SEQUENCE]

Design and refactor every module in dependency order:
1. Model domain states as algebraic products and sums (`Schema.Opaque`, `Schema.Class`, `Data.taggedEnum`, `Newtype`), encoding invariants in types
2. Parse untrusted data once at boundaries with `Schema` codecs and `Config`, keeping internal signatures free of raw primitives and `unknown`
3. Express branching and transforms as total expressions (`pipe`, `flow`, `Match`, `Filter`, `Option`, `Result`), free of imperative control flow
4. Route expected failures through `Schema.TaggedError` reason unions, reserving defects for violated invariants and reporting through `ErrorReporter`
5. Isolate resources and external dependencies behind `Context.Service`, `Scope`, and `Layer`, executing composed graphs once at entry points
6. Export one primary symbol per file without import or export aliasing, routing host, transport, and interface code to focused sibling skills

## [02]-[BASELINE]

Strict compiler flags (`erasableSyntaxOnly`, `verbatimModuleSyntax`, `exactOptionalPropertyTypes`, `noUncheckedIndexedAccess`, `noImplicitOverride`, `noPropertyAccessFromIndexSignature`) and pure `Effect` semantics replace imperative patterns directly:

| [INDEX] | [ANTI_PATTERN]                           | [REBUILD]                                                                  |
| :-----: | :--------------------------------------- | :------------------------------------------------------------------------- |
|  [01]   | `if`/`else` and nested ternaries         | `Match`, `Option.match`, `Result.match`, `Filter`, or handler table        |
|  [02]   | `typeof X.Type` and `X.cases.Y.Type`     | `Schema.Opaque`, `Schema.Class`, `Data.TaggedEnum.Value`, `S['Service']`   |
|  [03]   | `import` or `export { X as Y }` aliasing | Direct names                                                               |
|  [04]   | Multi-export utility modules             | Single primary export per file, helpers as statics or namespace members    |
|  [05]   | `Effect.acquireUseRelease`               | `Effect.acquireRelease` or `Effect.acquireDisposable` with `Effect.scoped` |
|  [06]   | `Effect.runSync` inside libraries        | Return `Effect` values and execute once at composition roots               |
|  [07]   | `Option.isSome(x)` then `x.value`        | `Option.match`, `Option.map`, `Option.flatMap`, or `Option.getOrElse`      |
|  [08]   | `for`/`while` loops and `.push` mutation | `Array.map`, `filterMap`, `mapAccum`, `unfold`, `Stream.paginate`          |
|  [09]   | `Readonly<{ … }>` type wrappers          | `readonly` property modifiers on interfaces, classes, and `Schema.Struct`  |
|  [10]   | Stringly dispatch and `switch` on tags   | Typed handler records keyed by union tag or `Match.tagsExhaustive`         |

## [03]-[CONTROL_FLOW]

Select one expression combinator matching control shape:

| [INDEX] | [SITUATION]                       | [EXPRESSION]                                                                 |
| :-----: | :-------------------------------- | :--------------------------------------------------------------------------- |
|  [01]   | Transform values in stages        | `pipe(value, f, g)` or point-free `flow(f, g)`                               |
|  [02]   | Branch on tagged union or literal | `Match.tagsExhaustive`, `Match.literalsExhaustive`, `Data.taggedEnum`        |
|  [03]   | Branch on predicates or filters   | `Match.type<T>()`: `when` with `exhaustive`, `whenFilter` with `orElse`      |
|  [04]   | Filter and narrow in one pass     | `Filter.compose`, `Filter.tagged`, `Array.filterMap`, `Option.liftPredicate` |
|  [05]   | Map union tags to behavior        | Handler record keyed by tag with bivariant method signatures                 |
|  [06]   | Sequence effectful steps          | `Effect.fn('Name')(function* (…) { … })` or `Effect.fnUntracedEager`         |
|  [07]   | Iterate until fixed point         | `Stream.paginate`, `Array.unfold`, or `Effect.repeat` with `Schedule`        |

## [04]-[OUTCOMES]

Represent absence, failure, and termination in types in place of sentinel values or thrown exceptions:

| [INDEX] | [OUTCOME]                 | [TYPE]            | [HANDLING]                                              |
| :-----: | :------------------------ | :---------------- | :------------------------------------------------------ |
|  [01]   | Present or absent value   | `Option<A>`       | `Option.match`, `Option.map`, `Option.flatMap`          |
|  [02]   | Pure fallible computation | `Result<A, E>`    | `Result.match`, `Result.gen`, `Result.all`              |
|  [03]   | Effectful fallible step   | `Effect<A, E, R>` | `Effect.catchTag`, `Effect.catchReason`, `catchFilter`  |
|  [04]   | Terminal fiber snapshot   | `Exit<A, E>`      | `Exit.match`, `Cause.hasInterruptsOnly`                 |
|  [05]   | Structured failure tree   | `Cause<E>`        | `Cause.squash`, `Cause.pretty`, `ErrorReporter.report`  |
|  [06]   | Violated invariant        | Defect            | `Effect.die`, log at root via `tapCause`, never recover |

## [05]-[MODULES]

Keep module boundaries flat, erasable, and side-effect free:
- Modules export one primary symbol (class, service, schema, or namespace record); companion types share the value name
- Modules import named members (`import { Effect } from 'effect'`) and hold no `import * as`, `import type * as`, `export *`, or `export * as`
- Module evaluation executes pure declarations alone, excluding IO, runtime execution, or module-scope mutable caches
- Declarations stay erasable (no `enum`, runtime `namespace`, or parameter properties) and use `import type` for type-only imports
- Shared library modules stay free of product facts, schemas, or paths, exposing parameterized operations defaulting `E = never, R = never`
- Refactors delete removed forms and adjust callers directly, never shuffling deleted APIs into wrappers, aliases, or forwarding helpers

[SIBLING_SKILLS]:
- Use `typescript:node` for Node runtime execution, V8 globals, `node:*` built-ins, configuration files, and `@effect/platform-node` layers
- Use `typescript:transport` for HTTP APIs, HTTP clients and servers, RPC, sockets, networking, and GraphQL
- Use `typescript:ui` for Model-View-Update components, HTML SSR, component kits, CSS architecture, reactivity, OpenTUI, and UI DevTools
- Use `typescript:effect` for SQL, persistence, clusters, workflows, event logs, AI, chat, processes, workers, CLI, files, crypto, and telemetry
- Use `typescript:testing` for Vitest, `@effect/vitest`, property testing with `Arbitrary`, and test harnesses
- Use `typescript:debugging` for runtime inspection, source maps, `FiberDiagnostics`, compiler profiling, and DevTools MCP
