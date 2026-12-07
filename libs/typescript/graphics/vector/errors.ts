import { ErrorReporter, type LogLevel, Schema, String } from 'effect';

// --- [ERRORS] --------------------------------------------------------------------------

class VectorError extends Schema.TaggedError<VectorError, { readonly brand: unique symbol }>()('VectorError', {
    reason: Schema.TaggedUnion({
        InvalidPath: {},
        InvalidTransform: {},
        InvalidViewBox: {},
        InvalidBuffer: {},
        InvalidPointCount: {},
    }),
    subject: Schema.String,
    cause: Schema.optionalKey(Schema.Defect()),
    message: Schema.String,
}) {
    // --- [CONSTRUCTORS]

    static readonly of = (reason: VectorError['reason']['_tag'], subject: string) => (cause?: unknown) =>
        VectorError.make({
            reason: { _tag: reason },
            subject,
            ...(cause === undefined ? {} : { cause }),
            message: `${subject} ${String.toLowerCase(reason)}`,
        });

    // --- [REPORTING]

    override readonly [ErrorReporter.severity]: LogLevel.Severity = this.reason._tag === 'InvalidBuffer' ? 'Warn' : 'Info';
    override get [ErrorReporter.attributes](): Record<string, unknown> {
        return { reason: this.reason._tag, subject: this.subject };
    }
}

// --- [EXPORTS] -------------------------------------------------------------------------

export { VectorError };
