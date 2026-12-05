import { ErrorReporter, type LogLevel, Option, Record, Schema } from 'effect';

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

const SEVERITY: Record<(typeof Reason.Type)['_tag'], LogLevel.Severity> = {
    NotFound: 'Info',
    PreconditionFailed: 'Info',
    Throttled: 'Warn',
    InvalidKey: 'Warn',
    Unsupported: 'Warn',
    AccessDenied: 'Error',
    Unavailable: 'Error',
};

// --- [ERRORS] --------------------------------------------------------------------------

class StorageError extends Schema.TaggedError<StorageError, { readonly brand: unique symbol }>()('StorageError', {
    reason: Reason,
    operation: Operation,
    key: Schema.OptionFromOptionalKey(Schema.String),
    cause: Schema.optionalKey(Schema.Defect()),
}) {
    static readonly Operation = Operation;
    static readonly Reason = Reason;
    static readonly of = ({ reason, operation, key, cause }: { readonly reason: typeof Reason.Type; readonly operation: typeof Operation.Type; readonly key?: string; readonly cause?: unknown }) =>
        StorageError.make({ reason, operation, key: Option.fromUndefinedOr(key), ...(cause === undefined ? {} : { cause }) });

    override get message() {
        const target = Option.match(this.key, { onNone: () => this.operation, onSome: (key) => `${this.operation} ${key}` });
        return Reason.match(this.reason, {
            NotFound: () => `${target}: object not found`,
            PreconditionFailed: () => `${target}: precondition failed`,
            AccessDenied: () => `${target}: access denied`,
            Throttled: () => `${target}: storage throttled`,
            InvalidKey: () => `${target}: invalid object key`,
            Unsupported: ({ detail }) => `${target}: ${detail}`,
            Unavailable: () => `${target}: storage unavailable`,
        });
    }
    override get [ErrorReporter.ignore]() {
        return this.reason._tag === 'NotFound' || this.reason._tag === 'PreconditionFailed';
    }
    override get [ErrorReporter.severity](): LogLevel.Severity {
        return SEVERITY[this.reason._tag];
    }
    override get [ErrorReporter.attributes]() {
        return { operation: this.operation, reason: this.reason._tag, ...Record.getSomes({ key: this.key }) };
    }
}

// --- [EXPORTS] -------------------------------------------------------------------------

export { StorageError };
