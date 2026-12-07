import { Record, Schema, String, Struct } from 'effect';

// --- [ERRORS] --------------------------------------------------------------------------

class NxError extends Schema.TaggedError<NxError, { readonly brand: unique symbol }>()('NxError', {
    reason: Schema.TaggedUnion({
        Failed: {},
        Missing: {},
        Refused: { received: Schema.String, accepted: Schema.String },
    }),
    subject: Schema.String,
    cause: Schema.optionalKey(Schema.Defect()),
    message: Schema.String,
}) {
    static readonly of = (reason: NxError['reason'], subject: string) => (cause?: unknown) => NxError.make({ reason, subject, ...(cause === undefined ? {} : { cause }), message: [subject, String.toLowerCase(reason._tag), ...Record.toEntries(Struct.omit(reason, ['_tag'])).flat()].join(' ') });
}

// --- [EXPORTS] -------------------------------------------------------------------------

export { NxError };
