import { Array, Cause, ErrorReporter, Filter, Function, type LogLevel, Match, PlatformError, Record, Result, Schema, String, Struct } from 'effect';
import { Socket } from 'effect/socket';

// --- [TYPES] ---------------------------------------------------------------------------

interface CodeOf extends Struct.Lambda {
    <const T extends { readonly code: number }>(self: T): T['code'];
    readonly '~lambda.out': this['~lambda.in'] extends { readonly code: infer C } ? C : never;
}

// --- [CONSTANTS] -----------------------------------------------------------------------

const sftpStatuses = {
    ok: { code: 0 },
    eof: { code: 1, tag: 'UnexpectedEof' },
    noSuchFile: { code: 2, tag: 'NotFound' },
    permissionDenied: { code: 3, tag: 'PermissionDenied' },
    failure: { code: 4 },
    badMessage: { code: 5, tag: 'InvalidData' },
    connectionLost: { code: 7, tag: 'UnexpectedEof' },
    opUnsupported: { code: 8 },
    invalidHandle: { code: 9, tag: 'BadResource' },
    noSuchPath: { code: 10, tag: 'NotFound' },
    alreadyExists: { code: 11, tag: 'AlreadyExists' },
    writeProtect: { code: 12, tag: 'PermissionDenied' },
    lockConflict: { code: 17, tag: 'Busy' },
    dirNotEmpty: { code: 18, tag: 'DirectoryNotEmpty' },
    notDirectory: { code: 19, tag: 'BadResource' },
    invalidFilename: { code: 20, tag: 'InvalidData' },
    linkLoop: { code: 21, tag: 'BadResource' },
    cannotDelete: { code: 22, tag: 'PermissionDenied' },
    invalidParameter: { code: 23 },
    fileIsDirectory: { code: 24, tag: 'BadResource' },
    byteRangeLockConflict: { code: 25, tag: 'Busy' },
    byteRangeLockRefused: { code: 26, tag: 'PermissionDenied' },
    deletePending: { code: 27, tag: 'Busy' },
    fileCorrupt: { code: 28, tag: 'InvalidData' },
    ownerInvalid: { code: 29, tag: 'InvalidData' },
    groupInvalid: { code: 30, tag: 'InvalidData' },
} as const satisfies Record.ReadonlyRecord<string, { readonly code: number; readonly tag?: PlatformError.SystemErrorTag }>;
const sftpTags = new Map<number, PlatformError.SystemErrorTag>(Array.filterMap(Record.values(sftpStatuses), (row) => ('tag' in row ? Result.succeed([row.code, row.tag] as const) : Result.failVoid)));

// --- [ERRORS] --------------------------------------------------------------------------

class SshError extends Schema.TaggedError<SshError, { readonly brand: unique symbol }>()('SshError', {
    reason: Schema.TaggedUnion({
        Signal: { signal: Schema.String },
        Unreachable: { output: Schema.optionalKey(Schema.NonEmptyString.check(Schema.isTrimmed())) },
        Refused: { detail: Schema.String },
        Protocol: { detail: Schema.String },
        Sftp: { code: Schema.Int.check(Schema.isGreaterThanOrEqualTo(0)), detail: Schema.String },
    }),
    subject: Schema.String,
    cause: Schema.optionalKey(Schema.Defect()),
    message: Schema.String,
}) {
    // --- [CONSTANTS]

    static readonly sftpStatus = Struct.map(
        sftpStatuses,
        Struct.lambda<CodeOf>(({ code }) => code),
    );

    // --- [CONSTRUCTORS]

    static readonly of = (reason: SshError['reason'], subject: string) => (cause?: unknown) => {
        const normalized: SshError['reason'] = SshError.fields.reason.matchOrElse(
            reason,
            {
                Unreachable: ({ output }) => SshError.fields.reason.cases.Unreachable.make(output !== undefined && String.hasNonWhitespace(output) ? { output: output.trim() } : {}),
            },
            Function.identity,
        );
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
        const system = (_tag: PlatformError.SystemErrorTag) =>
            PlatformError.systemError({
                _tag,
                module,
                method,
                description: this.message,
                ...(pathOrDescriptor === undefined ? {} : { pathOrDescriptor }),
                cause: this,
            });
        return SshError.fields.reason.match(this.reason, {
            Signal: () => system('Unknown'),
            Unreachable: () => system(unreachableSystemTag(this.cause)),
            Refused: () => system('PermissionDenied'),
            Protocol: () => system('InvalidData'),
            Sftp: ({ code }) => (code === sftpStatuses.invalidParameter.code ? PlatformError.badArgument({ module, method, description: this.message, cause: this }) : system(sftpTags.get(code) ?? 'Unknown')),
        });
    }
}

// --- [OPERATIONS] ----------------------------------------------------------------------

const unreachableSystemTag = Match.type<unknown>().pipe(
    Match.withReturnType<PlatformError.SystemErrorTag>(),
    Match.when(Cause.isTimeoutError, () => 'TimedOut'),
    Match.whenFilter(Filter.compose(Filter.fromPredicate(Socket.isSocketError), Filter.reason('SocketError', 'SocketOpenError')), ({ kind }) => (kind === 'Timeout' ? 'TimedOut' : 'Unknown')),
    Match.whenFilter(Filter.compose(Filter.fromPredicate(Socket.isSocketError), Filter.reason('SocketError', 'SocketCloseError')), () => 'UnexpectedEof'),
    Match.orElse(() => 'Unknown'),
);

// --- [EXPORTS] -------------------------------------------------------------------------

export { SshError };
