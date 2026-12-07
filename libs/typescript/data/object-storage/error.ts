import { Array, Duration, ErrorReporter, type LogLevel, Option, Record, Schema, String } from 'effect';

// --- [MODELS] --------------------------------------------------------------------------

const Operation = Schema.Literals(['head', 'get', 'put', 'delete', 'copy', 'list', 'sign', 'abort', 'endpoint']);
const Reason = Schema.TaggedUnion({
    NotFound: {},
    PreconditionFailed: {},
    AccessDenied: {},
    Throttled: { retryAfter: Schema.OptionFromOptionalKey(Schema.Duration) },
    InvalidKey: {},
    Unsupported: { detail: Schema.String },
    Unavailable: {},
});

// --- [ERRORS] --------------------------------------------------------------------------

class StorageError extends Schema.TaggedError<StorageError, { readonly brand: unique symbol }>()('StorageError', {
    reason: Reason,
    operation: Operation,
    key: Schema.OptionFromOptionalKey(Schema.String),
    cause: Schema.optionalKey(Schema.Defect()),
    message: Schema.String,
}) {
    // --- [MODELS]

    static readonly Operation = Operation;
    static readonly Reason = Reason;

    // --- [CONSTRUCTORS]

    static readonly of = ({ reason, operation, key, cause }: { readonly reason: StorageError['reason']; readonly operation: StorageError['operation']; readonly key?: string | undefined; readonly cause?: unknown }) =>
        StorageError.make({
            reason,
            operation,
            key: Option.fromUndefinedOr(key),
            ...(cause === undefined ? {} : { cause }),
            message: [
                operation,
                ...Array.fromNullishOr(key),
                String.noCase(reason._tag),
                ...Reason.matchOrElse(
                    reason,
                    {
                        Throttled: ({ retryAfter }) => Option.match(retryAfter, { onNone: Array.empty<string>, onSome: (delay) => [`retry after ${Duration.format(delay)}`] }),
                        Unsupported: ({ detail }) => [detail],
                    },
                    Array.empty<string>,
                ),
            ]
                .map(String.trim)
                .filter(String.isNonEmpty)
                .join(' '),
        });

    // --- [REPORTING]

    static readonly #severity = {
        NotFound: 'Info',
        PreconditionFailed: 'Info',
        Throttled: 'Warn',
        InvalidKey: 'Warn',
        Unsupported: 'Warn',
        AccessDenied: 'Error',
        Unavailable: 'Error',
    } as const satisfies Record<StorageError['reason']['_tag'], LogLevel.Severity>;

    override get [ErrorReporter.ignore]() {
        return Reason.isAnyOf(['NotFound', 'PreconditionFailed'])(this.reason);
    }
    override get [ErrorReporter.severity]() {
        return StorageError.#severity[this.reason._tag];
    }
    override get [ErrorReporter.attributes]() {
        return {
            operation: this.operation,
            reason: this.reason._tag,
            ...Record.getSomes({ key: this.key, retryAfter: Reason.matchOrElse(this.reason, { Throttled: ({ retryAfter }) => Option.map(retryAfter, Duration.format) }, Option.none) }),
        };
    }
}

// --- [EXPORTS] -------------------------------------------------------------------------

export { StorageError };
