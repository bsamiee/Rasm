import { ReasonError } from '@rasm/errors/reason';
import { Effect, ErrorReporter, type LogLevel } from 'effect';

// --- [ERRORS] --------------------------------------------------------------------------

class ExtensionError extends ReasonError.tagged<ExtensionError>()('ExtensionError', {
    Unavailable: {},
    Refused: {},
    Unreadable: {},
}) {
    // --- [CONSTRUCTORS]

    static override readonly call = <A>(subject: string, run: () => Promise<A>, reason?: ExtensionError['reason']) => Effect.tryPromise({ try: run, catch: ExtensionError.from(reason ?? { _tag: 'Refused' }, subject) });

    // --- [REPORTING]

    override get [ErrorReporter.severity](): LogLevel.Severity {
        return this.reason._tag === 'Unavailable' ? 'Warn' : 'Info';
    }
}

// --- [EXPORTS] -------------------------------------------------------------------------

export { ExtensionError };
