---
name: typescript-coding
description: "Use when writing or reviewing TypeScript, covering Effect, Schema, algebraic data types, expression control flow, and module boundaries"
---

# [TYPESCRIPT_CODING]

Functional, expression-oriented TypeScript over `effect`, from domain model to module boundary.

[REFERENCES]:
- [01]-[TYPES](references/types.md): Load when declaring a type, choosing a nominal form, deriving a shape from its owner, or typing a generic
- [02]-[SCHEMA](references/schema.md): Load when writing a schema, codec, model variant, recursive union, optional field, or compiled parser
- [03]-[EXPRESSIONS](references/expressions.md): Load when composing a pipeline, matcher, `Filter`, predicate, dispatch table, or `Effect.fn` function
- [04]-[RESULTS](references/results.md): Load when typing an outcome, declaring or recovering an error, accumulating failures, or wrapping a throw
- [05]-[DATA](references/data.md): Load when writing a state transition, collection, optic, order, reducer, digest, domain value, or diff
- [06]-[SERVICES](references/services.md): Load when declaring a service, configuration, scoped resource, layer graph, or managed runtime
- [07]-[CONCURRENCY](references/concurrency.md): Load when forking fibers, running streams or transactions, coordinating work, caching, or scheduling
- [08]-[ALGORITHMS](references/algorithms.md): Load when building a graph, trie, hash ring, code generator, tree fold, fixed point, or span edit

## [01]-[SEQUENCE]

Modules are designed and rebuilt in dependency order:
1. Model domain states as products and sums with invariants in their types (`Schema.Struct`, `Schema.TaggedUnion`, `Schema.Class`, `Newtype`)
2. Decode untrusted data once at its boundary with `Schema` and `Config`, so functions inside take domain types
3. Write branches and transforms as total expressions (`flow`, `Match`, `Filter`, `Option`, `Result`)
4. Return expected failures as `Schema.TaggedError` reason unions, and keep defects for violated invariants
5. Hold resources and external dependencies behind `Context.Service`, `Scope`, and `Layer`, run once at the entry point
6. Give each file at most one export and derive its inputs and results from that public contract

## [02]-[BASELINE]

Code compiles under `erasableSyntaxOnly`, `verbatimModuleSyntax`, `exactOptionalPropertyTypes`, and `noUncheckedIndexedAccess`, and each pattern below has one rebuild:

| [INDEX] | [ANTI_PATTERN]                                               | [REBUILD]                                                                |
| :-----: | :----------------------------------------------------------- | :----------------------------------------------------------------------- |
|  [01]   | `type` for a record or function, class around a field        | Type inferred or stated at its use, class owning its operations          |
|  [02]   | DTO, `Input`, or `Patch` copy of an owner                    | `mapFields` with `Struct.pick`, `omit`, or `map`, rest, or spread        |
|  [03]   | String `kind`, paired or restating flags, placeholder rows   | One tagged case per variant with the options it reads, or a test on data |
|  [04]   | `key?: T \| undefined` on a data record                      | `Schema.optionalKey`, or a case where absence names a state              |
|  [05]   | `as unknown as T`, `any`, `!`                                | Decoder, refinement, or signature that proves the type                   |
|  [06]   | String compared, split, or reparsed to choose behavior       | Owner's union, `Schema.TemplateLiteralParser`, `exec` named groups       |
|  [07]   | `switch`, `if` chain, or a literal tested at a second site   | One table row per case read at each site, or `Match.tagsExhaustive`      |
|  [08]   | Flag parameter                                               | Case of the input union, or the differing step passed as a function      |
|  [09]   | Dispatcher over optional `on*` callbacks or guard ternaries  | `Match.type<U>()`, `Match.when(guard, f)` per case, `Match.orElse`       |
|  [10]   | `Option.isSome(x) ? f(x.value) : z`, nested `Option.match`   | `Option.match`, `Option.map`, `Option.all` of both, or `Option.gen`      |
|  [11]   | `Option` match with `Function.constVoid` callback            | Pure fold reported once at boundary, or predicate on shared adapter      |
|  [12]   | Matcher, `Schema.is`, `decode*`, `RegExp`, or set per call   | Bind at module or init scope, per-call values as `Match.fn` arguments    |
|  [13]   | Fold threading a buffer, `for`, `while`, `.push`             | Member naming the loop shape                                             |
|  [14]   | `Effect.acquireUseRelease` around known steps                | `Effect.acquireRelease` or `acquireDisposable` under `Effect.scoped`     |
|  [15]   | `Effect.runSync` inside a library                            | Returned `Effect`, run at the entry point                                |
|  [16]   | Object or static class of unrelated functions, `X as Y`      | Operations on the type they serve                                        |
|  [17]   | Module-level cache, `WeakMap`, or hand-built memo helper     | Cache held by the constructor or service `make` building the values      |
|  [18]   | Private class exposed as another class's static              | Public schema or operation signature                                     |
|  [19]   | Schema class without members, brand, or a caller of its type | `const` schema read as `typeof Page.Type`                                |

## [03]-[CONTROL_FLOW]

Conditionals fitting a row take its member, and every other choice is one ternary returning each value its test decides:

| [INDEX] | [NATIVE]                                   | [EXPRESSION]                                                                          |
| :-----: | :----------------------------------------- | :------------------------------------------------------------------------------------ |
|  [01]   | `a > b ? a : b`, range clamps              | `Number.max`, `Number.clamp`, `Order.max(order)`, `Order.clamp(order)`                |
|  [02]   | `xs.length === 0 ? z : f(xs)`              | `Array.match({ onEmpty, onNonEmpty })`, its arm typed non-empty                       |
|  [03]   | `x === undefined ? z : f(x)`               | `UndefinedOr.match`, `UndefinedOr.map`, `Option.fromNullishOr` at the boundary        |
|  [04]   | `x === undefined ? [] : [x]` or `{ x }`    | `Array.fromNullishOr(x)`, `Struct.pick(owner, ['x'])`, `Record.getSomes({ x })`       |
|  [05]   | `Array.isArray(x) ? x : [x]`               | `Array.ensure(x)`                                                                     |
|  [06]   | `test(x) ? Option.some(x) : Option.none()` | `Option.liftPredicate`, `Result.liftPredicate`, a ternary where the test takes no `x` |
|  [07]   | `x === y ? Option.none() : Option.some(x)` | `Option.liftPredicate(x, (v) => v !== y)`                                             |
|  [08]   | Invalid input refused by a guard           | `Schema.makeFilter` in the decoder, `Result.filterOrFail`, `Effect.filterOrFail`      |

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
- One name serves type and value. Rebuild callers with the owner instead of nesting extra exports or splitting them into tiny files
- Members serve views more than one caller reads, and a step read by one caller stays inside it
- Imports name members of `effect` and platform package roots (`import { Effect } from 'effect'`)
- Workspace packages expose no `.` entry or barrel, so importers name a module subpath (`@scope/vite/checks`)
- Files of one package import each other through `#/<path>` subpath imports
- Node-only members of a package other hosts load sit in `<concept>.node.ts`, exported as `./<concept>.node`
- Evaluation declares values alone, and IO and host listener sets start inside a service's `make`
- Erasable declarations: unions and `const` records for enums, modules for namespaces, class fields for parameter properties
- Shared modules take product facts, schemas, and paths as arguments

[SIBLING_SKILLS]:
- Use `typescript:node` for the Node runtime, configuration files, and `@effect/platform-node`
- Use `typescript:transport` for HTTP, RPC, sockets, and GraphQL
- Use `typescript:typescript-ui` for browser and terminal interfaces
- Use `typescript:effect` for Effect's domain modules
- Use `typescript:typescript-testing` for tests
- Use `typescript:typescript-debugging` for runtime faults and slow type checks
