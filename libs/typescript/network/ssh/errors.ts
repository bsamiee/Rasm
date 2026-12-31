import { ReasonError } from '@rasm/errors/reason';
import { ProcessError } from '@rasm/process/errors';
import { Cause, PlatformError, Record, Schema } from 'effect';

// --- [VALUES] --------------------------------------------------------------------------

const INVALID_PARAMETER = 23;

const sftpTags = new Map<number, PlatformError.SystemErrorTag>(
    Record.toEntries({ AlreadyExists: [11], BadResource: [9, 19, 21, 24], Busy: [17, 25, 27], DirectoryNotEmpty: [18], InvalidData: [5, 20, 28, 29, 30], NotFound: [2, 10], PermissionDenied: [3, 12, 22, 26], UnexpectedEof: [1, 7] }).flatMap(([tag, codes]) => codes.map((code) => [code, tag] as const)),
);

// --- [TYPES] ---------------------------------------------------------------------------

class SshError extends ReasonError.tagged<SshError>()(
    'SshError',
    { Unreachable: { output: Schema.optionalKey(Schema.String) }, Disconnected: { detail: Schema.String }, Refused: { detail: Schema.String }, Protocol: { detail: Schema.String }, Sftp: { code: Schema.Natural, detail: Schema.String } },
    { severity: { Unreachable: 'Warn', Disconnected: 'Warn', Protocol: 'Warn', Refused: 'Info', Sftp: 'Info' } },
) {
    toPlatformError(target: Pick<Parameters<typeof PlatformError.systemError>[0], 'module' | 'method' | 'pathOrDescriptor'>) {
        const failure = { description: this.message, cause: this };
        const systemError = (tag: PlatformError.SystemErrorTag) => PlatformError.systemError({ ...target, ...failure, _tag: tag });
        const connectionError = (tag: PlatformError.SystemErrorTag) => systemError(Cause.isTimeoutError(this.cause) || (isProcessError(this.cause) && 'after' in this.cause.reason) ? 'TimedOut' : tag);
        return SshError.fields.reason.match(this.reason, {
            Unreachable: () => connectionError('Unknown'),
            Disconnected: () => connectionError('UnexpectedEof'),
            Refused: () => systemError('PermissionDenied'),
            Protocol: () => systemError('InvalidData'),
            Sftp: ({ code }) => (code === INVALID_PARAMETER ? PlatformError.badArgument({ module: target.module, method: target.method, ...failure }) : systemError(sftpTags.get(code) ?? 'Unknown')),
        });
    }
}

// --- [OPERATIONS] ----------------------------------------------------------------------

const isProcessError = Schema.is(ProcessError);

// --- [EXPORTS] -------------------------------------------------------------------------

export { SshError };
