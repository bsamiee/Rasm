import { ATTR_PROCESS_COMMAND_LINE, ATTR_PROCESS_EXIT_CODE } from '@opentelemetry/semantic-conventions/incubating';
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

    static readonly attributes = ExitError.fields.reason.match({ Exited: ({ code }) => ({ [ATTR_PROCESS_EXIT_CODE]: code }), Signaled: ({ signal }) => ({ 'process.exit.signal': signal }) });

    override get [ErrorReporter.attributes]() {
        return { [ATTR_PROCESS_COMMAND_LINE]: this.command, reason: this.reason._tag, ...ExitError.attributes(this.reason) };
    }
}

// --- [EXPORTS] -------------------------------------------------------------------------

export { ExitError };
