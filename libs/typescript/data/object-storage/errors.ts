import { Array, ErrorReporter, type LogLevel, Option, Record, Result, Schema, String } from 'effect';
import { Headers } from 'effect/http';

// --- [ERRORS] --------------------------------------------------------------------------

class ObjectStorageError extends Schema.TaggedError<ObjectStorageError, { readonly brand: unique symbol }>()('ObjectStorageError', {
    reason: Schema.TaggedUnion({
        NotFound: {},
        PreconditionFailed: {},
        RangeNotSatisfiable: {},
        InvalidKey: {},
        ExpiryOutOfRange: {},
        Unsupported: {},
        AccessDenied: {},
        Throttled: { retryAfter: Schema.OptionFromOptionalKey(Schema.RetryAfter) },
        Unavailable: {},
    }),
    operation: Schema.Literals(['head', 'get', 'put', 'delete', 'copy', 'list', 'sign', 'abort', 'endpoint']),
    key: Schema.OptionFromOptionalKey(Schema.String),
    cause: Schema.optionalKey(Schema.Defect()),
    message: Schema.String,
}) {
    // --- [CONSTRUCTORS]

    static readonly of =
        (reason: ObjectStorageError['reason'], operation: ObjectStorageError['operation'], key?: string) =>
        (cause?: unknown): ObjectStorageError =>
            ObjectStorageError.make({
                reason,
                operation,
                key: Option.fromUndefinedOr(key),
                ...(cause === undefined ? {} : { cause }),
                message: [
                    operation,
                    ...Array.fromNullishOr(key),
                    String.noCase(reason._tag),
                    ...ObjectStorageError.#retryAfter(reason).pipe(
                        Option.map((delay) => `retry after ${delay}`),
                        Option.toArray,
                    ),
                ].join(' '),
            });
    static readonly classify = (codes: Record.ReadonlyRecord<string, ObjectStorageError['reason']['_tag']>, read: (cause: unknown) => { readonly status?: number | undefined; readonly code?: string | undefined; readonly headers?: Headers.Input | undefined }) => {
        const reasons: Record.ReadonlyRecord<string, ObjectStorageError['reason']['_tag']> = { 401: 'AccessDenied', 403: 'AccessDenied', 404: 'NotFound', 412: 'PreconditionFailed', 416: 'RangeNotSatisfiable', 429: 'Throttled', 503: 'Throttled', ...codes };
        return (operation: ObjectStorageError['operation'], key?: string) =>
            (cause: unknown): ObjectStorageError =>
                Option.liftPredicate(cause, Schema.is(ObjectStorageError)).pipe(
                    Option.getOrElse(() => {
                        const { status, code, headers } = read(cause);
                        const tag = Option.firstSomeOf([code, status].map((value) => Option.flatMapNullishOr(Option.fromUndefinedOr(value), (found) => reasons[found]))).pipe(Option.getOrElse(() => 'Unavailable' as const));
                        return ObjectStorageError.of(tag === 'Throttled' ? { _tag: tag, retryAfter: Headers.get(Headers.fromInput(headers), 'retry-after').pipe(Option.flatMap((value) => Result.getSuccess(Headers.parseRetryAfter(value)))) } : { _tag: tag }, operation, key)(cause);
                    }),
                );
    };

    // --- [REPORTING]

    static readonly #severity = {
        NotFound: 'Info',
        PreconditionFailed: 'Info',
        RangeNotSatisfiable: 'Info',
        InvalidKey: 'Warn',
        ExpiryOutOfRange: 'Warn',
        Unsupported: 'Warn',
        Throttled: 'Warn',
        AccessDenied: 'Error',
        Unavailable: 'Error',
    } as const satisfies Record<ObjectStorageError['reason']['_tag'], LogLevel.Severity>;
    static readonly #retryAfter = (reason: ObjectStorageError['reason']) => ObjectStorageError.fields.reason.matchOrElse(reason, { Throttled: ({ retryAfter }) => Option.map(retryAfter, Headers.formatRetryAfter) }, Option.none);

    override get [ErrorReporter.ignore]() {
        return this[ErrorReporter.severity] === 'Info';
    }

    override get [ErrorReporter.severity]() {
        return ObjectStorageError.#severity[this.reason._tag];
    }

    override get [ErrorReporter.attributes]() {
        return { operation: this.operation, reason: this.reason._tag, ...Record.getSomes({ key: this.key, retryAfter: ObjectStorageError.#retryAfter(this.reason) }) };
    }
}

// --- [EXPORTS] -------------------------------------------------------------------------

export { ObjectStorageError };
