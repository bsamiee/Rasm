import { ReasonError } from '@rasm/errors/reason';
import { ErrorReporter, type LogLevel, Schema } from 'effect';

// --- [ERRORS] --------------------------------------------------------------------------

class TypographyError extends Schema.TaggedError<TypographyError, { readonly brand: unique symbol }>()(
    'TypographyError',
    ReasonError.fields({
        Unreadable: {},
        Unsupported: {},
        Unmapped: { characters: Schema.NonEmptyArray(Schema.String) },
    }),
) {
    // --- [CONSTRUCTORS]

    static readonly of = (reason: TypographyError['reason'], subject: string, cause?: unknown) => TypographyError.make(ReasonError.input(reason, subject, cause));

    static readonly from = (reason: TypographyError['reason'], subject: string) => (cause?: unknown) => TypographyError.of(reason, subject, cause);

    // --- [REPORTING]

    override get [ErrorReporter.severity](): LogLevel.Severity {
        return TypographyError.fields.reason.guards.Unreadable(this.reason) ? 'Warn' : 'Info';
    }

    override get [ErrorReporter.ignore]() {
        return this[ErrorReporter.severity] === 'Info';
    }

    override get [ErrorReporter.attributes]() {
        return ReasonError.attributes(this);
    }
}

// --- [EXPORTS] -------------------------------------------------------------------------

export { TypographyError };
