---
name: coding
description: "Write and review TypeScript with Effect, Schema, algebraic data types, pure expression control flow, and single-export module design"
---

# [TYPESCRIPT_CODING]

TypeScript and `effect` design rules from domain model to module boundary.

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

Modules are designed and rebuilt in dependency order:
1. Model domain states as products and sums with invariants in their types (`Schema.Opaque`, `Schema.Class`, `Data.TaggedEnum`, `Newtype`)
2. Decode untrusted data once at its boundary with `Schema` and `Config`, so functions inside take domain types
3. Write branches and transforms as total expressions (`flow`, `Match`, `Filter`, `Option`, `Result`)
4. Return expected failures as `Schema.TaggedError` reason unions, and keep defects for violated invariants
5. Hold resources and external dependencies behind `Context.Service`, `Scope`, and `Layer`, run once at the entry point
6. Export one class, service, schema, or record per module

## [02]-[BASELINE]

Code compiles under `erasableSyntaxOnly`, `verbatimModuleSyntax`, `exactOptionalPropertyTypes`, and `noUncheckedIndexedAccess`, and each pattern below has one rebuild:

| [INDEX] | [ANTI_PATTERN]                                             | [REBUILD]                                                             |
| :-----: | :--------------------------------------------------------- | :-------------------------------------------------------------------- |
|  [01]   | Alias of a named, generic, function, or record schema type | Type at its use, a record named by `Schema.Opaque` or `Schema.Class`  |
|  [02]   | DTO, `Input`, or `Patch` copy of an owner                  | `mapFields` over `Struct.pick`, `Struct.omit`, or `Struct.map`        |
|  [03]   | Paired booleans, or a tag beside optional fields           | One `Schema.TaggedUnion` case per state with its own fields           |
|  [04]   | `key?: T \| undefined`                                     | `Schema.optionalKey`, or a case where absence names a state           |
|  [05]   | `as unknown as T`, `any`, `!`                              | Decoder, refinement, or signature that proves the type                |
|  [06]   | String compared or split to choose behavior                | Literal union or `Schema.TemplateLiteralParser`, decoded once         |
|  [07]   | `switch` or `if` chain on a literal                        | Table read by key, or `Match.tagsExhaustive` on a tagged union        |
|  [08]   | Flag parameter                                             | Case of the input union, or one named operation per mode              |
|  [09]   | `Option.isSome(x) ? f(x.value) : z`                        | `Option.match`, `Option.map`, or `Option.all` of both                 |
|  [10]   | `Option` match with `Function.constVoid` callback          | Pure fold reported once at boundary, or predicate on shared adapter   |
|  [11]   | `Match.type`, `Schema.is`, `RegExp` per call               | Bind at module or init scope, outside loops, recursion, and callbacks |
|  [12]   | `for` and `while` loops, `.push`                           | Member naming the loop shape                                          |
|  [13]   | `Readonly<{ … }>`                                          | `readonly` on each property                                           |
|  [14]   | `Effect.acquireUseRelease` around known steps              | `Effect.acquireRelease` or `acquireDisposable` under `Effect.scoped`  |
|  [15]   | `Effect.runSync` inside a library                          | Returned `Effect`, run at the entry point                             |
|  [16]   | Utility module with many exports, `X as Y` rename          | One export per concept with its operations as members, imported as is |

## [03]-[CONTROL_FLOW]

Conditionals fitting a row take its member, and other two-arm choices stay one ternary:

| [INDEX] | [NATIVE]                                   | [EXPRESSION]                                                                     |
| :-----: | :----------------------------------------- | :------------------------------------------------------------------------------- |
|  [01]   | `a > b ? a : b`, range clamps              | `Number.max`, `Number.clamp`, `Order.max(order)`, `Order.clamp(order)`           |
|  [02]   | `xs.length === 0 ? z : f(xs)`              | `Array.match({ onEmpty, onNonEmpty })`, its arm typed non-empty                  |
|  [03]   | `x === undefined ? z : f(x)`               | `UndefinedOr.match`, `UndefinedOr.map`, `Option.fromNullishOr` at the boundary   |
|  [04]   | `x === undefined ? [] : [x]` or `{ x }`    | `Array.fromNullishOr(x)`, `Struct.pick(owner, ['x'])`, `Record.getSomes({ x })`  |
|  [05]   | `Array.isArray(x) ? x : [x]`               | `Array.ensure(x)`                                                                |
|  [06]   | `test(x) ? Option.some(x) : Option.none()` | `Option.liftPredicate`, `Result.liftPredicate`, a ternary over another value     |
|  [07]   | Invalid input refused by a guard           | `Schema.makeFilter` in the decoder, `Result.filterOrFail`, `Effect.filterOrFail` |

Statements deciding whether work runs stay statements, as a combinator drops type narrowing and hides its condition:

| [INDEX] | [COMBINATOR]                                             | [STATEMENT]                                                                  |
| :-----: | :------------------------------------------------------- | :--------------------------------------------------------------------------- |
|  [01]   | `Effect.when(run, Effect.succeed(test))`                 | `if (test) { yield* run; }`, `Effect.when` for a condition that is an effect |
|  [02]   | `Option.match` or `Option.map` with an arm doing nothing | `if (Option.isSome(found)) { yield* run(found.value); }`                     |
|  [03]   | Main path nested in an `onSome` or `onSuccess` arm       | `if (Option.isNone(found)) { return yield* error; }` before it               |

## [04]-[OUTCOMES]

Absence, failure, and termination each have a type in the signature:

| [INDEX] | [OUTCOME]                  | [TYPE]            | [HANDLING]                                                |
| :-----: | :------------------------- | :---------------- | :-------------------------------------------------------- |
|  [01]   | Present or absent value    | `Option<A>`       | `Option.match`, `Option.map`, `Option.flatMap`            |
|  [02]   | Pure fallible computation  | `Result<A, E>`    | `Result.match`, `Result.gen`, `Result.all`                |
|  [03]   | Effectful fallible step    | `Effect<A, E, R>` | `Effect.catchReasons`, `Effect.catchTag`, `catchFilter`   |
|  [04]   | Completed fiber            | `Exit<A, E>`      | `Exit.match`                                              |
|  [05]   | Every reason a fiber ended | `Cause<E>`        | `Cause.squash`, `Cause.pretty`, `Cause.hasInterruptsOnly` |
|  [06]   | Violated invariant         | Defect            | `Effect.die`, reported once at the entry point            |

## [05]-[MODULES]

Module boundaries stay flat, erasable, and free of side effects:
- Imports name members of a package root (`import { Effect } from 'effect'`)
- Evaluation declares values alone, IO and caches starting inside a service's `make`
- Erasable declarations: unions and `const` records for enums, modules for namespaces, class fields for parameter properties
- Shared modules take product facts, schemas, and paths as arguments

[SIBLING_SKILLS]:
- Use `typescript:node` for the Node runtime, configuration files, and `@effect/platform-node`
- Use `typescript:transport` for HTTP, RPC, sockets, and GraphQL
- Use `typescript:ui` for browser and terminal interfaces
- Use `typescript:effect` for Effect's domain modules
- Use `typescript:testing` for tests
- Use `typescript:debugging` for runtime faults and slow type checks
