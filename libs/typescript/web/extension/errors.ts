import { ReasonError } from '@rasm/errors/reason';
import { Effect, ErrorReporter, type LogLevel, Schema } from 'effect';

// --- [CONSTANTS] -----------------------------------------------------------------------

const DEFAULT_REASON = { _tag: 'Refused' } as const;
const SEVERITIES = {
    Unavailable: 'Warn',
    Refused: 'Info',
    Unreadable: 'Info',
    Undecodable: 'Error',
    Missing: 'Error',
} as const satisfies Record<ExtensionError['reason']['_tag'], LogLevel.Severity>;

// --- [ERRORS] --------------------------------------------------------------------------

class ExtensionError extends ReasonError.tagged<ExtensionError>()('ExtensionError', {
    Unavailable: {},
    Refused: { detail: Schema.optionalKey(Schema.String) },
    Unreadable: {},
    Undecodable: {},
    Missing: { expected: Schema.String },
}) {
    // --- [CONSTRUCTORS]

    static override readonly call = <A>(subject: string, run: () => Promise<A>, reason: ExtensionError['reason'] = DEFAULT_REASON) => Effect.tryPromise({ try: run, catch: ExtensionError.from(reason, subject) });

    static readonly try = <A>(subject: string, run: () => A, reason: ExtensionError['reason'] = DEFAULT_REASON) => Effect.try({ try: run, catch: ExtensionError.from(reason, subject) });

    // --- [REPORTING]

    override get [ErrorReporter.severity](): LogLevel.Severity {
        return SEVERITIES[this.reason._tag];
    }
}

// --- [EXPORTS] -------------------------------------------------------------------------

export { ExtensionError };
