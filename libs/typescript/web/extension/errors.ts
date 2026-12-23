import { ReasonError } from '@rasm/errors/reason';
import { Effect, ErrorReporter, type LogLevel, Schema } from 'effect';

// --- [VALUES] --------------------------------------------------------------------------

const DEFAULT_REASON = { _tag: 'Refused' } as const;
const SEVERITIES = { Unavailable: 'Warn', Refused: 'Info', Unreadable: 'Info', Undecodable: 'Error', Missing: 'Error' } as const satisfies Record<ExtensionError['reason']['_tag'], LogLevel.Severity>;

// --- [TYPES] ---------------------------------------------------------------------------

class ExtensionError extends ReasonError.tagged<ExtensionError>()('ExtensionError', { Unavailable: {}, Refused: { detail: Schema.optionalKey(Schema.String) }, Unreadable: {}, Undecodable: {}, Missing: { expected: Schema.String } }) {
    static override readonly call = <A>(subject: string, run: () => Promise<A>, reason: ExtensionError['reason'] = DEFAULT_REASON) => Effect.tryPromise({ try: run, catch: ExtensionError.from(reason, subject) });

    static readonly try = <A>(subject: string, run: () => A, reason: ExtensionError['reason'] = DEFAULT_REASON) => Effect.try({ try: run, catch: ExtensionError.from(reason, subject) });

    override get [ErrorReporter.severity](): LogLevel.Severity {
        return SEVERITIES[this.reason._tag];
    }
}

// --- [EXPORTS] -------------------------------------------------------------------------

export { ExtensionError };
