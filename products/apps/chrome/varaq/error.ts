import { Schema, String } from 'effect';

// --- [ERRORS] --------------------------------------------------------------------------

class SwitchError extends Schema.TaggedError<SwitchError, { readonly brand: unique symbol }>()('SwitchError', {
    reason: Schema.TaggedUnion({ Unhosted: {}, Uncaptured: {}, Gone: {} }),
    subject: Schema.String,
    cause: Schema.optionalKey(Schema.Defect()),
    message: Schema.String,
}) {
    static readonly of =
        (reason: SwitchError['reason'], subject: string) =>
        (cause?: unknown): SwitchError =>
            SwitchError.make({ reason, subject, ...(cause === undefined ? {} : { cause }), message: `${subject} ${String.toLowerCase(reason._tag)}` });
}

// --- [EXPORTS] -------------------------------------------------------------------------

export { SwitchError };
