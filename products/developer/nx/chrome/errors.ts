import { Record, Schema, String, Struct } from 'effect';

// --- [ERRORS] --------------------------------------------------------------------------

class ChromeError extends Schema.TaggedError<ChromeError, { readonly brand: unique symbol }>()('ChromeError', {
    reason: Schema.TaggedUnion({ Undecodable: {}, Refused: { answer: Schema.String } }),
    subject: Schema.String,
    cause: Schema.optionalKey(Schema.Defect()),
    message: Schema.String,
}) {
    static readonly of = (reason: ChromeError['reason'], subject: string) => (cause?: unknown) => ChromeError.make({ reason, subject, ...(cause !== undefined && { cause }), message: [subject, String.toLowerCase(reason._tag), ...Record.values(Struct.omit(reason, ['_tag']))].join(' ') });
}

// --- [EXPORTS] -------------------------------------------------------------------------

export { ChromeError };
