import { Array, Option, Schema, String } from 'effect';

// --- [ERRORS] --------------------------------------------------------------------------

class ExitError extends Schema.TaggedError<ExitError, { readonly brand: unique symbol }>()('ExitError', {
    command: Schema.String,
    code: Schema.Int,
    stdout: Schema.String,
    stderr: Schema.String,
    message: Schema.String,
}) {
    static readonly of = (exited: Pick<ExitError, 'command' | 'code' | 'stdout' | 'stderr'>) =>
        ExitError.make({
            ...exited,
            message: [`${exited.command} exited ${exited.code}`, ...Option.toArray(Array.findFirst([exited.stderr, exited.stdout], (output) => Option.liftPredicate(output.trim(), String.isNonEmpty)))].join(': '),
        });
}

// --- [EXPORTS] -------------------------------------------------------------------------

export { ExitError };
