import { Array, Duration, ErrorReporter, type LogLevel, Option, Record, Schema, String } from 'effect';
import { Headers } from 'effect/http';
import { parseRetryAfterSeconds } from 'partial-content';

// --- [ERRORS] --------------------------------------------------------------------------

class StorageError extends Schema.TaggedError<StorageError, { readonly brand: unique symbol }>()('StorageError', {
    reason: Schema.TaggedUnion({
        NotFound: {},
        PreconditionFailed: {},
        RangeNotSatisfiable: {},
        InvalidKey: {},
        ExpiryOutOfRange: {},
        Unsupported: {},
        AccessDenied: {},
        Throttled: { retryAfter: Schema.OptionFromOptionalKey(Schema.Duration) },
        Unavailable: {},
    }),
    operation: Schema.Literals(['head', 'get', 'put', 'delete', 'copy', 'list', 'sign', 'abort', 'endpoint']),
    key: Schema.OptionFromOptionalKey(Schema.String),
    cause: Schema.optionalKey(Schema.Defect()),
    message: Schema.String,
}) {
    // --- [CONSTRUCTORS]

    static readonly of =
        (reason: StorageError['reason'], operation: StorageError['operation'], key?: string) =>
        (cause?: unknown): StorageError =>
            StorageError.make({
                reason,
                operation,
                key: Option.fromUndefinedOr(key),
                ...(cause === undefined ? {} : { cause }),
                message: [
                    operation,
                    ...Array.fromNullishOr(key),
                    String.noCase(reason._tag),
                    ...StorageError.#retryAfter(reason).pipe(
                        Option.map((delay) => `retry after ${delay}`),
                        Option.toArray,
                    ),
                ].join(' '),
            });
    static readonly classify = (codes: Record.ReadonlyRecord<string, StorageError['reason']['_tag']>, read: (cause: unknown) => { readonly status?: number | undefined; readonly code?: string | undefined; readonly headers?: Headers.Input | undefined }) => {
        const reasons: Record.ReadonlyRecord<string, StorageError['reason']['_tag']> = { 401: 'AccessDenied', 403: 'AccessDenied', 404: 'NotFound', 412: 'PreconditionFailed', 416: 'RangeNotSatisfiable', 429: 'Throttled', 503: 'Throttled', ...codes };
        return (operation: StorageError['operation'], key?: string) =>
            (cause: unknown): StorageError => {
                const { status, code, headers } = read(cause);
                const tag = Option.firstSomeOf([code, status].map((value) => Option.flatMapNullishOr(Option.fromUndefinedOr(value), (found) => reasons[found]))).pipe(Option.getOrElse(() => 'Unavailable' as const));
                return StorageError.of(
                    tag === 'Throttled'
                        ? {
                              _tag: tag,
                              retryAfter: Headers.get(Headers.fromInput(headers), 'retry-after').pipe(
                                  Option.flatMapNullishOr((value) => parseRetryAfterSeconds(value, { allowHttpDate: true })),
                                  Option.map(Duration.seconds),
                              ),
                          }
                        : { _tag: tag },
                    operation,
                    key,
                )(cause);
            };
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
    } as const satisfies Record<StorageError['reason']['_tag'], LogLevel.Severity>;
    static readonly #retryAfter = (reason: StorageError['reason']) => StorageError.fields.reason.matchOrElse(reason, { Throttled: ({ retryAfter }) => Option.map(retryAfter, Duration.format) }, Option.none);

    override get [ErrorReporter.ignore]() {
        return StorageError.fields.reason.isAnyOf(['NotFound', 'PreconditionFailed'])(this.reason);
    }
    override get [ErrorReporter.severity]() {
        return StorageError.#severity[this.reason._tag];
    }
    override get [ErrorReporter.attributes]() {
        return { operation: this.operation, reason: this.reason._tag, ...Record.getSomes({ key: this.key, retryAfter: StorageError.#retryAfter(this.reason) }) };
    }
}

// --- [EXPORTS] -------------------------------------------------------------------------

export { StorageError };
