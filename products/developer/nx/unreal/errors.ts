import { Array, Record, Schema, String, Struct } from 'effect';

// --- [ERRORS] --------------------------------------------------------------------------

class UnrealError extends Schema.TaggedError<UnrealError, { readonly brand: unique symbol }>()('UnrealError', {
    reason: Schema.TaggedUnion({
        UnsupportedHost: { platform: Schema.String },
        Missing: { searched: Schema.Array(Schema.String) },
        Undecodable: {},
        Mismatch: { field: Schema.String, written: Schema.Union([Schema.String, Schema.Int]), read: Schema.Union([Schema.String, Schema.Int]) },
        UnknownProject: { project: Schema.String },
        Refused: { findings: Schema.NonEmptyArray(Schema.String) },
        AutomationFailed: { tests: Schema.Array(Schema.String), log: Schema.String, crashes: Schema.Array(Schema.String) },
        Unavailable: {},
    }),
    subject: Schema.String,
    cause: Schema.optionalKey(Schema.Defect()),
    message: Schema.String,
}) {
    static readonly of = (reason: UnrealError['reason'], subject: string) => (cause?: unknown) =>
        UnrealError.make({
            reason,
            subject,
            ...(cause !== undefined && { cause }),
            message: [`${subject}: ${String.noCase(reason._tag)}`, ...Record.toEntries(Struct.omit(reason, ['_tag'])).map(([field, value]) => [field, Array.ensure(value).join('\n')].join(': '))].join('\n'),
        });
}

// --- [EXPORTS] -------------------------------------------------------------------------

export { UnrealError };
