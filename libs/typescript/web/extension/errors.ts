import { ReasonError } from '@rasm/errors/reason';
import { Effect, ErrorReporter, type LogLevel, Schema } from 'effect';

// --- [ERRORS] --------------------------------------------------------------------------

class ExtensionError extends Schema.TaggedError<ExtensionError, { readonly brand: unique symbol }>()(
    'ExtensionError',
    ReasonError.fields({
        Unavailable: {},
        Refused: {},
        Unreadable: {},
    }),
) {
    // --- [CONSTRUCTORS]

    static readonly of = (reason: ExtensionError['reason'], subject: string, cause?: unknown) => ExtensionError.make(ReasonError.input(reason, subject, cause));

    static readonly from = (reason: ExtensionError['reason'], subject: string) => (cause?: unknown) => ExtensionError.of(reason, subject, cause);

    static override readonly call = <A>(subject: string, run: () => Promise<A>, reason?: ExtensionError['reason']) => Effect.tryPromise({ try: run, catch: ExtensionError.from(reason ?? { _tag: 'Refused' }, subject) });

    // --- [REPORTING]

    override get [ErrorReporter.severity](): LogLevel.Severity {
        return this.reason._tag === 'Unavailable' ? 'Warn' : 'Info';
    }

    override get [ErrorReporter.ignore](): boolean {
        return this[ErrorReporter.severity] === 'Info';
    }

    override get [ErrorReporter.attributes]() {
        return ReasonError.attributes(this);
    }
}

// --- [EXPORTS] -------------------------------------------------------------------------

export { ExtensionError };
