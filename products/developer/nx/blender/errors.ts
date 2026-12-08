import { Array, Record, Schema, String, Struct } from 'effect';

// --- [ERRORS] --------------------------------------------------------------------------

class BlenderError extends Schema.TaggedError<BlenderError, { readonly brand: unique symbol }>()('BlenderError', {
    reason: Schema.TaggedUnion({
        Undecodable: {},
        Unsupported: { platform: Schema.String },
        Unlocked: { platform: Schema.String },
        Unbuilt: {},
        Ambiguous: { archives: Schema.Array(Schema.String) },
        Missing: { path: Schema.String },
        Refused: { output: Schema.String },
        Failed: { skipped: Schema.Finite, failures: Schema.Finite, errors: Schema.Finite },
        Mismatch: { expected: Schema.String, actual: Schema.String },
    }),
    subject: Schema.String,
    cause: Schema.optionalKey(Schema.Defect()),
    message: Schema.String,
}) {
    static readonly of = (reason: BlenderError['reason'], subject: string) => (cause?: unknown) =>
        BlenderError.make({
            reason,
            subject,
            ...(cause !== undefined && { cause }),
            message: [`${subject}: ${String.noCase(reason._tag)}`, ...Record.toEntries(Struct.omit(reason, ['_tag'])).map(([field, value]) => [field, Array.ensure(value).join(', ')].join('='))].join(' '),
        });
}

// --- [EXPORTS] -------------------------------------------------------------------------

export { BlenderError };
