import { ErrorReporter, Schema, String } from 'effect';

// --- [ERRORS] --------------------------------------------------------------------------

class TypographyError extends Schema.TaggedError<TypographyError, { readonly brand: unique symbol }>()('TypographyError', {
    reason: Schema.TaggedUnion({ Unreadable: {}, Unsupported: {} }),
    subject: Schema.String,
    cause: Schema.optionalKey(Schema.Defect()),
    message: Schema.String,
}) {
    static readonly of = (reason: TypographyError['reason'], subject: string) => (cause?: unknown) => TypographyError.make({ reason, subject, ...(cause === undefined ? {} : { cause }), message: `${subject} ${String.toLowerCase(reason._tag)}` });
    static readonly unreadable = (subject: string) => TypographyError.of({ _tag: 'Unreadable' }, subject);
    static readonly unsupported = (subject: string) => TypographyError.of({ _tag: 'Unsupported' }, subject)();
    override get [ErrorReporter.attributes]() {
        return { subject: this.subject, reason: this.reason._tag };
    }
}

// --- [EXPORTS] -------------------------------------------------------------------------

export { TypographyError };
