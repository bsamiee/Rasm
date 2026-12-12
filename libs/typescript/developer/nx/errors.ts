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

class NxError extends ReasonError.tagged<NxError>()('NxError', {
    Undecodable: { files: Schema.NonEmptyArray(Schema.String).pipe(Schema.optionalKey) },
    Missing: { expected: Schema.String.pipe(Schema.optionalKey), searched: Schema.Array(Schema.String).pipe(Schema.optionalKey) },
    Mismatch: { field: Schema.String.pipe(Schema.optionalKey), expected: Schema.String, actual: Schema.String },
    Refused: { detail: Schema.String.pipe(Schema.optionalKey), findings: Schema.NonEmptyArray(Schema.String).pipe(Schema.optionalKey) },
    Unsupported: { expected: Schema.String, actual: Schema.String },
    Unavailable: {},
    Stale: { changed: Schema.NonEmptyArray(Schema.String), rebuild: Schema.String },
    Ambiguous: { candidates: Schema.NonEmptyArray(Schema.String) },
}) {
    // --- [REPORTING]

    override get [ErrorReporter.severity](): LogLevel.Severity {
        return SEVERITY[this.reason._tag];
    }
}

// --- [EXPORTS] -------------------------------------------------------------------------

export { NxError };
