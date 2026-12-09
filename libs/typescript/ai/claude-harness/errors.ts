import { ReasonError } from '@rasm/errors/reason';
import { ErrorReporter, type LogLevel, Schema } from 'effect';

// --- [CONSTANTS] -----------------------------------------------------------------------

const cases = {
    Refused: { event: Schema.String, detail: Schema.String.pipe(Schema.optionalKey) },
    Unconfigured: { missing: Schema.NonEmptyArray(Schema.String).pipe(Schema.optionalKey) },
    Conflict: { owner: Schema.String },
    InvalidReply: { detail: Schema.String.pipe(Schema.optionalKey) },
    Failed: { event: Schema.String },
} as const;
const SEVERITY = {
    Refused: 'Info',
    Unconfigured: 'Error',
    Conflict: 'Warn',
    InvalidReply: 'Warn',
    Failed: 'Error',
} as const satisfies Record<keyof typeof cases, LogLevel.Severity>;

// --- [ERRORS] --------------------------------------------------------------------------

class HarnessError extends Schema.TaggedError<HarnessError, { readonly brand: unique symbol }>()('HarnessError', ReasonError.fields(cases)) {
    // --- [CONSTRUCTORS]

    static readonly of = (reason: HarnessError['reason'], subject: string, cause?: unknown) => HarnessError.make(ReasonError.input(reason, subject, cause));
    static readonly from = (reason: HarnessError['reason'], subject: string) => (cause?: unknown) => HarnessError.of(reason, subject, cause);

    // --- [REPORTING]

    override get [ErrorReporter.severity](): LogLevel.Severity {
        return SEVERITY[this.reason._tag];
    }

    override get [ErrorReporter.ignore](): boolean {
        return this[ErrorReporter.severity] === 'Info';
    }

    override get [ErrorReporter.attributes]() {
        return ReasonError.attributes(this);
    }
}

// --- [EXPORTS] -------------------------------------------------------------------------

export { HarnessError };
