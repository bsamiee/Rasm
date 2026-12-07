# [RESULTS]

## [01]-[OPTION_AND_RESULT]

Keep optional values in `Option<A>` and synchronous fallible results in `Result<A, E>`, never reading `.value` after an `isSome` or `isSuccess` guard:

```ts
import { Option, Result, String } from 'effect';

const parsePort = (raw: string): Result.Result<number, string> =>
    Option.liftPredicate(raw.trim(), String.isNonEmpty).pipe(
        Option.map(Number),
        Option.filter((n) => Number.isInteger(n) && n >= 1 && n <= 65535),
        Result.fromOption(() => `Invalid port: ${raw}`),
    );

const formatPort = (raw: string): string =>
    Result.match(parsePort(raw), {
        onFailure: (message) => message,
        onSuccess: (port) => `:${port}`,
    });
```

- Lift nullable values with `Option.fromNullishOr` and predicates with `Option.liftPredicate`; omit explicit `undefined` checks in business logic
- Sequence synchronous fallible steps inside `Result.gen` and collect fixed tuples or records with `Result.all`
- Convert between `Option`, `Result`, and `Effect` directly (`Result.fromOption`, `Effect.fromOption`, `Effect.fromResult`) in place of manual matches
- Keep `UndefinedOr` strictly at external JSON or DOM boundaries, converting immediately to `Option` upon entry

## [02]-[DOMAIN_ERRORS_AND_REASONS]

Model expected failures as one domain `Schema.TaggedError` holding a typed `reason` tagged union, avoiding stringly reason fields and explosion of unrelated error classes:

```ts
import { ErrorReporter, Match, Schema } from 'effect';

class NotFoundReason extends Schema.TaggedError<NotFoundReason>()('NotFound', {
    id: Schema.NonEmptyString,
}) {}

class RateLimitedReason extends Schema.TaggedError<RateLimitedReason>()('RateLimited', {
    retryAfterSeconds: Schema.Int,
}) {}

const CatalogReason = Schema.Union([NotFoundReason, RateLimitedReason]);

class CatalogError extends Schema.TaggedError<CatalogError>()('CatalogError', {
    reason: CatalogReason,
    operation: Schema.NonEmptyString,
}) {
    override get [ErrorReporter.severity]() {
        return Match.value(this.reason).pipe(
            Match.tagsExhaustive({
                NotFound: () => 'Info' as const,
                RateLimited: () => 'Warn' as const,
            }),
        );
    }

    override get [ErrorReporter.attributes]() {
        return { operation: this.operation, reason: this.reason._tag };
    }
}
```

- Attach `[ErrorReporter.severity]`, `[ErrorReporter.ignore]`, and `[ErrorReporter.attributes]` on error classes for automatic classification
- Register reporters at roots via `ErrorReporter.layer([reporter])`, wrap boundaries with `Effect.withErrorReporting`, or call `ErrorReporter.report`
- Inspect reporter metadata through `ErrorReporter.getSeverity(error)`, `ErrorReporter.getAttributes(error)`, and `ErrorReporter.isIgnored(error)`
- Include `cause: Schema.optionalKey(Schema.Defect())` only when wrapping an underlying unknown exception at a host boundary

## [03]-[ERROR_RECOVERY]

Handle typed errors structurally by tag, nested reason, or composable `Filter`, shrinking the error union at every recovery site:

```ts
import { Effect } from 'effect';

const fetchAllHandled = (load: Effect.Effect<string, CatalogError>): Effect.Effect<string> =>
    load.pipe(
        Effect.catchReasons('CatalogError', {
            NotFound: () => Effect.succeed('empty'),
            RateLimited: ({ retryAfterSeconds }) => Effect.sleep(`${retryAfterSeconds} seconds`).pipe(Effect.as('retried')),
        }),
    );

const recoverNotFoundOnly = (load: Effect.Effect<string, CatalogError>): Effect.Effect<string, RateLimitedReason> =>
    load.pipe(
        Effect.unwrapReason('CatalogError'),
        Effect.catchTag('NotFound', () => Effect.succeed('missing')),
    );
```

- Use `Effect.catchTag` and `Effect.catchTags` when recovering top-level tagged errors
- Exhaust every reason in `Effect.catchReasons`, pass an `orElse` arm to `Effect.catchReason`, or lift reasons via `Effect.unwrapReason` to shrink `E`
- Partial `catchReason`, `catchReasons`, and `Effect.catchFilter` with `Filter.reason` retain the wrapper error in `E`
- Causes holding a defect beside a failure bypass `catchReason` and `catchReasons`, propagating as defects
- Translate lower-layer errors at service boundaries with `Effect.mapError`, keeping internal driver errors out of public contracts

## [04]-[TRAVERSAL_AND_ACCUMULATION]

Choose one traversal combinator matching desired failure and concurrency semantics:

| [INDEX] | [COMBINATOR]                                         | [FAILURES]          | [ORDER_AND_CONCURRENCY]                     |
| :-----: | :--------------------------------------------------- | :------------------ | :------------------------------------------ |
|  [01]   | `Effect.all(items, { concurrency })`                 | Fail fast on first  | Preserves order, bounded parallel           |
|  [02]   | `Effect.all(items, { mode: 'result', concurrency })` | Captures every item | Returns `Result` per element                |
|  [03]   | `Effect.validate(items, f, { concurrency })`         | Collects all errors | Fails with non-empty error array            |
|  [04]   | `Effect.forEach(items, f, { concurrency })`          | Fail fast on first  | Preserves order, bounded parallel           |
|  [05]   | `Effect.partition(items, f, { concurrency })`        | Splits into tuple   | Returns `[passes, fails]` (successes first) |
|  [06]   | `Effect.firstSuccessOf(effects)`                     | Succeeds on first   | Fails with last error if all fail           |
|  [07]   | `Effect.raceAll(effects)`                            | First success wins  | Interrupts slower fibers                    |
|  [08]   | `Result.all(results)`                                | Fail fast (pure)    | Synchronous tuple or record                 |

- Set explicit `{ concurrency: N }` or `{ concurrency: 'unbounded' }` on independent I/O batches in place of sequential defaults
- Pass `{ discard: true }` to `Effect.forEach` when only side effects matter, avoiding output array allocation
- Accumulate independent validation failures with `Effect.validate` or `Effect.partition` instead of short-circuiting on the first failure

## [05]-[BOUNDARIES_DEFECTS_AND_COMPENSATION]

Keep thrown exceptions, promise rejections, and callback errors strictly at boundary adapters:

```ts
import { Effect, Schema } from 'effect';

class IoFailure extends Schema.TaggedError<IoFailure>()('IoFailure', {
    operation: Schema.NonEmptyString,
    cause: Schema.Defect(),
}) {}

const callForeign = <A>(operation: string, run: (signal: AbortSignal) => Promise<A>): Effect.Effect<A, IoFailure> =>
    Effect.tryPromise({
        try: run,
        catch: (cause) => new IoFailure({ operation, cause }),
    });
```

- Pass `signal` inside `Effect.tryPromise({ try: (signal) => … })`, letting fiber interruption cancel underlying async work
- Wrap callback-based APIs with `Effect.callback` returning a cleanup effect to unsubscribe on interruption
- Reserve `Effect.die` and `Effect.orDie` for broken internal invariants and unrecoverable startup bugs; never catch defects as business errors
- Attach rollbacks with `Effect.onError`, `onInterrupt`, or `ensuring`, and register teardown via `Effect.acquireRelease` or `addFinalizer`
- Inspect exits through `Exit.match` and `Cause.hasInterruptsOnly`, logging unjoined background failures with `Effect.tapCause(Effect.logError)`
