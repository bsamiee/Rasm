import { Record, Schema, String, Struct } from 'effect';

// --- [ERRORS] --------------------------------------------------------------------------

class UxpError extends Schema.TaggedError<UxpError, { readonly brand: unique symbol }>()('UxpError', {
    reason: Schema.TaggedUnion({
        Undecodable: {},
        Shadowed: { written: Schema.String, stated: Schema.String },
        Missing: { file: Schema.String },
        Unsupported: { platform: Schema.String, supported: Schema.String },
        Unavailable: {},
        Refused: { answer: Schema.String },
        Disconnected: {},
    }),
    subject: Schema.String,
    cause: Schema.optionalKey(Schema.Defect()),
    message: Schema.String,
}) {
    static readonly of = (reason: UxpError['reason'], subject: string) => (cause?: unknown) => UxpError.make({ reason, subject, ...(cause !== undefined && { cause }), message: [subject, String.toLowerCase(reason._tag), ...Record.values(Struct.omit(reason, ['_tag']))].join(' ') });
}

// --- [EXPORTS] -------------------------------------------------------------------------

export { UxpError };
