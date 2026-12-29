import { ReasonError } from '@rasm/errors/reason';
import { Effect, Option, Record, Result, Schema, Stream } from 'effect';
import { Headers } from 'effect/http';

// --- [VALUES] --------------------------------------------------------------------------

const isRetryAfter = Schema.is(Schema.RetryAfter);

// --- [TYPES] ---------------------------------------------------------------------------

class ObjectStorageError extends ReasonError.tagged<ObjectStorageError>()(
    'ObjectStorageError',
    { NotFound: {}, PreconditionFailed: {}, RangeNotSatisfiable: {}, InvalidKey: {}, ExpiryOutOfRange: {}, Unsupported: { detail: Schema.optionalKey(Schema.String) }, AccessDenied: {}, Throttled: { retryAfter: Schema.OptionFromOptionalKey(Schema.RetryAfter) }, Unavailable: {} },
    {
        severity: { NotFound: 'Info', PreconditionFailed: 'Info', RangeNotSatisfiable: 'Info', InvalidKey: 'Warn', ExpiryOutOfRange: 'Warn', Unsupported: 'Warn', Throttled: 'Warn' },
        describe: (value) => (isRetryAfter(value) ? Headers.formatRetryAfter(value) : undefined),
        fields: { key: Schema.optional(Schema.String) },
    },
) {
    static readonly classify = (codes: Record.ReadonlyRecord<string, ObjectStorageError['reason']['_tag']>, read: (cause: unknown) => { readonly status?: number | undefined; readonly code?: string | undefined; readonly headers?: Headers.Input | undefined }) => {
        const reasons = new Map(Record.toEntries<string, ObjectStorageError['reason']['_tag']>({ 401: 'AccessDenied', 403: 'AccessDenied', 404: 'NotFound', 412: 'PreconditionFailed', 416: 'RangeNotSatisfiable', 429: 'Throttled', 503: 'Throttled', ...codes }));
        const classify = (cause: unknown): ObjectStorageError['reason'] & { readonly cause: unknown } => {
            const { status, code, headers } = read(cause);
            const tag = reasons.get(`${code}`) ?? reasons.get(`${status}`) ?? 'Unavailable';
            return tag === 'Throttled' ? { _tag: tag, cause, retryAfter: Headers.get(Headers.fromInput(headers), 'retry-after').pipe(Option.flatMap((value) => Result.getSuccess(Headers.parseRetryAfter(value)))) } : { _tag: tag, cause };
        };
        return Object.assign(classify, {
            request: <A>(run: (options: { readonly abortSignal: AbortSignal }) => Promise<A>) => Effect.tryPromise({ try: (abortSignal) => run({ abortSignal }), catch: classify }),
            pages: <A>(open: (signal: AbortSignal) => AsyncIterable<A>) => Stream.unwrap(Effect.map(Effect.abortSignal, (signal) => Stream.fromAsyncIterable(open(signal), classify))),
        });
    };
}

// --- [EXPORTS] -------------------------------------------------------------------------

export { ObjectStorageError };
