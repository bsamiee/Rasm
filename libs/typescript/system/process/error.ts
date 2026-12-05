import { Array, Option, Schema, String } from 'effect';
import { Signal } from '#/signal';

// --- [MODELS] --------------------------------------------------------------------------

const ExitReason = Schema.TaggedUnion({
    Exited: { code: Schema.Int },
    Signaled: { signal: Signal },
});

// --- [ERRORS] --------------------------------------------------------------------------

class ExitError extends Schema.TaggedError<ExitError, { readonly brand: unique symbol }>()('ExitError', {
    command: Schema.String,
    reason: ExitReason,
    stdout: Schema.String,
    stderr: Schema.String,
    message: Schema.String,
}) {
    static readonly of = (exited: Pick<ExitError, 'command' | 'reason' | 'stdout' | 'stderr'>) =>
        ExitError.make({
            ...exited,
            message: [
                ExitReason.match(exited.reason, {
                    Exited: ({ code }) => `${exited.command} exited ${code}`,
                    Signaled: ({ signal }) => `${exited.command} killed by ${signal}`,
                }),
                ...Option.toArray(Array.findFirst([exited.stderr, exited.stdout], (output) => Option.liftPredicate(output.trim(), String.isNonEmpty))),
            ].join(': '),
        });
}

// --- [EXPORTS] -------------------------------------------------------------------------

export { ExitError };
