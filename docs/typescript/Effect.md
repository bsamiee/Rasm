# [EFFECT_CORE]

Core modules of `effect@4.2.1` covering effects, composition, errors, services, concurrency, streams, STM, schemas, data structures, values, and workspace patches.

## [01]-[EFFECT_AND_COMPOSITION]

`Effect<A, E, R>` models lazy computations returning `A`, failing with typed `E`, and reading services `R`:

| [INDEX] | [MEMBER]                                                  | [BEHAVIOR]                                                              |
| :-----: | :-------------------------------------------------------- | :---------------------------------------------------------------------- |
|  [01]   | `Effect.fn(name)(gen, ...pipes)`                          | Traced effectful function attaching a span and stack frame              |
|  [02]   | `Effect.fnUntraced(gen, ...pipes)`                        | Untraced effectful generator avoiding span overhead on helpers          |
|  [03]   | `Effect.fnUntracedEager(gen, ...pipes)`                   | Untraced generator running synchronous steps before yielding            |
|  [04]   | `Effect.gen(function* () { ... })`                        | Generator sequencing `yield*` steps                                     |
|  [05]   | `map`, `flatMap`, `tap`, `andThen`                        | Transforms, chains, observes, or sequences effects in a `pipe`          |
|  [06]   | `all`, `forEach`, `filterMapEffect`, `race`               | Combines, iterates with `concurrency`, filters, or races effects        |
|  [07]   | `retry`, `repeat`, `timeout`, `timeoutOrElse`             | Re-runs under a `Schedule` or bounds execution duration                 |
|  [08]   | `acquireRelease`, `acquireDisposable`                     | Acquires scoped resources; `acquireDisposable` calls `Symbol.dispose`   |
|  [09]   | `ensuring`, `onError`, `onInterrupt`                      | Registers finalizers unconditional, failure-only, or interrupt-only     |
|  [10]   | `catchTag`, `catchReason`, `catchReasons`, `unwrapReason` | Narrows typed errors or tagged `reason` unions without touching defects |

Functional composition and caches:
- `pipe(value, f, g)` threads data left to right, and `flow(f, g)` composes functions point-free
- `ScopedCache` (`make`, `makeWith`, `get`, `refresh`, `invalidate`, `invalidateAll`) caches scoped resources and closes scopes on eviction
- `Cache` caches plain values with capacity and exit-aware `timeToLive`; `Resource` refreshes one scoped value on schedule or demand
- `ExecutionPlan` (`make`, `merge`, `CurrentMetadata`) defines ordered fallback steps across layers, each with attempts and a `Schedule`

## [02]-[ERRORS_AND_DIAGNOSTICS]

Outcomes separate expected failures, unexpected defects, and fiber interruptions:
- `Cause<E>` represents typed failures (`Fail`), defects (`Die`), interruptions (`Interrupt`), and concurrent or sequential combinations
- `Exit<A, E>` is a completed outcome (`Success<A>` or `Failure<Cause<E>>`), bridged with `Effect.exit` and `Exit.asVoidAll`
- `Result<A, E>` models synchronous fallible computations (`Result.gen`, `Result.succeed`, `Result.fail`, `Result.fromOption`)
- `Option<A>` models absence without error (`Option.some`, `Option.none`, `Option.fromNullishOr`, `Option.fromUndefinedOr`)
- `ErrorReporter` (`make`, `layer`, `report`) routes failures to sinks, reading `[ErrorReporter.severity]`, `[ignore]`, and `[attributes]`
- `Formatter` formats errors and structured values without `String(...)`; `Redactable` and `Redacted` keep secrets out of logs and wire frames

## [03]-[SERVICES_AND_LAYERS]

Dependency injection resolves service graphs at compile time through `Context` and `Layer`:
- `Context.Service<Self>()(id, { make })` declares a tag and derives its shape from `make`; `Context.Reference` holds a fiber-local setting
- `Layer` (`succeed`, `effect`, `scoped`, `unwrap`, `mergeAll`, `provide`, `provideMerge`, `fresh`, `tap`, `build`, `launch`) composes graphs
- `LayerMap` (`LayerMap.Service`) maps request keys to isolated `Layer` graphs with automatic `idleTimeToLive` eviction and reference counting
- `LayerRef` (`LayerRef.make`, `invalidate`) holds one lazy-built `Layer` rebuilt on next read after invalidation
- `ManagedRuntime` (`make`, `runPromise`, `dispose`, `Symbol.asyncDispose`) hosts a built layer for callback-driven boundaries
- `Supervisor` (`Supervisor`, `combine`, `layer`, experimental in 4.2) hooks fiber lifecycle events (start, end, suspension) across a fiber tree
- `Fiber`, `FiberHandle`, `FiberMap`, `FiberSet`, and `FiberDiagnostics` manage structured concurrency lifetimes and diagnostics

## [04]-[STREAMS_AND_SCHEDULES]

Pull-based streaming and declarative recurrence:
- `Stream<A, E, R>` models pull-based async sequences (`make`, `fromIterable`, `paginate`, `mapEffect`, `decodeText`, `interruptWhen`, `runLast`)
- `Channel` provides the low-level bidirectional streaming primitive underneath `Stream` and `Sink`; `ChannelSchema` types serialized channels
- `Sink` consumes stream chunks (`collectAll`, `fold`, `forEach`, `head`, `last`, `count`)
- `Pull` exposes chunk-by-chunk pull evaluation (`Pull.isDoneCause`, `Pull.catchDone`) for custom stream adapters
- `Schedule` defines retry and repeat policies (`exponential`, `spaced`, `jittered`, `upTo`, `recurs`, `while`, `cron`, `concat`, `min`, `max`)

## [05]-[CONCURRENCY_AND_STM]

Fiber coordination primitives and Software Transactional Memory (`Tx*`):

| [INDEX] | [GROUP]         | [MODULES]                                                                                   |
| :-----: | :-------------- | :------------------------------------------------------------------------------------------ |
|  [01]   | Fiber state     | `Ref`, `SynchronizedRef`, `SubscriptionRef`, `ScopedRef`, `RcRef`, `RcMap`                  |
|  [02]   | Sync & queue    | `Deferred`, `Latch`, `Semaphore`, `PartitionedSemaphore`, `Queue`, `PubSub`, `Pool`, `Take` |
|  [03]   | STM refs        | `TxRef`, `TxSubscriptionRef`, `TxDeferred`                                                  |
|  [04]   | STM collections | `TxChunk`, `TxHashMap`, `TxHashSet`, `TxQueue`, `TxPriorityQueue`, `TxPubSub`               |
|  [05]   | STM locks       | `TxSemaphore`, `TxReentrantLock`                                                            |

- `Effect.tx` runs a block of `Tx*` operations as one isolated ACID transaction, automatically retrying on conflict (`Effect.txRetry`)
- `Request` and `RequestResolver` batch and deduplicate concurrent lookups per fiber step

## [06]-[SCHEMAS_AND_COMPILERS]

`Schema` and `effect/schema` combine validation, codecs, JSON Schema, arbitraries, and compiled fast paths:

| [INDEX] | [MODULE]                                              | [CAPABILITY]                                                                  |
| :-----: | :---------------------------------------------------- | :---------------------------------------------------------------------------- |
|  [01]   | `Schema`                                              | `Struct`, `Class`, `Opaque`, `TaggedUnion`, `TaggedError`, `Literals`         |
|  [02]   | `effect/schema` `VariantSchema`                       | `select`, `insert`, `update`, `json` variants (`make`, `Override`)            |
|  [03]   | `effect/schema` `Model`                               | SQL/JSON fields (`GeneratedByDb`, `Sensitive`, `FieldOption`, `UuidV7Insert`) |
|  [04]   | `effect/schema` `SchemaJITCompiler`                   | Runtime JIT codegen for hot schema parsers (`enable`)                         |
|  [05]   | `effect/schema` `SchemaAOTCompiler`                   | Ahead-of-time static schema compiler (`compile`, `SchemaAOTCompiler/Build`)   |
|  [06]   | `SchemaAST`, `SchemaGetter`, `SchemaTransformation`   | AST inspection, effectful getters, and custom bidirectional transforms        |
|  [07]   | `SchemaIssue`, `SchemaParser`, `SchemaRepresentation` | Structured issues, parser entry points, and serializable schema IR            |
|  [08]   | `JsonSchema`, `StandardSchema`, `Arbitrary`           | JSON Schema codecs, Standard Schema v1 bridge, and FastCheck arbitraries      |

## [07]-[DATA_STRUCTURES_AND_MATCHING]

Pure data structures, optics, diffing, and pattern matching:

| [INDEX] | [MODULE]                                       | [CAPABILITY]                                                               |
| :-----: | :--------------------------------------------- | :------------------------------------------------------------------------- |
|  [01]   | `Optic`                                        | Composable lenses, prisms, and traversals for immutable nested updates     |
|  [02]   | `Graph`                                        | Directed/undirected graphs, `fromSnapshot`, `dfs`, `bfs`, topological sort |
|  [03]   | `Trie`                                         | Immutable prefix tree for longest-prefix and prefix-range lookup           |
|  [04]   | `HashRing`                                     | Consistent hashing ring for shard placement with virtual nodes             |
|  [05]   | `Differ`, `JsonPatch`, `JsonPointer`           | Structural diffs, RFC 6902 patches, and RFC 6901 pointer evaluation        |
|  [06]   | `TextDiff`                                     | Line and token text diffing replacing `diff`                               |
|  [07]   | `Filter`, `Match`, `Predicate`                 | Combinator filters (`Filter.tagged`), exhaustive matching, type guards     |
|  [08]   | `Combiner`, `Reducer`, `Order`, `Equivalence`  | Algebraic monoids, folds, total orders, and structural equality            |
|  [09]   | `HashMap`, `HashSet`, `Chunk`, `Data`          | Structural-equality collections (`Equal`, `Hash`) and `Data.taggedEnum`    |
|  [10]   | `Array`, `Record`, `Struct`, `Tuple`, `String` | Pure collection transforms (`Record.filterMap`, `Struct.evolve`, `window`) |

## [08]-[VALUES_AND_UTILITIES]

Domain quantities, scheduling syntax, path matching, code generation, and type-level utilities:
- `Rational` represents exact fractions; `BigDecimal` handles exact decimals; `ByteSize` parses and formats byte quantities
- `DateTime` and `Duration` represent instants, zoned times, and elapsed times; `Cron` parses and computes next fire instants
- `SemVer` and `SemVerRange` parse, compare, and match semantic versions and ranges
- `Glob`, `IgnoreFile`, and `PathFilter` match globs and `.gitignore`-style exclusion trees without third-party glob packages
- `Codegen` (`Module`, `code`, `importNamed`, `importNamespace`, `indent`, `literal`, `docComment`) emits TypeScript with deduplicated imports
- `Newtype` (`value`, `makeIso`, `makeEquivalence`, `makeOrder`, `makeCombiner`, `makeReducer`) and `Brand` define nominal types
- `HKT` (`HKT.URI`, `TypeLambda`) encodes higher-kinded type constructors; `Types`, `Unify`, and `Utils` supply type-level helpers
- Core runtime services: `Clock`, `Random`, `Console`, `Config`, `ConfigProvider`, `Logger`, `Metric`, `Tracer`, `Runtime`, `Scheduler`
- Core platform services: `FileSystem`, `Path`, `Stdio`, `Terminal`, `PlatformError`, `References`

## [09]-[PATCHES_AND_STABILITY]

Workspace configuration for `effect@4.2.1` stability and patches:
- `tsconfig.base.json` sets `allowedUnstableApis` and `allowedExperimentalApis` to `["effect", "@effect"]`, permitting experimental 4.2 APIs
- `.config/patches/effect@4.2.1.patch` walks `Array.groupWith` and `Array.chunksOf` input once, in place of `chop` slicing the rest per group
- `.config/patches/effect@4.2.1.patch` patches `RpcSerialization.makeNdjson` so chunked decoding scans each chunk once without rescanning lines, and declares the `fetchpriority` field `HtmlHead.LinkAttributes` lacks
- `effect/chat/internal/*` (`chat/internal/retries.d.ts`) is forbidden by Oxlint; use `Chat.withoutRetries` from `effect/chat`
- Per-family guides under `docs/typescript/effect/` cover `ui`, `ui-kit`, `chat`, `http`, `rpc`, `sql`, `ai`, `reactivity`, and `durable`
- More `docs/typescript/effect/` guides cover `persistence`, `processes`, `data-formats`, `security-network`, `observability`, `platforms-testing`
