import { ReasonError } from '@rasm/errors/reason';
import { ErrorReporter, type LogLevel, Schema } from 'effect';

// --- [ERRORS] --------------------------------------------------------------------------

class TypographyError extends ReasonError.tagged<TypographyError>()('TypographyError', {
    Unreadable: {},
    Unsupported: {},
    Unmapped: { characters: Schema.NonEmptyArray(Schema.String) },
}) {
    // --- [REPORTING]

    override get [ErrorReporter.severity](): LogLevel.Severity {
        return TypographyError.fields.reason.guards.Unreadable(this.reason) ? 'Warn' : 'Info';
    }
}

// --- [EXPORTS] -------------------------------------------------------------------------

export { TypographyError };
