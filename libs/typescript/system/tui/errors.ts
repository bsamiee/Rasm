import { ErrorReporter, type LogLevel, Schema, String } from 'effect';

// --- [ERRORS] --------------------------------------------------------------------------

class TuiError extends Schema.TaggedError<TuiError, { readonly brand: unique symbol }>()('TuiError', {
    reason: Schema.TaggedUnion({ Interactive: {}, Renderer: {}, DevTools: {} }),
    subject: Schema.String,
    cause: Schema.optionalKey(Schema.Defect()),
    message: Schema.String,
}) {
    static readonly of = (reason: TuiError['reason'], subject: string) => (cause?: unknown) => TuiError.make({ reason, subject, ...(cause === undefined ? {} : { cause }), message: `${subject} ${String.noCase(reason._tag)}` });

    override readonly [ErrorReporter.severity]: LogLevel.Severity = 'Warn';

    override get [ErrorReporter.attributes]() {
        return { reason: this.reason._tag, subject: this.subject };
    }
}

// --- [EXPORTS] -------------------------------------------------------------------------

export { TuiError };
