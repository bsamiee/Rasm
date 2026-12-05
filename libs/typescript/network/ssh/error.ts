import { Array, Cause, ErrorReporter, Filter, type LogLevel, Match, PlatformError, Schema, String } from 'effect';
import { Socket } from 'effect/socket';

// --- [CONSTANTS] -----------------------------------------------------------------------

const sftpInvalidParameter = 23;
const sftpTags: Readonly<Record<number, PlatformError.SystemErrorTag>> = {
    1: 'UnexpectedEof',
    2: 'NotFound',
    3: 'PermissionDenied',
    5: 'InvalidData',
    7: 'UnexpectedEof',
    9: 'BadResource',
    10: 'NotFound',
    11: 'AlreadyExists',
    12: 'PermissionDenied',
    17: 'Busy',
    18: 'DirectoryNotEmpty',
    19: 'BadResource',
    20: 'InvalidData',
    21: 'BadResource',
    22: 'PermissionDenied',
    24: 'BadResource',
    25: 'Busy',
    26: 'PermissionDenied',
    27: 'Busy',
    28: 'InvalidData',
    29: 'InvalidData',
    30: 'InvalidData',
};

// --- [ERRORS] --------------------------------------------------------------------------

class SshError extends Schema.TaggedError<SshError, { readonly brand: unique symbol }>()('SshError', {
    reason: Schema.TaggedUnion({
        Signal: { signal: Schema.String },
        Unreachable: { output: Schema.optionalKey(Schema.NonEmptyString) },
        Refused: { detail: Schema.String },
        Protocol: { detail: Schema.String },
        Sftp: { code: Schema.Int.check(Schema.isGreaterThanOrEqualTo(0)), detail: Schema.String },
    }),
    subject: Schema.String,
    cause: Schema.optionalKey(Schema.Defect()),
    message: Schema.String,
}) {
    // --- [CONSTRUCTORS]

    static readonly of = (reason: SshError['reason'], subject: string) => (cause?: unknown) => {
        let normalized = reason;
        if (reason._tag === 'Unreachable' && reason.output !== undefined) {
            normalized = String.hasNonWhitespace(reason.output) ? { _tag: 'Unreachable', output: reason.output.trim() } : { _tag: 'Unreachable' };
        }
        const parts = SshError.fields.reason.match(normalized, {
            Signal: ({ signal }) => [signal],
            Unreachable: ({ output }) => Array.fromNullishOr(output),
            Refused: ({ detail }) => [detail],
            Protocol: ({ detail }) => [detail],
            Sftp: ({ code, detail }) => [`${code}`, detail],
        });
        return SshError.make({
            reason: normalized,
            subject,
            ...(cause === undefined ? {} : { cause }),
            message: [subject, String.toLowerCase(normalized._tag), ...parts].map(String.trim).filter(String.isNonEmpty).join(' '),
        });
    };

    // --- [REPORTING]

    override readonly [ErrorReporter.severity]: LogLevel.Severity = SshError.fields.reason.isAnyOf(['Unreachable', 'Protocol'])(this.reason) ? 'Warn' : 'Info';

    // --- [CONVERSIONS]

    toPlatformError(module: string, method: string, pathOrDescriptor?: string | number): PlatformError.PlatformError {
        if (this.reason._tag === 'Sftp' && this.reason.code === sftpInvalidParameter) {
            return PlatformError.badArgument({ module, method, description: this.message, cause: this });
        }
        const tag: PlatformError.SystemErrorTag = SshError.fields.reason.match(this.reason, {
            Signal: () => 'Unknown' as const,
            Unreachable: () =>
                Match.value<unknown>(this.cause).pipe(
                    Match.when(Cause.isTimeoutError, () => 'TimedOut' as const),
                    Match.whenFilter(Filter.compose(Filter.fromPredicate(Socket.isSocketError), Filter.reason('SocketError', 'SocketOpenError')), ({ kind }) => (kind === 'Timeout' ? ('TimedOut' as const) : ('Unknown' as const))),
                    Match.whenFilter(Filter.compose(Filter.fromPredicate(Socket.isSocketError), Filter.reason('SocketError', 'SocketCloseError')), () => 'UnexpectedEof' as const),
                    Match.orElse(() => 'Unknown' as const),
                ),
            Refused: () => 'PermissionDenied' as const,
            Protocol: () => 'InvalidData' as const,
            Sftp: ({ code }) => sftpTags[code] ?? ('Unknown' as const),
        });
        return PlatformError.systemError({
            _tag: tag,
            module,
            method,
            description: this.message,
            ...(pathOrDescriptor === undefined ? {} : { pathOrDescriptor }),
            cause: this,
        });
    }
}

// --- [EXPORTS] -------------------------------------------------------------------------

export { SshError };
