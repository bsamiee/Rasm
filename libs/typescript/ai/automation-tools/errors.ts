import { ReasonError } from '@rasm/errors/reason';
import { ErrorReporter, type LogLevel, Schema } from 'effect';

// --- [CONSTANTS] -----------------------------------------------------------------------

const SEVERITY = {
    NoTarget: 'Info',
    TargetPreempted: 'Info',
    StaleImage: 'Info',
    WatchEnded: 'Warn',
    NotInterned: 'Warn',
    Unsupported: 'Info',
} as const satisfies Record<AutomationToolsError['reason']['_tag'], LogLevel.Severity>;

// --- [ERRORS] --------------------------------------------------------------------------

class AutomationToolsError extends ReasonError.tagged<AutomationToolsError>()('AutomationToolsError', {
    NoTarget: { next: Schema.String, status: Schema.optionalKey(Schema.String), showing: Schema.NonEmptyArray(Schema.String).pipe(Schema.optionalKey) },
    TargetPreempted: {},
    StaleImage: { windows: Schema.NonEmptyArray(Schema.Finite) },
    WatchEnded: { beforeReady: Schema.Boolean },
    NotInterned: {},
    Unsupported: { capability: Schema.Literals(['linkedSource', 'renderer']) },
}) {
    // --- [REPORTING]

    override get [ErrorReporter.severity](): LogLevel.Severity {
        return SEVERITY[this.reason._tag];
    }
}

// --- [EXPORTS] -------------------------------------------------------------------------

export { AutomationToolsError };
