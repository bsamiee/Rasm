import { ErrorReporter, type LogLevel, Record, Schema, String, Struct } from 'effect';

// --- [ERRORS] --------------------------------------------------------------------------

class TuiError extends Schema.TaggedError<TuiError, { readonly brand: unique symbol }>()('TuiError', {
    reason: Schema.TaggedUnion({
        Capability: { capability: Schema.Literals(['tty', 'interactive']) },
        Clipboard: { operation: Schema.Literals(['read', 'write', 'clear']), status: Schema.Literals(['unsupported', 'failed']) },
        DevTools: {},
    }),
    subject: Schema.String,
    cause: Schema.optionalKey(Schema.Defect()),
    message: Schema.String,
}) {
    static readonly of = (reason: TuiError['reason'], subject: string) => (cause?: unknown) => TuiError.make({ reason, subject, ...(cause === undefined ? undefined : { cause }), message: [subject, String.noCase(reason._tag), ...Record.values(Struct.omit(reason, ['_tag']))].join(' ') });

    override readonly [ErrorReporter.severity]: LogLevel.Severity = 'Warn';

    override get [ErrorReporter.attributes]() {
        return { reason: this.reason._tag, subject: this.subject };
    }
}

// --- [EXPORTS] -------------------------------------------------------------------------

export { TuiError };
