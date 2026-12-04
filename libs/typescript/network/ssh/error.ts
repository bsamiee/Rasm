import { Array, Cause, ErrorReporter, type LogLevel, Match, PlatformError, Schema, String } from 'effect';
import { Socket } from 'effect/socket';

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
        const normalized = normalizeReason(reason);
        return SshError.make({
            reason: normalized,
            subject,
            ...(cause === undefined ? {} : { cause }),
            message: [subject, String.toLowerCase(normalized._tag), ...formatReason(normalized)].map(String.trim).filter(String.isNonEmpty).join(' '),
        });
    };

    // --- [REPORTING]

    override get [ErrorReporter.severity](): LogLevel.Severity {
        return SshError.fields.reason.isAnyOf(['Unreachable', 'Protocol'])(this.reason) ? 'Warn' : 'Info';
    }

    // --- [CONVERSIONS]

    toPlatformError(module: string, method: string, pathOrDescriptor?: string | number): PlatformError.PlatformError {
        if (this.reason._tag === 'Sftp' && this.reason.code === 23) {
            return PlatformError.badArgument({ module, method, description: this.message, cause: this });
        }
        return PlatformError.systemError({
            _tag: platformTag(this.reason, this.cause),
            module,
            method,
            description: this.message,
            ...(pathOrDescriptor === undefined ? {} : { pathOrDescriptor }),
            cause: this,
        });
    }
}

// --- [OPERATIONS] ----------------------------------------------------------------------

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
const normalizeReason = (reason: SshError['reason']): SshError['reason'] => {
    if (reason._tag !== 'Unreachable' || reason.output === undefined) {
        return reason;
    }
    const trimmed = reason.output.trim();
    return String.isNonEmpty(trimmed) ? { _tag: 'Unreachable', output: trimmed } : { _tag: 'Unreachable' };
};
const formatReason = SshError.fields.reason.match({
    Signal: ({ signal }) => [signal],
    Unreachable: ({ output }) => Array.fromNullishOr(output),
    Refused: ({ detail }) => [detail],
    Protocol: ({ detail }) => [detail],
    Sftp: ({ code, detail }) => [`${code}`, detail],
});
const unreachableTag = (cause: unknown): PlatformError.SystemErrorTag =>
    Match.value(cause).pipe(
        Match.when(Cause.isTimeoutError, () => 'TimedOut' as const),
        Match.when(Socket.isSocketError, ({ reason }) =>
            Match.value(reason).pipe(
                Match.tag('SocketOpenError', ({ kind }) => (kind === 'Timeout' ? ('TimedOut' as const) : ('Unknown' as const))),
                Match.tag('SocketCloseError', () => 'UnexpectedEof' as const),
                Match.orElse(() => 'Unknown' as const),
            ),
        ),
        Match.orElse(() => 'Unknown' as const),
    );
const platformTag = (reason: SshError['reason'], cause: unknown): PlatformError.SystemErrorTag =>
    SshError.fields.reason.match(reason, {
        Signal: () => 'Unknown' as const,
        Unreachable: () => unreachableTag(cause),
        Refused: () => 'PermissionDenied' as const,
        Protocol: () => 'InvalidData' as const,
        Sftp: ({ code }) => sftpTags[code] ?? ('Unknown' as const),
    });

// --- [EXPORTS] -------------------------------------------------------------------------

export { SshError };
