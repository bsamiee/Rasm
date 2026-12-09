import { ReasonError } from '@rasm/errors/reason';
import { ErrorReporter, type LogLevel, Schema } from 'effect';

// --- [CONSTANTS] -----------------------------------------------------------------------

const SEVERITY = {
    Undecodable: 'Error',
    Missing: 'Warn',
    Mismatch: 'Error',
    Refused: 'Error',
    Unsupported: 'Error',
    Unavailable: 'Warn',
    Stale: 'Warn',
    Ambiguous: 'Error',
} as const satisfies Record<NxError['reason']['_tag'], LogLevel.Severity>;

// --- [ERRORS] --------------------------------------------------------------------------

class NxError extends Schema.TaggedError<NxError, { readonly brand: unique symbol }>()(
    'NxError',
    ReasonError.fields({
        Undecodable: { files: Schema.NonEmptyArray(Schema.String).pipe(Schema.optionalKey) },
        Missing: { expected: Schema.String.pipe(Schema.optionalKey), searched: Schema.Array(Schema.String).pipe(Schema.optionalKey) },
        Mismatch: { field: Schema.String.pipe(Schema.optionalKey), expected: Schema.String, actual: Schema.String },
        Refused: { detail: Schema.String.pipe(Schema.optionalKey), findings: Schema.NonEmptyArray(Schema.String).pipe(Schema.optionalKey) },
        Unsupported: { expected: Schema.String, actual: Schema.String },
        Unavailable: {},
        Stale: { changed: Schema.NonEmptyArray(Schema.String), rebuild: Schema.String },
        Ambiguous: { candidates: Schema.NonEmptyArray(Schema.String) },
    }),
) {
    // --- [CONSTRUCTORS]

    static readonly of = (reason: NxError['reason'], subject: string, cause?: unknown) => NxError.make(ReasonError.input(reason, subject, cause));

    static readonly from = (reason: NxError['reason'], subject: string) => (cause?: unknown) => NxError.of(reason, subject, cause);

    // --- [REPORTING]

    override get [ErrorReporter.severity](): LogLevel.Severity {
        return SEVERITY[this.reason._tag];
    }

    override get [ErrorReporter.ignore](): boolean {
        return false;
    }

    override get [ErrorReporter.attributes]() {
        return ReasonError.attributes(this);
    }
}

// --- [EXPORTS] -------------------------------------------------------------------------

export { NxError };
