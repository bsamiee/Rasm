import { ErrorReporter, type LogLevel, Predicate, Record, Schema, String, Struct } from 'effect';

// --- [ERRORS] --------------------------------------------------------------------------

class TuiError extends Schema.TaggedError<TuiError, { readonly brand: unique symbol }>()('TuiError', {
    reason: Schema.TaggedUnion({
        Capability: { capability: Schema.Literals(['tty', 'color', 'interactive']) },
        Launch: {},
        Clipboard: { operation: Schema.Literals(['read', 'write', 'clear']), status: Schema.Literals(['unsupported', 'failed']) },
        DevTools: { server: Schema.optionalKey(Schema.String) },
    }),
    subject: Schema.String,
    cause: Schema.optionalKey(Schema.Defect()),
    message: Schema.String,
}) {
    static readonly of = (reason: TuiError['reason'], subject: string) => (cause?: unknown) =>
        TuiError.make({
            reason,
            subject,
            ...(cause === undefined ? undefined : { cause }),
            message: [subject, String.noCase(reason._tag), ...Record.values(Struct.omit(reason, ['_tag'])).filter(Predicate.isNotUndefined)].join(' '),
        });

    override get [ErrorReporter.severity](): LogLevel.Severity {
        return this.reason._tag === 'Launch' ? 'Error' : 'Warn';
    }

    override get [ErrorReporter.attributes]() {
        return { reason: this.reason._tag, subject: this.subject };
    }
}

// --- [EXPORTS] -------------------------------------------------------------------------

export { TuiError };
