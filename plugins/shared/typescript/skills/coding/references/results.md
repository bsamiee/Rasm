# [RESULTS]

## [01]-[OPTION_AND_RESULT]

`Option<A>` holds absence and `Result<A, E>` synchronous failure, and a generator sequences both with its errors joined in `E`:

```ts
import { Array, Result, Schema } from 'effect';

const Quantity = Schema.FiniteFromString.pipe(Schema.decodeTo(Schema.Natural));
const total = (offers: ReadonlyArray<{ readonly price: number; readonly quantity: string }>, limit: number) =>
    Result.gen(function* () {
        const { price, quantity } = yield* Result.fromOption(
            Array.findFirst(offers, ({ price }) => price <= limit),
            () => 'over limit' as const,
        );
        return price * (yield* Schema.decodeResult(Quantity)(quantity));
    });
```

- Nullable host values lift once through `Option.fromNullishOr` or `UndefinedOr.match`, tested values through `Option.liftPredicate`
- `Result.all` and `Option.all` join tuples and records, so one `match` over the joined value replaces nested matches
- `Effect.fromResult` and `Effect.fromOption` lift into effects, and `Effect.transposeOption` and `Result.transposeOption` swap the nesting
- `Result.filterOrFail` and `Effect.filterOrFail` replace a guard clause with a typed failure

## [02]-[DOMAIN_ERRORS_AND_REASONS]

One `Schema.TaggedError` per domain holds a `reason` union, each reason with the fields its recovery reads:

```ts
import { ErrorReporter, Schema } from 'effect';

class CatalogError extends Schema.TaggedError<CatalogError>()('CatalogError', {
    reason: Schema.TaggedUnion({
        NotFound: { id: Schema.NonEmptyString },
        Throttled: { retryAfter: Schema.Duration },
        Host: { cause: Schema.Defect() },
    }),
}) {
    override get [ErrorReporter.severity]() {
        return ({ NotFound: 'Info', Throttled: 'Warn', Host: 'Error' } as const)[this.reason._tag];
    }
    override get [ErrorReporter.attributes]() {
        return { reason: this.reason._tag };
    }
}
```

- `[ErrorReporter.ignore]` set to `true` keeps an expected error out of every reporter
- `ErrorReporter.layer([reporter])` registers reporters at the root, `Effect.withErrorReporting` reports at a boundary
- `ErrorReporter.make` receives severity and attributes already read, once per distinct error, interruptions left out

## [03]-[ERROR_RECOVERY]

Recovery shrinks the error union by tag, by nested reason, or by `Filter`:

```ts
import { Effect } from 'effect';

const resilient = (load: Effect.Effect<string, CatalogError>) =>
    load.pipe(
        Effect.catchReasons('CatalogError', {
            NotFound: () => Effect.succeedNone,
            Throttled: ({ retryAfter }) => Effect.asSome(Effect.delay(load, retryAfter)),
            Host: ({ cause }) => Effect.die(cause),
        }),
    );
```

- Exhaustive `catchReasons` removes the wrapper error, a partial record keeps it unless an `orElse` arm follows
- `Effect.unwrapReason` lifts reasons into `E`, where `catchTags` and `mapError` read them as errors of their own
- `Effect.catchReason` and `Effect.catchFilter` over `Filter.reason` take one reason and leave the others in the wrapper
- Causes holding a defect beside a failure skip every typed handler and propagate as defects
- Services map a lower layer's errors to their own domain error, so contracts name one

## [04]-[TRAVERSAL_AND_ACCUMULATION]

Traversals differ in what happens after the first failure:

| [INDEX] | [COMBINATOR]                       | [ON_FAILURE]        | [RESULT]                                |
| :-----: | :--------------------------------- | :------------------ | :-------------------------------------- |
|  [01]   | `Effect.forEach`, `Effect.all`     | Interrupts the rest | Values in input order                   |
|  [02]   | `Effect.all` with `mode: 'result'` | Continues           | `Result` per element                    |
|  [03]   | `Effect.validate`                  | Continues           | Values, or a non-empty array of errors  |
|  [04]   | `Effect.partition`                 | Continues           | `[passes, fails]`, its error type empty |
|  [05]   | `Effect.firstSuccessOf`            | Tries the next      | First success, or the last error        |
|  [06]   | `Effect.raceAll`                   | Waits for another   | First success, slower fibers stopped    |

- Traversals run in sequence until `{ concurrency }` states a bound or `'unbounded'`
- `{ discard: true }` drops the output array where only the effects matter
- Decoders keep every issue under `{ errors: 'all' }`

## [05]-[BOUNDARIES_DEFECTS_AND_COMPENSATION]

Thrown exceptions, rejections, and callback errors become typed reasons where a host call is made:

```ts
import { Effect } from 'effect';

const load = (host: { readonly read: (id: string, signal: AbortSignal) => Promise<string> }, id: string) =>
    Effect.tryPromise({
        try: (signal) => host.read(id, signal),
        catch: (cause) => new CatalogError({ reason: { _tag: 'Host', cause } }),
    });
```

- `try` takes the `AbortSignal` a fiber interruption aborts, and a host call receiving it stops too
- `Effect.callback` wraps callback APIs and returns the effect that unsubscribes on interruption
- `Result.try` covers synchronous throwing code
- `Effect.onError` and `Effect.onInterrupt` run a rollback for their outcome alone, `Effect.ensuring` for each
