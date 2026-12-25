import { ReasonError } from '@rasm/errors/reason';
import { Schema } from 'effect';

// --- [TYPES] ---------------------------------------------------------------------------

class AutomationToolsError extends ReasonError.tagged<AutomationToolsError>()(
    'AutomationToolsError',
    {
        NoTarget: { next: Schema.String, status: Schema.optionalKey(Schema.String), showing: Schema.NonEmptyArray(Schema.String).pipe(Schema.optionalKey) },
        TargetPreempted: {},
        StaleImage: { windows: Schema.NonEmptyArray(Schema.Finite) },
        WatchEnded: { beforeReady: Schema.Boolean },
        NotInterned: {},
        Unsupported: { capability: Schema.Literals(['linkedSource', 'renderer']) },
    },
    { severity: { NoTarget: 'Info', TargetPreempted: 'Info', StaleImage: 'Info', WatchEnded: 'Warn', NotInterned: 'Warn', Unsupported: 'Info' } },
) {}

// --- [EXPORTS] -------------------------------------------------------------------------

export { AutomationToolsError };
