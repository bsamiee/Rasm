import { Array, ErrorReporter, type LogLevel, Option, Record, Result, Schema, String } from 'effect';
import { Headers } from 'effect/http';

// --- [TYPES] ---------------------------------------------------------------------------

class ObjectStorageError extends Schema.TaggedError<ObjectStorageError, { readonly brand: unique symbol }>()('ObjectStorageError', {
    reason: Schema.TaggedUnion({ NotFound: {}, PreconditionFailed: {}, RangeNotSatisfiable: {}, InvalidKey: {}, ExpiryOutOfRange: {}, Unsupported: {}, AccessDenied: {}, Throttled: { retryAfter: Schema.OptionFromOptionalKey(Schema.RetryAfter) }, Unavailable: {} }),
    operation: Schema.Literals(['head', 'get', 'put', 'delete', 'copy', 'list', 'sign', 'abort', 'endpoint']),
    key: Schema.OptionFromOptionalKey(Schema.String),
    cause: Schema.optionalKey(Schema.Defect()),
    message: Schema.String,
}) {
    static readonly #severity = { NotFound: 'Info', PreconditionFailed: 'Info', RangeNotSatisfiable: 'Info', InvalidKey: 'Warn', ExpiryOutOfRange: 'Warn', Unsupported: 'Warn', Throttled: 'Warn', AccessDenied: 'Error', Unavailable: 'Error' } as const satisfies Record<
        ObjectStorageError['reason']['_tag'],
        LogLevel.Severity
    >;
    static readonly #retryAfter = (reason: ObjectStorageError['reason']) => ObjectStorageError.fields.reason.matchOrElse(reason, { Throttled: ({ retryAfter }) => Option.map(retryAfter, Headers.formatRetryAfter) }, Option.none);

    static readonly of = ({ cause, key: refused, ...reason }: ObjectStorageError['reason'] & { readonly cause?: unknown; readonly key?: string | undefined }, operation: ObjectStorageError['operation'], requested?: string): ObjectStorageError => {
        const key = refused ?? requested;
        const delay = Option.map(ObjectStorageError.#retryAfter(reason), (after) => `retry after ${after}`);
        return ObjectStorageError.make({ reason, operation, key: Option.fromUndefinedOr(key), ...(cause !== undefined && { cause }), message: [operation, ...Array.fromNullishOr(key), String.noCase(reason._tag), ...Option.toArray(delay)].join(' ') });
    };

    static readonly classify = (codes: Record.ReadonlyRecord<string, ObjectStorageError['reason']['_tag']>, read: (cause: unknown) => { readonly status?: number | undefined; readonly code?: string | undefined; readonly headers?: Headers.Input | undefined }) => {
        const reasons = new Map(Record.toEntries<string, ObjectStorageError['reason']['_tag']>({ 401: 'AccessDenied', 403: 'AccessDenied', 404: 'NotFound', 412: 'PreconditionFailed', 416: 'RangeNotSatisfiable', 429: 'Throttled', 503: 'Throttled', ...codes }));
        return (cause: unknown): Parameters<typeof ObjectStorageError.of>[0] => {
            const { status, code, headers } = read(cause);
            const tag = reasons.get(`${code}`) ?? reasons.get(`${status}`) ?? 'Unavailable';
            return tag === 'Throttled' ? { _tag: tag, cause, retryAfter: Headers.get(Headers.fromInput(headers), 'retry-after').pipe(Option.flatMap((value) => Result.getSuccess(Headers.parseRetryAfter(value)))) } : { _tag: tag, cause };
        };
    };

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
