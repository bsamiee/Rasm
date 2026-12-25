import { ATTR_ERROR_TYPE } from '@opentelemetry/semantic-conventions';
import { ATTR_PROCESS_COMMAND_LINE, ATTR_PROCESS_EXIT_CODE, ATTR_PROCESS_WORKING_DIRECTORY } from '@opentelemetry/semantic-conventions/incubating';
import { ReasonError } from '@rasm/errors/reason';
import { Array, Duration, ErrorReporter, Option, Record, Schema, String } from 'effect';
import { Signal } from '#/signal';

// --- [TYPES] ---------------------------------------------------------------------------

class ExitError extends Schema.TaggedError<ExitError, { readonly brand: unique symbol }>()('ExitError', {
    reason: Schema.TaggedUnion({ Exited: { code: Schema.Int }, Signaled: { signal: Schema.toType(Signal) } }),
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

class ProcessError extends ReasonError.tagged<ProcessError>()(
    'ProcessError',
    { Exited: { code: Schema.Int }, Signaled: { signal: Schema.toType(Signal) }, StartTimedOut: { after: Schema.Duration }, TimedOut: { after: Schema.Duration } },
    { severity: { Exited: 'Warn', Signaled: 'Warn', StartTimedOut: 'Warn', TimedOut: 'Warn' }, fields: { cwd: Schema.optionalKey(Schema.String), stdout: Schema.String, stderr: Schema.String } },
) {
    static override format(reason: ProcessError['reason'], subject: string, _: unknown, { stdout, stderr }: Pick<ProcessError, 'stdout' | 'stderr'>) {
        const ended = ProcessError.fields.reason.match(reason, { Exited: ({ code }) => `exited ${code}`, Signaled: ({ signal }) => `signaled ${signal}`, StartTimedOut: ({ after }) => `did not start within ${Duration.format(after)}`, TimedOut: ({ after }) => `timed out after ${Duration.format(after)}` });
        return [`${subject} ${ended}`, ...Option.toArray(Array.findFirst([stderr.trim(), stdout.trim()], String.isNonEmpty))].join(': ');
    }

    static attributes({ reason, subject, cwd }: Pick<ProcessError, 'reason'> & Partial<Pick<ProcessError, 'subject' | 'cwd'>>) {
        return {
            ...Record.getSomes({ [ATTR_PROCESS_COMMAND_LINE]: Option.fromUndefinedOr(subject), [ATTR_PROCESS_WORKING_DIRECTORY]: Option.fromUndefinedOr(cwd) }),
            ...ProcessError.fields.reason.match(reason, { Exited: ({ code }) => ({ [ATTR_PROCESS_EXIT_CODE]: code }), Signaled: ({ signal }) => ({ [ATTR_ERROR_TYPE]: signal }), StartTimedOut: ({ _tag }) => ({ [ATTR_ERROR_TYPE]: _tag }), TimedOut: ({ _tag }) => ({ [ATTR_ERROR_TYPE]: _tag }) }),
        };
    }

    withOutput(output: Partial<Pick<ProcessError, 'stdout' | 'stderr'>>) {
        const { reason, subject, cause, cwd, stdout, stderr } = this;
        return ProcessError.of(reason, subject, cause, { ...(cwd !== undefined && { cwd }), stdout, stderr, ...output });
    }
}

// --- [EXPORTS] -------------------------------------------------------------------------

export { ExitError, ProcessError };
