import { constants } from 'node:fs';
import { type SshReader, SshWriter } from '@peculiar/ssh';
import { Array, ByteSize, DateTime, Effect, type FileSystem, Function, Option, Order, Predicate, Record, Result } from 'effect';
import { SshError } from '#/errors';
import { Mux } from '#/mux';

// --- [TYPES] ---------------------------------------------------------------------------

interface Attrs {
    readonly size?: bigint | undefined;
    readonly uid?: number | undefined;
    readonly gid?: number | undefined;
    readonly mode?: number | undefined;
    readonly atime?: Date | number | undefined;
    readonly mtime?: Date | number | undefined;
}

interface Limits {
    readonly maxPacketLength: number;
    readonly maxReadLength: number;
    readonly maxWriteLength: number;
    readonly maxOpenHandles: number;
}

// --- [CONSTANTS] -----------------------------------------------------------------------

const maxUint32 = 0xff_ff_ff_ff;

const protocol = {
    version: 3,
    defaultLimits: { maxPacketLength: 256 * 1024, maxReadLength: 32 * 1024, maxWriteLength: 32 * 1024, maxOpenHandles: 64 } satisfies Limits,
    maxFrameHardCap: 4 * 1024 * 1024,
    pipelineConcurrency: 16,
    packet: {
        init: 1,
        version: 2,
        open: 3,
        close: 4,
        read: 5,
        write: 6,
        lstat: 7,
        fstat: 8,
        setstat: 9,
        fsetstat: 10,
        opendir: 11,
        readdir: 12,
        remove: 13,
        mkdir: 14,
        rmdir: 15,
        realpath: 16,
        stat: 17,
        rename: 18,
        readlink: 19,
        symlink: 20,
        status: 101,
        handle: 102,
        data: 103,
        name: 104,
        attrs: 105,
        extended: 200,
        extendedReply: 201,
    },
    flags: { read: 0x01, write: 0x02, append: 0x04, creat: 0x08, trunc: 0x10, excl: 0x20 },
    attr: { size: 0x01, uidgid: 0x02, permissions: 0x04, acmodtime: 0x08, extended: 0x80_00_00_00 },
    ext: {
        limits: 'limits@openssh.com',
        posixRename: 'posix-rename@openssh.com',
        hardlink: 'hardlink@openssh.com',
        fsync: 'fsync@openssh.com',
        copyData: 'copy-data',
        statvfs: 'statvfs@openssh.com',
    },
} as const;

const { read, write, append, creat, trunc, excl } = protocol.flags;
const openFlagTable = {
    r: read,
    'r+': read | write,
    w: write | creat | trunc,
    wx: write | creat | trunc | excl,
    'w+': read | write | creat | trunc,
    'wx+': read | write | creat | trunc | excl,
    a: write | creat | append,
    ax: write | creat | append | excl,
    'a+': read | write | creat | append,
    'ax+': read | write | creat | append | excl,
} as const satisfies Record.ReadonlyRecord<FileSystem.OpenFlag, number>;

const fileTypes = new Map<number, FileSystem.File.Type>([
    [constants.S_IFREG, 'File'],
    [constants.S_IFDIR, 'Directory'],
    [constants.S_IFLNK, 'SymbolicLink'],
    [constants.S_IFBLK, 'BlockDevice'],
    [constants.S_IFCHR, 'CharacterDevice'],
    [constants.S_IFIFO, 'FIFO'],
    [constants.S_IFSOCK, 'Socket'],
]);

// --- [OPERATIONS] ----------------------------------------------------------------------

const readStatus = (reader: SshReader) => Result.try(() => ({ code: reader.readUint32(), detail: reader.remaining() > 0 ? reader.readString() : '' }));

const isMissingCode = (code: number) => code === SshError.sftpStatus.noSuchFile || code === SshError.sftpStatus.noSuchPath || code === SshError.sftpStatus.notDirectory;

const catchMissing = <A, R>(effect: Effect.Effect<A, SshError, R>) =>
    effect.pipe(
        Effect.asSome,
        Effect.catchReason('SshError', 'Sftp', (reason, error) => (isMissingCode(reason.code) ? Effect.succeedNone : error)),
    );

const probeSftp = <A, R>(effect: Effect.Effect<A, SshError, R>) => effect.pipe(Effect.asSome, Effect.catchReason('SshError', 'Sftp', Function.constant(Effect.succeedNone)));

const unixSecondsRange = Order.isBetween(Order.Number)({ minimum: 0, maximum: maxUint32 });

const toUnixSeconds = (value: Date | number) =>
    (Predicate.isNumber(value) ? Option.some(Math.floor(value)) : Option.map(DateTime.make(value), DateTime.toEpochSeconds)).pipe(
        Option.filter(unixSecondsRange),
        Option.map((seconds) => seconds >>> 0),
    );

const encodeAttrs = (attrs: Attrs | undefined, subject: string): Result.Result<{ readonly raw: Uint8Array }, SshError> => {
    const input = attrs ?? {};
    const hasUidGid = input.uid !== undefined || input.gid !== undefined;
    const [rawAtime, rawMtime] = [input.atime ?? input.mtime, input.mtime ?? input.atime];
    const hasTimes = rawAtime !== undefined && rawMtime !== undefined;
    const mask = (input.size === undefined ? 0 : protocol.attr.size) | (hasUidGid ? protocol.attr.uidgid : 0) | (input.mode === undefined ? 0 : protocol.attr.permissions) | (hasTimes ? protocol.attr.acmodtime : 0);
    const encodeNonEmpty = (): Result.Result<{ readonly raw: Uint8Array }, SshError> => {
        const timesResult: Result.Result<Option.Option<readonly [number, number]>, SshError> = hasTimes
            ? Option.all([toUnixSeconds(rawAtime), toUnixSeconds(rawMtime)]).pipe(Option.map(Option.some), Result.fromOption(SshError.of({ _tag: 'Sftp', code: SshError.sftpStatus.invalidParameter, detail: 'invalid timestamp' }, subject)))
            : Result.succeed(Option.none());
        return Result.map(timesResult, (times) => {
            const writer = new SshWriter();
            writer.writeUint32(mask);
            Option.toArray(Option.fromUndefinedOr(input.size)).forEach((size) => writer.writeUint64(size));
            Option.toArray(hasUidGid ? Option.some([input.uid ?? maxUint32, input.gid ?? maxUint32] as const) : Option.none()).forEach(([uid, gid]) => {
                writer.writeUint32(uid);
                writer.writeUint32(gid);
            });
            Option.toArray(Option.fromUndefinedOr(input.mode)).forEach((mode) => writer.writeUint32(mode));
            Option.toArray(times).forEach(([atime, mtime]) => {
                writer.writeUint32(atime);
                writer.writeUint32(mtime);
            });
            return { raw: writer.toUint8Array() };
        });
    };
    return mask === 0 ? Result.succeed({ raw: Uint8Array.of(0, 0, 0, 0) }) : encodeNonEmpty();
};

const readAttrs = (reader: SshReader): FileSystem.File.Info => {
    const mask = reader.readUint32();
    const size = (mask & protocol.attr.size) === 0 ? 0n : reader.readUint64();
    const [uid, gid] = (mask & protocol.attr.uidgid) === 0 ? ([Option.none<number>(), Option.none<number>()] as const) : ([Option.some(reader.readUint32()), Option.some(reader.readUint32())] as const);
    const mode = (mask & protocol.attr.permissions) === 0 ? 0 : reader.readUint32();
    const [atime, mtime] = (mask & protocol.attr.acmodtime) === 0 ? ([Option.none<Date>(), Option.none<Date>()] as const) : ([DateTime.fromEpochSeconds(reader.readUint32()).pipe(DateTime.toDateUtc, Option.some), DateTime.fromEpochSeconds(reader.readUint32()).pipe(DateTime.toDateUtc, Option.some)] as const);
    const extendedCount = (mask & protocol.attr.extended) === 0 ? 0 : reader.readUint32();
    globalThis.Array.from({ length: extendedCount }).forEach(() => {
        Mux.readLengthBytes(reader);
        Mux.readLengthBytes(reader);
    });
    return {
        type: fileTypes.get(mode & constants.S_IFMT) ?? 'Unknown',
        mtime,
        atime,
        birthtime: Option.none(),
        dev: 0n,
        ino: Option.none(),
        mode,
        nlink: Option.none(),
        uid,
        gid,
        rdev: Option.none(),
        size: ByteSize.bytes(size),
        blksize: Option.none(),
        blocks: Option.none(),
    };
};

const readHandle = (reader: SshReader) => Result.try(() => Mux.readLengthBytes(reader));

const readAttrsResult = (reader: SshReader) => Result.try(() => readAttrs(reader));

const readFirstName = (reader: SshReader): Result.Result<string, unknown> =>
    Result.flatMap(
        Result.try(() => reader.readUint32()),
        (count) => (count < 1 ? Result.fail('empty name reply') : Result.try(() => reader.readString())),
    );

const readDirBatch = (reader: SshReader) =>
    Result.try(() => {
        const totalCount = reader.readUint32();
        return totalCount === 0 ? Option.none() : Option.some(Array.makeBy(totalCount, () => ({ name: reader.readString(), longname: reader.readString(), info: readAttrs(reader) })).filter(({ name }) => name !== '.' && name !== '..'));
    });

const requireExhausted = <A>(reader: SshReader, label: string) =>
    Result.filterOrFail<A, unknown>(
        () => reader.remaining() === 0,
        () => `trailing ${label} bytes ${reader.remaining()}`,
    );

const readStatVfs = (reader: SshReader) =>
    Result.try(() => ({
        bsize: reader.readUint64(),
        frsize: reader.readUint64(),
        blocks: reader.readUint64(),
        bfree: reader.readUint64(),
        bavail: reader.readUint64(),
        files: reader.readUint64(),
        ffree: reader.readUint64(),
        favail: reader.readUint64(),
        fsid: reader.readUint64(),
        flag: reader.readUint64(),
        namemax: reader.readUint64(),
    })).pipe(requireExhausted(reader, 'statvfs'));

const clampLimit = (value: bigint, fallback: number, min: number, max: number) => (value <= 0n ? fallback : Number(Order.clamp(Order.BigInt)(value, { minimum: BigInt(min), maximum: BigInt(max) })));

const readLimits = (reader: SshReader): Result.Result<Limits, unknown> =>
    Result.try(() => {
        const maxPacketLength = clampLimit(reader.readUint64(), protocol.defaultLimits.maxPacketLength, 32 * 1024, protocol.maxFrameHardCap);
        const maxPayload = Order.clamp(Order.Number)(maxPacketLength - 1024, { minimum: 1024, maximum: 256 * 1024 });
        return {
            maxPacketLength,
            maxReadLength: clampLimit(reader.readUint64(), Math.min(protocol.defaultLimits.maxReadLength, maxPayload), 1024, maxPayload),
            maxWriteLength: clampLimit(reader.readUint64(), Math.min(protocol.defaultLimits.maxWriteLength, maxPayload), 1024, maxPayload),
            maxOpenHandles: clampLimit(reader.readUint64(), protocol.defaultLimits.maxOpenHandles, 1, 1024),
        } satisfies Limits;
    }).pipe(requireExhausted(reader, 'limits'));

const parseVersionFrame = (frame: Uint8Array, subject: string, makeReader: (bytes: Uint8Array) => SshReader) =>
    Result.gen(function* () {
        yield* frame[0] === protocol.packet.version ? Result.void : Result.fail(`expected version packet, got ${frame[0]}`);
        const reader = makeReader(frame.subarray(1));
        const version = yield* Result.try(() => reader.readUint32());
        yield* version === protocol.version ? Result.void : Result.fail(`unsupported sftp version ${version}`);
        return yield* Result.try(() => Record.fromEntries(Array.unfold(reader, (r) => (r.remaining() > 0 ? Option.some([[r.readString(), r.readString()] as const, r] as const) : Option.none()))));
    }).pipe(Result.mapError(SshError.of({ _tag: 'Protocol', detail: 'malformed sftp version' }, subject)));

const gateLimit = (maxOpenHandles: number, cap: number) => Order.clamp(Order.Number)(cap, { minimum: 1, maximum: Math.max(1, maxOpenHandles - 2) });

const effectiveMode = (mode: number, fallback: number) => (mode === 0 ? fallback : mode & 0o777);

// --- [COMPOSITION] ---------------------------------------------------------------------

const SftpWire = {
    maxUint32,
    protocol,
    openFlagTable,
    readStatus,
    isMissingCode,
    catchMissing,
    probeSftp,
    encodeAttrs,
    readHandle,
    readAttrs: readAttrsResult,
    readFirstName,
    readDirBatch,
    readStatVfs,
    readLimits,
    parseVersionFrame,
    gateLimit,
    effectiveMode,
} as const;

// --- [EXPORTS] -------------------------------------------------------------------------

export { SftpWire };
