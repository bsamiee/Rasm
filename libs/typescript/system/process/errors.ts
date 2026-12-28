import { ATTR_ERROR_TYPE } from '@opentelemetry/semantic-conventions';
import { ATTR_PROCESS_COMMAND_LINE, ATTR_PROCESS_EXIT_CODE, ATTR_PROCESS_WORKING_DIRECTORY } from '@opentelemetry/semantic-conventions/incubating';
import { ReasonError } from '@rasm/errors/reason';
import { Duration, Predicate, Record, Schema, String, UndefinedOr } from 'effect';
import { Signal } from '#/signal';

// --- [TYPES] ---------------------------------------------------------------------------

class ProcessError extends ReasonError.tagged<ProcessError>()(
    'ProcessError',
    { Exited: { code: Schema.Int }, Signaled: { signal: Schema.toType(Signal) }, StartTimedOut: { after: Schema.Duration }, TimedOut: { after: Schema.Duration } },
    { severity: { Exited: 'Warn', Signaled: 'Warn', StartTimedOut: 'Warn', TimedOut: 'Warn' }, fields: { cwd: Schema.optionalKey(Schema.String), stdout: Schema.String, stderr: Schema.String } },
) {
    withOutput(output: Partial<Pick<ProcessError, 'stdout' | 'stderr'>>) {
        const { reason, subject, cause, cwd, stdout, stderr } = this;
        return ProcessError.of(reason, subject, cause, { ...(cwd !== undefined && { cwd }), stdout, stderr, ...output });
    }

    static override format(reason: ProcessError['reason'], subject: string, { stdout, stderr }: Pick<ProcessError, 'stdout' | 'stderr'>) {
        const outcome = ProcessError.fields.reason.match(reason, { Exited: ({ code }) => `exited ${code}`, Signaled: ({ signal }) => `signaled ${signal}`, StartTimedOut: ({ after }) => `did not start within ${Duration.format(after)}`, TimedOut: ({ after }) => `timed out after ${Duration.format(after)}` });
        const diagnostic = stderr.trim();
        return [`${subject} ${outcome}`, String.isNonEmpty(diagnostic) ? diagnostic : stdout.trim()].filter(String.isNonEmpty).join(': ');
    }

    static attributes({ reason, subject, cwd }: Partial<Pick<ProcessError, 'reason' | 'subject' | 'cwd'>>) {
        return { ...Record.filter({ [ATTR_PROCESS_COMMAND_LINE]: subject, [ATTR_PROCESS_WORKING_DIRECTORY]: cwd }, Predicate.isNotUndefined), ...UndefinedOr.map(reason, (value) => ('code' in value ? { [ATTR_PROCESS_EXIT_CODE]: value.code } : { [ATTR_ERROR_TYPE]: 'signal' in value ? value.signal : value._tag })) };
    }
}

// --- [EXPORTS] -------------------------------------------------------------------------

export { ProcessError };
