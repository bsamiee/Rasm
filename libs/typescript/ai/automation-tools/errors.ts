import { ReasonError } from '@rasm/errors/reason';
import { ErrorReporter, type LogLevel, Schema } from 'effect';

// --- [CONSTANTS] -----------------------------------------------------------------------

const cases = {
    NoTarget: { next: Schema.String, status: Schema.optionalKey(Schema.String), showing: Schema.NonEmptyArray(Schema.String).pipe(Schema.optionalKey) },
    TargetPreempted: {},
    StaleImage: { windows: Schema.NonEmptyArray(Schema.Finite) },
    WatchEnded: { beforeReady: Schema.Boolean },
    NotInterned: {},
    Unsupported: { capability: Schema.Literals(['linkedSource', 'renderer']) },
} as const;
const SEVERITY = {
    NoTarget: 'Info',
    TargetPreempted: 'Info',
    StaleImage: 'Info',
    WatchEnded: 'Warn',
    NotInterned: 'Warn',
    Unsupported: 'Info',
} as const satisfies Record<keyof typeof cases, LogLevel.Severity>;

// --- [ERRORS] --------------------------------------------------------------------------

class AutomationToolsError extends Schema.TaggedError<AutomationToolsError, { readonly brand: unique symbol }>()('AutomationToolsError', ReasonError.fields(cases)) {
    // --- [CONSTRUCTORS]

    static readonly of = (reason: AutomationToolsError['reason'], subject: string, cause?: unknown) => AutomationToolsError.make(ReasonError.input(reason, subject, cause));
    static readonly from = (reason: AutomationToolsError['reason'], subject: string) => (cause?: unknown) => AutomationToolsError.of(reason, subject, cause);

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

export { AutomationToolsError };
