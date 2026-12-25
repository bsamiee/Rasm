import { ATTR_ERROR_TYPE } from '@opentelemetry/semantic-conventions';
import { ATTR_PROCESS_COMMAND_LINE, ATTR_PROCESS_EXIT_CODE, ATTR_PROCESS_WORKING_DIRECTORY } from '@opentelemetry/semantic-conventions/incubating';
import { Array, ErrorReporter, Option, Schema, String } from 'effect';
import { Signal } from '#/posix/signal';

// --- [TYPES] ---------------------------------------------------------------------------

class ExitError extends Schema.TaggedError<ExitError, { readonly brand: unique symbol }>()('ExitError', {
    reason: Schema.TaggedUnion({ Exited: { code: Schema.Int }, Signaled: { signal: Signal } }),
    subject: Schema.String,
    cwd: Schema.optionalKey(Schema.String),
    stdout: Schema.String,
    stderr: Schema.String,
    message: Schema.String,
}) {
    static readonly of = (exited: Pick<ExitError, 'subject' | 'cwd' | 'reason' | 'stdout' | 'stderr'>) =>
        ExitError.make({
            ...exited,
            message: [`${exited.subject} ${ExitError.fields.reason.match(exited.reason, { Exited: ({ code }) => `exited ${code}`, Signaled: ({ signal }) => `signaled ${signal}` })}`, ...Option.toArray(Array.findFirst([exited.stderr.trim(), exited.stdout.trim()], String.isNonEmpty))].join(': '),
        });

    static readonly attributes = ExitError.fields.reason.match({ Exited: ({ code }) => ({ [ATTR_PROCESS_EXIT_CODE]: code }), Signaled: ({ signal }) => ({ [ATTR_ERROR_TYPE]: signal }) });

    override get [ErrorReporter.severity]() {
        return 'Warn' as const;
    }

    override get [ErrorReporter.ignore]() {
        return false;
    }

    override get [ErrorReporter.attributes]() {
        return { [ATTR_PROCESS_COMMAND_LINE]: this.subject, ...(this.cwd !== undefined && { [ATTR_PROCESS_WORKING_DIRECTORY]: this.cwd }), ...ExitError.attributes(this.reason) };
    }
}

// --- [EXPORTS] -------------------------------------------------------------------------

export { ExitError };
