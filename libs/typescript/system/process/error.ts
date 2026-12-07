import { Array, ErrorReporter, Option, Schema, String } from 'effect';
import { Signal } from '#/signal';

// --- [ERRORS] --------------------------------------------------------------------------

class ExitError extends Schema.TaggedError<ExitError, { readonly brand: unique symbol }>()('ExitError', {
    command: Schema.String,
    reason: Schema.TaggedUnion({
        Exited: { code: Schema.Int },
        Signaled: { signal: Signal },
    }),
    stdout: Schema.String,
    stderr: Schema.String,
    message: Schema.String,
}) {
    static readonly of = (exited: Pick<ExitError, 'command' | 'reason' | 'stdout' | 'stderr'>) =>
        ExitError.make({
            ...exited,
            message: [
                ExitError.fields.reason.match(exited.reason, {
                    Exited: ({ code }) => `${exited.command} exited ${code}`,
                    Signaled: ({ signal }) => `${exited.command} killed by ${signal}`,
                }),
                ...Option.toArray(Array.findFirst([exited.stderr, exited.stdout], (output) => Option.liftPredicate(output.trim(), String.isNonEmpty))),
            ].join(': '),
        });

    override get [ErrorReporter.attributes]() {
        return ExitError.fields.reason.match(this.reason, {
            Exited: ({ code }) => ({ command: this.command, reason: 'Exited', code }),
            Signaled: ({ signal }) => ({ command: this.command, reason: 'Signaled', signal }),
        });
    }
}

// --- [EXPORTS] -------------------------------------------------------------------------

export { ExitError };
