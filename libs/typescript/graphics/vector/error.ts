import { Schema, String } from 'effect';

// --- [ERRORS] --------------------------------------------------------------------------

class VectorError extends Schema.TaggedError<VectorError, { readonly brand: unique symbol }>()('VectorError', {
    reason: Schema.TaggedUnion({
        InvalidPath: {},
        InvalidTransform: {},
        InvalidViewBox: {},
        InvalidBuffer: {},
    }),
    subject: Schema.String,
    cause: Schema.optionalKey(Schema.Defect()),
    message: Schema.String,
}) {
    static readonly of = (reason: VectorError['reason']['_tag'], subject: string) => (cause?: unknown) =>
        VectorError.make({
            reason: { _tag: reason },
            subject,
            ...(cause === undefined ? {} : { cause }),
            message: `${subject} ${String.toLowerCase(reason)}`,
        });
}

// --- [EXPORTS] -------------------------------------------------------------------------

export { VectorError };
