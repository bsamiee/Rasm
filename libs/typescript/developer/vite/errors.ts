import { Record, Schema, String, Struct } from 'effect';

// --- [ERRORS] --------------------------------------------------------------------------

class BuildError extends Schema.TaggedError<BuildError, { readonly brand: unique symbol }>()('BuildError', {
    reason: Schema.TaggedUnion({ Unsupported: { value: Schema.String }, Oversized: { limit: Schema.String }, Failed: {} }),
    subject: Schema.String,
    cause: Schema.optionalKey(Schema.Defect()),
    message: Schema.String,
}) {
    static readonly of = (reason: BuildError['reason'], subject: string) => (cause?: unknown) => BuildError.make({ reason, subject, ...(cause !== undefined && { cause }), message: [subject, String.toLowerCase(reason._tag), ...Record.values(Struct.omit(reason, ['_tag']))].join(' ') });
}

// --- [EXPORTS] -------------------------------------------------------------------------

export { BuildError };
