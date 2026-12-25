import { ReasonError } from '@rasm/errors/reason';
import { ProcessError } from '@rasm/process/errors';
import { Cause, PlatformError, Schema } from 'effect';

// --- [VALUES] --------------------------------------------------------------------------

const INVALID_PARAMETER = 23;
const sftpTags = new Map<number, PlatformError.SystemErrorTag>([
    [1, 'UnexpectedEof'],
    [2, 'NotFound'],
    [3, 'PermissionDenied'],
    [5, 'InvalidData'],
    [7, 'UnexpectedEof'],
    [9, 'BadResource'],
    [10, 'NotFound'],
    [11, 'AlreadyExists'],
    [12, 'PermissionDenied'],
    [17, 'Busy'],
    [18, 'DirectoryNotEmpty'],
    [19, 'BadResource'],
    [20, 'InvalidData'],
    [21, 'BadResource'],
    [22, 'PermissionDenied'],
    [24, 'BadResource'],
    [25, 'Busy'],
    [26, 'PermissionDenied'],
    [27, 'Busy'],
    [28, 'InvalidData'],
    [29, 'InvalidData'],
    [30, 'InvalidData'],
]);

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
