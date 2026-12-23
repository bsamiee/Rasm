import { ReasonError } from '@rasm/errors/reason';
import { ErrorReporter, type LogLevel, Schema } from 'effect';

// --- [VALUES] --------------------------------------------------------------------------

const SEVERITY = { Refused: 'Info', Unconfigured: 'Error', Conflict: 'Warn', InvalidReply: 'Warn', Failed: 'Error' } as const satisfies Record<HarnessError['reason']['_tag'], LogLevel.Severity>;

// --- [TYPES] ---------------------------------------------------------------------------

class HarnessError extends ReasonError.tagged<HarnessError>()('HarnessError', {
    Refused: { event: Schema.String, detail: Schema.String.pipe(Schema.optionalKey) },
    Unconfigured: { missing: Schema.NonEmptyArray(Schema.String).pipe(Schema.optionalKey) },
    Conflict: { owner: Schema.String },
    InvalidReply: { detail: Schema.String.pipe(Schema.optionalKey) },
    Failed: { event: Schema.String },
}) {
    override get [ErrorReporter.severity](): LogLevel.Severity {
        return SEVERITY[this.reason._tag];
    }
}

// --- [EXPORTS] -------------------------------------------------------------------------

export { HarnessError };
