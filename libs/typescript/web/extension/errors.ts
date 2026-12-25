import { ReasonError } from '@rasm/errors/reason';
import { Effect, Schema } from 'effect';

// --- [VALUES] --------------------------------------------------------------------------

const DEFAULT_REASON = { _tag: 'Refused' } as const;

// --- [TYPES] ---------------------------------------------------------------------------

class ExtensionError extends ReasonError.tagged<ExtensionError>()('ExtensionError', { Unavailable: {}, Refused: { detail: Schema.optionalKey(Schema.String) }, Unreadable: {}, Undecodable: {}, Missing: { expected: Schema.String } }, { severity: { Unavailable: 'Warn', Refused: 'Info', Unreadable: 'Info' } }) {
    static override readonly call = <A>(subject: string, run: () => Promise<A>, reason: ExtensionError['reason'] = DEFAULT_REASON) => Effect.tryPromise({ try: run, catch: ExtensionError.from(reason, subject) });

    static readonly try = <A>(subject: string, run: () => A, reason: ExtensionError['reason'] = DEFAULT_REASON) => Effect.try({ try: run, catch: ExtensionError.from(reason, subject) });
}

// --- [EXPORTS] -------------------------------------------------------------------------

export { ExtensionError };
