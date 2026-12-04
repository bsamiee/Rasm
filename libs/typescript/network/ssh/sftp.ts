import { SshReader, SshWriter } from '@peculiar/ssh';
import { Array, ByteSize, Bytes, Cause, DateTime, Deferred, Duration, Effect, Exit, FileSystem, Option, Path, PlatformError, Ref, Result, Scope, Semaphore, Sink, Stream, String } from 'effect';
import { SecureRandom } from 'effect/crypto';
import { SshError } from '#/error';
import { Mux } from '#/mux';

// --- [TYPES] ---------------------------------------------------------------------------

type SftpOpenOptions = Readonly<{
    timeout?: Duration.Input | undefined;
}>;
type SftpLimits = Readonly<{
    maxPacketLength: number;
    maxReadLength: number;
    maxWriteLength: number;
    maxOpenHandles: number;
}>;
type SftpAttrsInput = Readonly<{
    size?: bigint | undefined;
    uid?: number | undefined;
    gid?: number | undefined;
    mode?: number | undefined;
    atime?: Date | number | undefined;
    mtime?: Date | number | undefined;
}>;
type SftpDirectoryEntry = Readonly<{
    name: string;
    longname: string;
    info: FileSystem.File.Info;
}>;
type SftpStatVfs = Readonly<{
    bsize: bigint;
    frsize: bigint;
    blocks: bigint;
    bfree: bigint;
    bavail: bigint;
    files: bigint;
    ffree: bigint;
    favail: bigint;
    fsid: bigint;
    flag: bigint;
    namemax: bigint;
}>;
type SftpTransferOptions = Readonly<{
    followSymlinks?: boolean | undefined;
    concurrency?: number | undefined;
}>;
type SftpFileHandle = Readonly<{
    read: (offset: bigint, length: number) => Effect.Effect<Option.Option<Uint8Array>, SshError>;
    write: (offset: bigint, data: Uint8Array) => Effect.Effect<void, SshError>;
    stat: Effect.Effect<FileSystem.File.Info, SshError>;
    setStat: (attrs: SftpAttrsInput) => Effect.Effect<void, SshError>;
    sync: Effect.Effect<void, SshError>;
}>;
type SftpSession = Readonly<{
    extensions: Readonly<Record<string, string>>;
    limits: SftpLimits;
    stat: (remotePath: string) => Effect.Effect<FileSystem.File.Info, SshError>;
    lstat: (remotePath: string) => Effect.Effect<FileSystem.File.Info, SshError>;
    setStat: (remotePath: string, attrs: SftpAttrsInput) => Effect.Effect<void, SshError>;
    realPath: (remotePath: string) => Effect.Effect<string, SshError>;
    readLink: (remotePath: string) => Effect.Effect<string, SshError>;
    open: (remotePath: string, flags?: number, attrs?: SftpAttrsInput) => Effect.Effect<SftpFileHandle, SshError, Scope.Scope>;
    readFile: (remotePath: string) => Effect.Effect<Uint8Array, SshError>;
    writeFile: (remotePath: string, data: Uint8Array, options?: { readonly flags?: number | undefined; readonly mode?: number | undefined }) => Effect.Effect<void, SshError>;
    readStream: (remotePath: string, options?: { readonly offset?: bigint | undefined; readonly bytesToRead?: bigint | undefined; readonly chunkSize?: number | undefined }) => Stream.Stream<Uint8Array, SshError>;
    writeSink: (remotePath: string, options?: { readonly flags?: number | undefined; readonly mode?: number | undefined }) => Sink.Sink<void, Uint8Array, never, SshError>;
    readDirectory: (remotePath: string) => Effect.Effect<readonly SftpDirectoryEntry[], SshError>;
    makeDirectory: (remotePath: string, options?: { readonly recursive?: boolean | undefined; readonly mode?: number | undefined }) => Effect.Effect<void, SshError>;
    remove: (remotePath: string, options?: { readonly recursive?: boolean | undefined; readonly force?: boolean | undefined }) => Effect.Effect<void, SshError>;
    rename: (oldPath: string, newPath: string) => Effect.Effect<void, SshError>;
    symlink: (target: string, linkPath: string) => Effect.Effect<void, SshError>;
    hardlink: (oldPath: string, newPath: string) => Effect.Effect<void, SshError>;
    copyRemote: (fromPath: string, toPath: string) => Effect.Effect<void, SshError>;
    statvfs: (remotePath: string) => Effect.Effect<SftpStatVfs, SshError>;
    upload: (localPath: string, remotePath: string, options?: SftpTransferOptions) => Effect.Effect<void, SshError | PlatformError.PlatformError, FileSystem.FileSystem | Path.Path>;
    download: (remotePath: string, localPath: string, options?: SftpTransferOptions) => Effect.Effect<void, SshError | PlatformError.PlatformError, FileSystem.FileSystem | Path.Path>;
    toFileSystem: () => FileSystem.FileSystem;
}>;
interface SftpPacket {
    readonly type: number;
    readonly payload: Uint8Array;
}

// --- [CONSTANTS] -----------------------------------------------------------------------

const maxUint32 = 0xff_ff_ff_ff;
const sftp = {
    version: 3,
    defaultLimits: { maxPacketLength: 256 * 1024, maxReadLength: 32 * 1024, maxWriteLength: 32 * 1024, maxOpenHandles: 64 } satisfies SftpLimits,
    maxFrameHardCap: 4 * 1024 * 1024,
    maxReadFileBytes: 2 * 1024 * 1024 * 1024,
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
    flags: {
        read: 0x01,
        write: 0x02,
        append: 0x04,
        creat: 0x08,
        trunc: 0x10,
        excl: 0x20,
    },
    attr: {
        size: 0x01,
        uidgid: 0x02,
        permissions: 0x04,
        acmodtime: 0x08,
        extended: 0x80_00_00_00,
    },
    status: {
        ok: 0,
        eof: 1,
        noSuchFile: 2,
        permissionDenied: 3,
        failure: 4,
        badMessage: 5,
        opUnsupported: 8,
        alreadyExists: 11,
        dirNotEmpty: 18,
        notDirectory: 19,
        fileIsDirectory: 24,
    },
    ext: {
        limits: 'limits@openssh.com',
        posixRename: 'posix-rename@openssh.com',
        hardlink: 'hardlink@openssh.com',
        fsync: 'fsync@openssh.com',
        copyData: 'copy-data',
        statvfs: 'statvfs@openssh.com',
    },
} as const;
const openFlagTable: Readonly<Record<FileSystem.OpenFlag, number>> = {
    r: sftp.flags.read,
    'r+': sftp.flags.read | sftp.flags.write,
    w: sftp.flags.write | sftp.flags.creat | sftp.flags.trunc,
    wx: sftp.flags.write | sftp.flags.creat | sftp.flags.trunc | sftp.flags.excl,
    'w+': sftp.flags.read | sftp.flags.write | sftp.flags.creat | sftp.flags.trunc,
    'wx+': sftp.flags.read | sftp.flags.write | sftp.flags.creat | sftp.flags.trunc | sftp.flags.excl,
    a: sftp.flags.write | sftp.flags.creat | sftp.flags.append,
    ax: sftp.flags.write | sftp.flags.creat | sftp.flags.append | sftp.flags.excl,
    'a+': sftp.flags.read | sftp.flags.write | sftp.flags.creat | sftp.flags.append,
    'ax+': sftp.flags.read | sftp.flags.write | sftp.flags.creat | sftp.flags.append | sftp.flags.excl,
};
const fileTypeMask = 0o17_0000;
const fileTypes: Readonly<Record<number, FileSystem.File.Type>> = {
    0o10_0000: 'File',
    0o04_0000: 'Directory',
    0o12_0000: 'SymbolicLink',
    0o06_0000: 'BlockDevice',
    0o02_0000: 'CharacterDevice',
    0o01_0000: 'FIFO',
    0o14_0000: 'Socket',
};

// --- [OPERATIONS] ----------------------------------------------------------------------

// --- [WIRE]

const readLengthBytes = (reader: SshReader) => reader.readBytes(reader.readUint32());
const writeLengthBytes = (writer: SshWriter, bytes: Uint8Array) => {
    writer.writeUint32(bytes.length);
    writer.writeBytes(bytes);
};
const buildPacket = (type: number, writeBody: (writer: SshWriter) => void): Uint8Array => {
    const writer = new SshWriter();
    writer.writeUint32(0);
    writer.writeUint8(type);
    writeBody(writer);
    const end = writer.getOffset();
    writer.seek(0);
    writer.writeUint32(end - 4);
    writer.seek(end);
    return writer.toUint8Array();
};
const toUnixSeconds = (value: Date | number) => {
    const seconds = typeof value === 'number' ? Math.floor(value) : Math.floor(value.getTime() / 1000);
    if (!Number.isFinite(seconds) || seconds < 0 || seconds > maxUint32) {
        return Option.none<number>();
    }
    return Option.some(seconds >>> 0);
};
const writeAttrs = (writer: SshWriter, attrs?: SftpAttrsInput) => {
    const hasSize = attrs?.size !== undefined;
    const hasUidGid = attrs?.uid !== undefined || attrs?.gid !== undefined;
    const hasMode = attrs?.mode !== undefined;
    const hasTime = attrs?.atime !== undefined || attrs?.mtime !== undefined;
    const mask = (hasSize ? sftp.attr.size : 0) | (hasUidGid ? sftp.attr.uidgid : 0) | (hasMode ? sftp.attr.permissions : 0) | (hasTime ? sftp.attr.acmodtime : 0);
    writer.writeUint32(mask);
    if (attrs === undefined) {
        return;
    }
    if (attrs.size !== undefined) {
        writer.writeUint64(attrs.size);
    }
    if (hasUidGid) {
        writer.writeUint32(attrs.uid ?? maxUint32);
        writer.writeUint32(attrs.gid ?? maxUint32);
    }
    if (attrs.mode !== undefined) {
        writer.writeUint32(attrs.mode);
    }
    if (hasTime) {
        writer.writeUint32(Option.getOrElse(toUnixSeconds(attrs.atime ?? attrs.mtime ?? 0), () => 0));
        writer.writeUint32(Option.getOrElse(toUnixSeconds(attrs.mtime ?? attrs.atime ?? 0), () => 0));
    }
};
const fromUnixSeconds = (seconds: number) => DateTime.makeUnsafe(seconds * 1000).pipe(DateTime.toDateUtc, Option.some);
const readAttrs = (reader: SshReader): FileSystem.File.Info => {
    const mask = reader.readUint32();
    const size = (mask & sftp.attr.size) === 0 ? 0n : reader.readUint64();
    const uid = (mask & sftp.attr.uidgid) === 0 ? Option.none<number>() : Option.some(reader.readUint32());
    const gid = (mask & sftp.attr.uidgid) === 0 ? Option.none<number>() : Option.some(reader.readUint32());
    const mode = (mask & sftp.attr.permissions) === 0 ? 0 : reader.readUint32();
    const atime = (mask & sftp.attr.acmodtime) === 0 ? Option.none<Date>() : fromUnixSeconds(reader.readUint32());
    const mtime = (mask & sftp.attr.acmodtime) === 0 ? Option.none<Date>() : fromUnixSeconds(reader.readUint32());
    if ((mask & sftp.attr.extended) !== 0) {
        const count = reader.readUint32();
        for (let index = 0; index < count; index += 1) {
            readLengthBytes(reader);
            readLengthBytes(reader);
        }
    }
    const type: FileSystem.File.Type = fileTypes[mode & fileTypeMask] ?? 'Unknown';
    return {
        type,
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
const clampLimit = (value: bigint, fallback: number, min: number, max: number) => {
    if (value <= 0n) {
        return fallback;
    }
    const num = value > BigInt(max) ? max : Number(value);
    return Math.max(min, Math.min(max, num));
};
const parseStatus = (payload: Uint8Array, subject: string) =>
    Result.try({
        try: () => {
            const reader = new SshReader(payload);
            const code = reader.readUint32();
            const detail = reader.remaining() > 0 ? reader.readString() : '';
            return { code, detail };
        },
        catch: SshError.of({ _tag: 'Protocol', detail: 'malformed sftp status' }, subject),
    });
const parseVersionPacket = (packet: SftpPacket, subject: string) =>
    Result.try({
        try: () => {
            if (packet.type !== sftp.packet.version) {
                throw new Error(`expected version packet, got ${packet.type}`);
            }
            const reader = new SshReader(packet.payload);
            const version = reader.readUint32();
            if (version !== sftp.version) {
                throw new Error(`unsupported sftp version ${version}`);
            }
            const entries: [string, string][] = [];
            while (reader.remaining() > 0) {
                entries.push([reader.readString(), reader.readString()]);
            }
            return { version, extensionMap: new Map(entries), extensions: Object.fromEntries(entries) };
        },
        catch: SshError.of({ _tag: 'Protocol', detail: 'malformed sftp version' }, subject),
    });
const joinPosix = (base: string, segment: string) => {
    if (base === '' || base === '.') {
        return segment;
    }
    return base.endsWith('/') ? `${base}${segment}` : `${base}/${segment}`;
};
const dirnamePosix = (remotePath: string) => {
    const trimmed = remotePath.replace(/\/+$/u, '');
    if (trimmed === '') {
        return remotePath.startsWith('/') ? '/' : '.';
    }
    const slash = trimmed.lastIndexOf('/');
    if (slash === -1) {
        return '.';
    }
    return slash === 0 ? '/' : trimmed.slice(0, slash);
};
const basenamePosix = (remotePath: string) => {
    const trimmed = remotePath.replace(/\/+$/u, '');
    const slash = trimmed.lastIndexOf('/');
    return slash === -1 ? trimmed : trimmed.slice(slash + 1);
};
const isSftpCode = (error: SshError, code: number) => error.reason._tag === 'Sftp' && error.reason.code === code;
const acquireScoped = Effect.fnUntraced(function* <A, E, R>(effect: Effect.Effect<A, E, R | Scope.Scope>) {
    const scope = yield* Scope.fork(yield* Effect.scope);
    return yield* Scope.provide(effect, scope).pipe(Effect.onError((cause) => Scope.close(scope, Exit.failCause(cause))));
});
const randomToken = Effect.flatMap(Effect.serviceOption(SecureRandom.SecureRandom), Option.match({ onNone: () => Effect.sync(() => SecureRandom.uuidV7Unsafe()), onSome: (random) => random.uuidV7() }));

// --- [SESSION]

const openSession = Effect.fn('Sftp.open')(function* (control: string, subject: string, options?: SftpOpenOptions): Effect.fn.Return<SftpSession, SshError, Scope.Scope> {
    const timeout = options?.timeout ?? Duration.infinity;
    const withHandshakeTimeout = <A, E, R>(effect: Effect.Effect<A, E, R>) => effect.pipe(Effect.timeout(timeout), Effect.catchTag('TimeoutError', SshError.of({ _tag: 'Unreachable' }, subject)));
    const channel = yield* Mux.subsystem(control, subject, 'sftp', { timeout });
    yield* Stream.runDrain(channel.stderr).pipe(Effect.ignore, Effect.forkScoped);
    const pull = yield* Stream.toPull(channel.stdout);
    const pending = new Map<number, Deferred.Deferred<SftpPacket, SshError>>();
    const writeLock = yield* Semaphore.make(1);
    const state: { nextId: number; closed: Option.Option<SshError>; buffer: Uint8Array } = { nextId: 1, closed: Option.none(), buffer: new Uint8Array() };
    const gatherBytes = Effect.fnUntraced(function* (need: number) {
        const chunks: Uint8Array[] = state.buffer.length === 0 ? [] : [state.buffer];
        let total = state.buffer.length;
        while (total < need) {
            const incoming = yield* pull.pipe(Effect.mapError((error) => (Cause.isDone(error) ? SshError.of({ _tag: 'Unreachable', output: 'sftp stream closed' }, subject)() : error)));
            for (const chunk of incoming) {
                chunks.push(chunk);
                total += chunk.length;
            }
        }
        const merged = chunks.length === 1 && chunks[0] !== undefined ? chunks[0] : Bytes.concat(chunks);
        state.buffer = merged;
        return merged;
    });
    const readPacket = Effect.fnUntraced(function* () {
        const header = yield* gatherBytes(4);
        const length = new SshReader(header).readUint32();
        if (length < 1 || length > sftp.maxFrameHardCap) {
            return yield* SshError.of({ _tag: 'Protocol', detail: `sftp frame length ${length}` }, subject)();
        }
        const full = yield* gatherBytes(4 + length);
        const type = full[4] ?? 0;
        const payload = full.subarray(5, 4 + length);
        state.buffer = 4 + length === full.length ? new Uint8Array() : full.subarray(4 + length);
        return { type, payload } satisfies SftpPacket;
    });
    const failAll = Effect.fnUntraced(function* (error: SshError) {
        if (Option.isNone(state.closed)) {
            state.closed = Option.some(error);
        }
        const waiters = [...pending.values()];
        pending.clear();
        yield* Effect.forEach(waiters, (deferred) => Deferred.fail(deferred, error), { discard: true });
    });
    const sessionClosedError = () => SshError.of({ _tag: 'Unreachable', output: 'sftp session closed' }, subject)();
    const sendPacket = (packet: Uint8Array) => writeLock.withPermits(1)(channel.write(packet).pipe(Effect.onError(() => failAll(sessionClosedError()))));
    yield* withHandshakeTimeout(
        sendPacket(
            buildPacket(sftp.packet.init, (writer) => {
                writer.writeUint32(sftp.version);
            }),
        ),
    );
    const initReply = yield* withHandshakeTimeout(readPacket());
    const { extensionMap, extensions } = yield* Effect.fromResult(parseVersionPacket(initReply, subject));
    const dropPending = (id: number) =>
        Effect.sync(() => {
            pending.delete(id);
        });
    const dispatchOnce = Effect.gen(function* () {
        const packet = yield* readPacket();
        yield* Effect.when(SshError.of({ _tag: 'Protocol', detail: `sftp packet ${packet.type} missing id` }, subject)(), Effect.succeed(packet.payload.length < 4));
        const id = new SshReader(packet.payload).readUint32();
        const waiter = pending.get(id);
        if (waiter !== undefined) {
            pending.delete(id);
            yield* Deferred.succeed(waiter, { type: packet.type, payload: packet.payload.subarray(4) });
        }
    });
    yield* Effect.addFinalizer(() => failAll(sessionClosedError()));
    yield* Effect.forever(dispatchOnce).pipe(Effect.catch(failAll), Effect.ensuring(failAll(sessionClosedError())), Effect.forkScoped);
    const allocateId = () => {
        if (pending.size >= maxUint32) {
            return Option.none<number>();
        }
        let id = state.nextId;
        while (pending.has(id)) {
            id = (id + 1) >>> 0;
            if (id === 0) {
                id = 1;
            }
        }
        const next = (id + 1) >>> 0;
        state.nextId = next === 0 ? 1 : next;
        return Option.some(id);
    };
    const rpc = Effect.fnUntraced(function* (type: number, writeArgs: (writer: SshWriter) => void) {
        if (Option.isSome(state.closed)) {
            return yield* state.closed.value;
        }
        const allocated = allocateId();
        if (Option.isNone(allocated)) {
            return yield* SshError.of({ _tag: 'Protocol', detail: 'sftp request id space exhausted' }, subject)();
        }
        const id = allocated.value;
        const deferred = Deferred.makeUnsafe<SftpPacket, SshError>();
        pending.set(id, deferred);
        const packet = buildPacket(type, (writer) => {
            writer.writeUint32(id);
            writeArgs(writer);
        });
        yield* sendPacket(packet).pipe(
            Effect.onError((cause) => {
                pending.delete(id);
                return Deferred.failCause(deferred, cause);
            }),
        );
        return yield* Deferred.await(deferred).pipe(Effect.onInterrupt(() => dropPending(id)));
    });
    const expectStatusOk = Effect.fnUntraced(function* (packet: SftpPacket) {
        yield* Effect.when(SshError.of({ _tag: 'Protocol', detail: `expected status, got ${packet.type}` }, subject)(), Effect.succeed(packet.type !== sftp.packet.status));
        const { code, detail } = yield* Effect.fromResult(parseStatus(packet.payload, subject));
        yield* Effect.when(SshError.of({ _tag: 'Sftp', code, detail }, subject)(), Effect.succeed(code !== sftp.status.ok));
    });
    const expectOrFailStatus = Effect.fnUntraced(function* (packet: SftpPacket, expected: number) {
        if (packet.type === expected) {
            return packet.payload;
        }
        if (packet.type === sftp.packet.status) {
            const { code, detail } = yield* Effect.fromResult(parseStatus(packet.payload, subject));
            return yield* SshError.of({ _tag: 'Sftp', code, detail }, subject)();
        }
        return yield* SshError.of({ _tag: 'Protocol', detail: `expected ${expected}, got ${packet.type}` }, subject)();
    });
    const queryLimits = Effect.gen(function* () {
        if (extensionMap.get(sftp.ext.limits) !== '1') {
            return sftp.defaultLimits;
        }
        const reply = yield* rpc(sftp.packet.extended, (writer) => {
            writer.writeString(sftp.ext.limits);
        });
        const payload = yield* expectOrFailStatus(reply, sftp.packet.extendedReply);
        return yield* Effect.fromResult(
            Result.try({
                try: () => {
                    const reader = new SshReader(payload);
                    const maxPacketLength = clampLimit(reader.readUint64(), sftp.defaultLimits.maxPacketLength, 32 * 1024, sftp.maxFrameHardCap);
                    const maxPayload = Math.max(1024, Math.min(256 * 1024, maxPacketLength - 1024));
                    const maxReadLength = clampLimit(reader.readUint64(), Math.min(sftp.defaultLimits.maxReadLength, maxPayload), 1024, maxPayload);
                    const maxWriteLength = clampLimit(reader.readUint64(), Math.min(sftp.defaultLimits.maxWriteLength, maxPayload), 1024, maxPayload);
                    const maxOpenHandles = clampLimit(reader.readUint64(), sftp.defaultLimits.maxOpenHandles, 1, 1024);
                    return { maxPacketLength, maxReadLength, maxWriteLength, maxOpenHandles } satisfies SftpLimits;
                },
                catch: SshError.of({ _tag: 'Protocol', detail: 'malformed limits reply' }, subject),
            }),
        );
    });
    const limits = yield* withHandshakeTimeout(queryLimits).pipe(Effect.orElseSucceed(() => sftp.defaultLimits));
    const decodeAttrsPacket = (packet: SftpPacket) => Effect.flatMap(expectOrFailStatus(packet, sftp.packet.attrs), (payload) => Effect.fromResult(Result.try({ try: () => readAttrs(new SshReader(payload)), catch: SshError.of({ _tag: 'Protocol', detail: 'malformed attrs' }, subject) })));
    const decodeHandlePacket = (packet: SftpPacket) => Effect.flatMap(expectOrFailStatus(packet, sftp.packet.handle), (payload) => Effect.fromResult(Result.try({ try: () => readLengthBytes(new SshReader(payload)), catch: SshError.of({ _tag: 'Protocol', detail: 'malformed handle' }, subject) })));
    const decodeSingleName = (packet: SftpPacket) =>
        Effect.flatMap(expectOrFailStatus(packet, sftp.packet.name), (payload) =>
            Effect.fromResult(
                Result.try({
                    try: () => {
                        const reader = new SshReader(payload);
                        const count = reader.readUint32();
                        if (count < 1) {
                            throw new Error('empty name reply');
                        }
                        return reader.readString();
                    },
                    catch: SshError.of({ _tag: 'Protocol', detail: 'malformed name reply' }, subject),
                }),
            ),
        );
    const closeHandle = (handle: Uint8Array) =>
        Effect.flatMap(
            rpc(sftp.packet.close, (writer) => {
                writeLengthBytes(writer, handle);
            }),
            expectStatusOk,
        );
    const stat = (remotePath: string) =>
        Effect.flatMap(
            rpc(sftp.packet.stat, (writer) => {
                writer.writeString(remotePath);
            }),
            decodeAttrsPacket,
        );
    const lstat = (remotePath: string) =>
        Effect.flatMap(
            rpc(sftp.packet.lstat, (writer) => {
                writer.writeString(remotePath);
            }),
            decodeAttrsPacket,
        );
    const refineExistsFailure =
        (remotePath: string) =>
        <A>(self: Effect.Effect<A, SshError>) =>
            Effect.catchIf(
                self,
                (error) => isSftpCode(error, sftp.status.failure),
                (error) => Effect.flatMap(Effect.option(lstat(remotePath)), (existing) => (Option.isSome(existing) ? SshError.of({ _tag: 'Sftp', code: sftp.status.alreadyExists, detail: `already exists: ${remotePath}` }, subject)() : error)),
            );
    const setStat = (remotePath: string, attrs: SftpAttrsInput) =>
        Effect.flatMap(
            rpc(sftp.packet.setstat, (writer) => {
                writer.writeString(remotePath);
                writeAttrs(writer, attrs);
            }),
            expectStatusOk,
        );
    const realPath = (remotePath: string) =>
        Effect.flatMap(
            rpc(sftp.packet.realpath, (writer) => {
                writer.writeString(remotePath);
            }),
            decodeSingleName,
        );
    const readLink = (remotePath: string) =>
        Effect.flatMap(
            rpc(sftp.packet.readlink, (writer) => {
                writer.writeString(remotePath);
            }),
            decodeSingleName,
        );
    const readHandleChunk = Effect.fnUntraced(function* (handle: Uint8Array, offset: bigint, length: number) {
        if (offset < 0n || !Number.isInteger(length) || length < 0) {
            return yield* SshError.of({ _tag: 'Protocol', detail: `invalid read offset/length (${offset}, ${length})` }, subject)();
        }
        if (length === 0) {
            return Option.none<Uint8Array>();
        }
        const reply = yield* rpc(sftp.packet.read, (writer) => {
            writeLengthBytes(writer, handle);
            writer.writeUint64(offset);
            writer.writeUint32(Math.min(length, limits.maxReadLength));
        });
        if (reply.type === sftp.packet.status) {
            const { code, detail } = yield* Effect.fromResult(parseStatus(reply.payload, subject));
            if (code === sftp.status.eof) {
                return Option.none<Uint8Array>();
            }
            return yield* SshError.of({ _tag: 'Sftp', code, detail }, subject)();
        }
        const payload = yield* expectOrFailStatus(reply, sftp.packet.data);
        const bytes = yield* Effect.fromResult(Result.try({ try: () => readLengthBytes(new SshReader(payload)), catch: SshError.of({ _tag: 'Protocol', detail: 'malformed data reply' }, subject) }));
        return bytes.length === 0 ? Option.none<Uint8Array>() : Option.some(bytes);
    });
    const writeHandleChunk = Effect.fnUntraced(function* (handle: Uint8Array, offset: bigint, data: Uint8Array) {
        yield* Effect.when(SshError.of({ _tag: 'Protocol', detail: `invalid write offset ${offset}` }, subject)(), Effect.succeed(offset < 0n));
        let written = 0;
        while (written < data.length) {
            const slice = data.subarray(written, Math.min(data.length, written + limits.maxWriteLength));
            const chunkOffset = offset + BigInt(written);
            const reply = yield* rpc(sftp.packet.write, (writer) => {
                writeLengthBytes(writer, handle);
                writer.writeUint64(chunkOffset);
                writeLengthBytes(writer, slice);
            });
            yield* expectStatusOk(reply);
            written += slice.length;
        }
    });
    const openRaw = (remotePath: string, flags: number, attrs?: SftpAttrsInput) =>
        Effect.acquireRelease(
            Effect.flatMap(
                rpc(sftp.packet.open, (writer) => {
                    writer.writeString(remotePath);
                    writer.writeUint32(flags);
                    writeAttrs(writer, attrs);
                }),
                decodeHandlePacket,
            ).pipe((flags & sftp.flags.excl) === 0 ? (effect) => effect : refineExistsFailure(remotePath)),
            (handle) => Effect.ignore(closeHandle(handle)),
        );
    const open = (remotePath: string, flags: number = sftp.flags.read, attrs?: SftpAttrsInput) =>
        Effect.map(openRaw(remotePath, flags, attrs), (handle): SftpFileHandle => ({
            read: (offset, length) => readHandleChunk(handle, offset, length),
            write: (offset, data) => writeHandleChunk(handle, offset, data),
            stat: Effect.flatMap(
                rpc(sftp.packet.fstat, (writer) => {
                    writeLengthBytes(writer, handle);
                }),
                decodeAttrsPacket,
            ),
            setStat: (nextAttrs) =>
                Effect.flatMap(
                    rpc(sftp.packet.fsetstat, (writer) => {
                        writeLengthBytes(writer, handle);
                        writeAttrs(writer, nextAttrs);
                    }),
                    expectStatusOk,
                ),
            sync:
                extensionMap.get(sftp.ext.fsync) === '1'
                    ? Effect.flatMap(
                          rpc(sftp.packet.extended, (writer) => {
                              writer.writeString(sftp.ext.fsync);
                              writeLengthBytes(writer, handle);
                          }),
                          expectStatusOk,
                      )
                    : SshError.of({ _tag: 'Sftp', code: sftp.status.opUnsupported, detail: `${sftp.ext.fsync} unsupported` }, subject)(),
        }));
    const readSequential = Effect.fnUntraced(function* (handle: SftpFileHandle, start: bigint) {
        const chunks: Uint8Array[] = [];
        let offset = start;
        for (;;) {
            const chunk = yield* handle.read(offset, limits.maxReadLength);
            if (Option.isNone(chunk)) {
                break;
            }
            chunks.push(chunk.value);
            offset += BigInt(chunk.value.length);
        }
        return chunks;
    });
    const readFile = Effect.fnUntraced(function* (remotePath: string) {
        const handle = yield* open(remotePath, sftp.flags.read);
        const info = yield* handle.stat;
        const size = ByteSize.toBigInt(info.size);
        if (size > BigInt(sftp.maxReadFileBytes)) {
            return yield* SshError.of({ _tag: 'Protocol', detail: `file size ${size} exceeds readFile limit` }, subject)();
        }
        if (size === 0n) {
            return Bytes.concat(yield* readSequential(handle, 0n));
        }
        const chunkSize = limits.maxReadLength;
        const total = Number(size);
        const offsets = Array.makeBy(Math.ceil(total / chunkSize), (index) => ({
            offset: BigInt(index) * BigInt(chunkSize),
            length: Math.min(chunkSize, total - index * chunkSize),
        }));
        const results = yield* Effect.forEach(offsets, ({ offset, length }) => handle.read(offset, length), { concurrency: sftp.pipelineConcurrency });
        const parts: Uint8Array[] = [];
        for (const [index, part] of results.entries()) {
            const expected = offsets[index];
            if (Option.isNone(part) || expected === undefined || part.value.length < expected.length) {
                const tail = yield* readSequential(handle, expected?.offset ?? BigInt(index) * BigInt(chunkSize));
                return Bytes.concat([...parts, ...tail]);
            }
            parts.push(part.value);
        }
        const tail = yield* readSequential(handle, size);
        return tail.length === 0 ? Bytes.concat(parts) : Bytes.concat([...parts, ...tail]);
    }, Effect.scoped);
    const writeFile = Effect.fnUntraced(function* (remotePath: string, data: Uint8Array, writeOptions?: { readonly flags?: number | undefined; readonly mode?: number | undefined }) {
        const flags = writeOptions?.flags ?? sftp.flags.write | sftp.flags.creat | sftp.flags.trunc;
        const attrs = writeOptions?.mode === undefined ? undefined : { mode: writeOptions.mode };
        const handle = yield* open(remotePath, flags, attrs);
        if (data.length === 0) {
            return;
        }
        const isAppend = (flags & sftp.flags.append) !== 0;
        const baseOffset = isAppend ? ByteSize.toBigInt((yield* handle.stat).size) : 0n;
        const chunkSize = limits.maxWriteLength;
        const slices = Array.makeBy(Math.ceil(data.length / chunkSize), (index) => {
            const start = index * chunkSize;
            return { offset: baseOffset + BigInt(start), chunk: data.subarray(start, Math.min(data.length, start + chunkSize)) };
        });
        yield* Effect.forEach(slices, ({ offset, chunk }) => handle.write(offset, chunk), { concurrency: isAppend ? 1 : sftp.pipelineConcurrency, discard: true });
    }, Effect.scoped);
    const readStream = (remotePath: string, readOptions?: { readonly offset?: bigint | undefined; readonly bytesToRead?: bigint | undefined; readonly chunkSize?: number | undefined }) =>
        Stream.unwrap(
            Effect.gen(function* () {
                const startOffset = readOptions?.offset ?? 0n;
                const remaining = readOptions?.bytesToRead;
                const requestedChunk = readOptions?.chunkSize ?? limits.maxReadLength;
                if (startOffset < 0n || (remaining !== undefined && remaining < 0n) || !Number.isInteger(requestedChunk) || requestedChunk <= 0) {
                    return yield* SshError.of({ _tag: 'Protocol', detail: 'invalid readStream bounds' }, subject)();
                }
                const handle = yield* open(remotePath, sftp.flags.read);
                const chunkSize = Math.min(requestedChunk, limits.maxReadLength);
                return Stream.unfold(
                    { offset: startOffset, left: remaining },
                    Effect.fnUntraced(function* ({ offset, left }): Effect.fn.Return<readonly [Uint8Array, { readonly offset: bigint; readonly left: bigint | undefined }] | undefined, SshError> {
                        if (left !== undefined && left <= 0n) {
                            return Option.getOrUndefined(Option.none());
                        }
                        const requestLen = left === undefined ? chunkSize : Number(left < BigInt(chunkSize) ? left : BigInt(chunkSize));
                        const data = yield* handle.read(offset, requestLen);
                        return Option.isNone(data) ? Option.getOrUndefined(Option.none()) : ([data.value, { offset: offset + BigInt(data.value.length), left: left === undefined ? undefined : left - BigInt(data.value.length) }] as const);
                    }),
                );
            }),
        );
    const writeSink = (remotePath: string, writeOptions?: { readonly flags?: number | undefined; readonly mode?: number | undefined }) =>
        Sink.unwrap(
            Effect.gen(function* () {
                const flags = writeOptions?.flags ?? sftp.flags.write | sftp.flags.creat | sftp.flags.trunc;
                const attrs = writeOptions?.mode === undefined ? undefined : { mode: writeOptions.mode };
                const handle = yield* open(remotePath, flags, attrs);
                const initialOffset = (flags & sftp.flags.append) === 0 ? 0n : ByteSize.toBigInt((yield* handle.stat).size);
                const cursor = yield* Ref.make(initialOffset);
                const writeNext = Effect.fnUntraced(function* (chunk: Uint8Array) {
                    const offset = yield* Ref.get(cursor);
                    yield* handle.write(offset, chunk);
                    yield* Ref.set(cursor, offset + BigInt(chunk.length));
                });
                return Sink.forEach<Uint8Array, void, SshError, never>(writeNext);
            }),
        );
    const openDirRaw = (remotePath: string) =>
        Effect.acquireRelease(
            Effect.flatMap(
                rpc(sftp.packet.opendir, (writer) => {
                    writer.writeString(remotePath);
                }),
                decodeHandlePacket,
            ),
            (opened) => Effect.ignore(closeHandle(opened)),
        );
    const readDirectory = Effect.fnUntraced(function* (remotePath: string) {
        const handle = yield* openDirRaw(remotePath);
        const entries: SftpDirectoryEntry[] = [];
        for (;;) {
            const reply = yield* rpc(sftp.packet.readdir, (writer) => {
                writeLengthBytes(writer, handle);
            });
            if (reply.type === sftp.packet.status) {
                const { code, detail } = yield* Effect.fromResult(parseStatus(reply.payload, subject));
                if (code === sftp.status.eof) {
                    break;
                }
                return yield* SshError.of({ _tag: 'Sftp', code, detail }, subject)();
            }
            const payload = yield* expectOrFailStatus(reply, sftp.packet.name);
            const { count, batch } = yield* Effect.fromResult(
                Result.try({
                    try: () => {
                        const reader = new SshReader(payload);
                        const totalCount = reader.readUint32();
                        const parsed: SftpDirectoryEntry[] = [];
                        for (let index = 0; index < totalCount; index += 1) {
                            const name = reader.readString();
                            const longname = reader.readString();
                            const info = readAttrs(reader);
                            if (name !== '.' && name !== '..') {
                                parsed.push({ name, longname, info });
                            }
                        }
                        return { count: totalCount, batch: parsed };
                    },
                    catch: SshError.of({ _tag: 'Protocol', detail: 'malformed readdir reply' }, subject),
                }),
            );
            if (count === 0) {
                break;
            }
            entries.push(...batch);
        }
        return entries;
    }, Effect.scoped);
    const makeSingleDirectory = (remotePath: string, mode?: number) =>
        Effect.flatMap(
            rpc(sftp.packet.mkdir, (writer) => {
                writer.writeString(remotePath);
                writeAttrs(writer, mode === undefined ? undefined : { mode });
            }),
            expectStatusOk,
        ).pipe(refineExistsFailure(remotePath));
    const recoverExistingDir = (remotePath: string, error: SshError) => Effect.flatMap(Effect.option(stat(remotePath)), (after) => (Option.isSome(after) && after.value.type === 'Directory' ? Effect.void : error));
    const makeDirectory = (remotePath: string, dirOptions?: { readonly recursive?: boolean | undefined; readonly mode?: number | undefined }): Effect.Effect<void, SshError> => {
        if (dirOptions?.recursive !== true) {
            return makeSingleDirectory(remotePath, dirOptions?.mode);
        }
        return Effect.gen(function* () {
            const existing = yield* Effect.option(stat(remotePath));
            if (Option.isSome(existing)) {
                yield* Effect.when(SshError.of({ _tag: 'Sftp', code: sftp.status.alreadyExists, detail: `already exists: ${remotePath}` }, subject)(), Effect.succeed(existing.value.type !== 'Directory'));
                return;
            }
            const parent = dirnamePosix(remotePath);
            if (parent !== remotePath && parent !== '.') {
                yield* makeDirectory(parent, dirOptions);
            }
            yield* makeSingleDirectory(remotePath, dirOptions.mode).pipe(
                Effect.catchIf(
                    (error) => error.reason._tag === 'Sftp',
                    (error) => recoverExistingDir(remotePath, error),
                ),
            );
        });
    };
    const removeFile = (remotePath: string) =>
        Effect.flatMap(
            rpc(sftp.packet.remove, (writer) => {
                writer.writeString(remotePath);
            }),
            expectStatusOk,
        );
    const removeDir = (remotePath: string) =>
        Effect.flatMap(
            rpc(sftp.packet.rmdir, (writer) => {
                writer.writeString(remotePath);
            }),
            expectStatusOk,
        );
    const refineNonEmptyDir = (remotePath: string, error: SshError) =>
        Effect.flatMap(Effect.option(readDirectory(remotePath)), (entries) => (Option.isSome(entries) && entries.value.length > 0 ? SshError.of({ _tag: 'Sftp', code: sftp.status.dirNotEmpty, detail: `directory not empty: ${remotePath}` }, subject)() : error));
    const ignoreMissing =
        (force: boolean) =>
        <A>(self: Effect.Effect<A, SshError>) =>
            Effect.catchIf(
                self,
                (error) => force && isSftpCode(error, sftp.status.noSuchFile),
                () => Effect.void,
            );
    const removeWithGate = (remotePath: string, removeOptions: { readonly recursive?: boolean | undefined; readonly force?: boolean | undefined } | undefined, gate: Semaphore.Semaphore): Effect.Effect<void, SshError> =>
        Effect.gen(function* () {
            const force = removeOptions?.force === true;
            const infoResult = yield* Effect.result(lstat(remotePath));
            if (Result.isFailure(infoResult)) {
                yield* Effect.when(infoResult.failure, Effect.succeed(!(force && isSftpCode(infoResult.failure, sftp.status.noSuchFile))));
                return;
            }
            if (infoResult.success.type !== 'Directory') {
                yield* removeFile(remotePath).pipe(ignoreMissing(force));
                return;
            }
            if (removeOptions?.recursive === true) {
                const children = yield* gate
                    .withPermits(1)(readDirectory(remotePath))
                    .pipe(
                        Effect.catchIf(
                            (error) => force && isSftpCode(error, sftp.status.noSuchFile),
                            () => Effect.succeed<readonly SftpDirectoryEntry[]>([]),
                        ),
                    );
                yield* Effect.forEach(children, ({ name }) => removeWithGate(joinPosix(remotePath, name), removeOptions, gate), { concurrency: 'unbounded', discard: true });
            }
            yield* removeDir(remotePath).pipe(
                ignoreMissing(force),
                Effect.catchIf(
                    (error) => removeOptions?.recursive !== true && isSftpCode(error, sftp.status.failure),
                    (error) => refineNonEmptyDir(remotePath, error),
                ),
            );
        });
    const remove = (remotePath: string, removeOptions?: { readonly recursive?: boolean | undefined; readonly force?: boolean | undefined }) => Effect.flatMap(Semaphore.make(Math.min(8, Math.max(1, limits.maxOpenHandles - 2))), (gate) => removeWithGate(remotePath, removeOptions, gate));
    const rename = (oldPath: string, newPath: string) =>
        extensionMap.get(sftp.ext.posixRename) === '1'
            ? Effect.flatMap(
                  rpc(sftp.packet.extended, (writer) => {
                      writer.writeString(sftp.ext.posixRename);
                      writer.writeString(oldPath);
                      writer.writeString(newPath);
                  }),
                  expectStatusOk,
              )
            : Effect.flatMap(
                  rpc(sftp.packet.rename, (writer) => {
                      writer.writeString(oldPath);
                      writer.writeString(newPath);
                  }),
                  expectStatusOk,
              );
    const symlink = (target: string, linkPath: string) =>
        Effect.flatMap(
            rpc(sftp.packet.symlink, (writer) => {
                writer.writeString(target);
                writer.writeString(linkPath);
            }),
            expectStatusOk,
        ).pipe(refineExistsFailure(linkPath));
    const hardlink = (oldPath: string, newPath: string) =>
        extensionMap.get(sftp.ext.hardlink) === '1'
            ? Effect.flatMap(
                  rpc(sftp.packet.extended, (writer) => {
                      writer.writeString(sftp.ext.hardlink);
                      writer.writeString(oldPath);
                      writer.writeString(newPath);
                  }),
                  expectStatusOk,
              ).pipe(refineExistsFailure(newPath))
            : SshError.of({ _tag: 'Sftp', code: sftp.status.opUnsupported, detail: `${sftp.ext.hardlink} unsupported` }, subject)();
    const copyRemote = Effect.fnUntraced(function* (fromPath: string, toPath: string) {
        const info = yield* stat(fromPath);
        yield* Effect.when(SshError.of({ _tag: 'Sftp', code: info.type === 'Directory' ? sftp.status.fileIsDirectory : sftp.status.opUnsupported, detail: `cannot copy ${info.type}: ${fromPath}` }, subject)(), Effect.succeed(info.type !== 'File'));
        const [canonicalFrom, canonicalTo] = yield* Effect.all([realPath(fromPath), Effect.option(realPath(toPath))], { concurrency: 'unbounded' });
        if (Option.isSome(canonicalTo) && canonicalTo.value === canonicalFrom) {
            return;
        }
        const mode = info.mode === 0 ? undefined : info.mode & 0o777;
        if (extensionMap.get(sftp.ext.copyData) === '1') {
            const [srcHandle, dstHandle] = yield* Effect.all([openRaw(fromPath, sftp.flags.read), openRaw(toPath, sftp.flags.write | sftp.flags.creat | sftp.flags.trunc, mode === undefined ? undefined : { mode })]);
            const reply = yield* rpc(sftp.packet.extended, (writer) => {
                writer.writeString(sftp.ext.copyData);
                writeLengthBytes(writer, srcHandle);
                writer.writeUint64(0n);
                writer.writeUint64(0n);
                writeLengthBytes(writer, dstHandle);
                writer.writeUint64(0n);
            });
            yield* expectStatusOk(reply);
            return;
        }
        yield* Stream.run(readStream(fromPath), writeSink(toPath, { mode }));
    }, Effect.scoped);
    const statvfs = (remotePath: string) =>
        extensionMap.get(sftp.ext.statvfs) === '2'
            ? Effect.flatMap(
                  rpc(sftp.packet.extended, (writer) => {
                      writer.writeString(sftp.ext.statvfs);
                      writer.writeString(remotePath);
                  }),
                  (reply) =>
                      Effect.flatMap(expectOrFailStatus(reply, sftp.packet.extendedReply), (payload) =>
                          Effect.fromResult(
                              Result.try({
                                  try: () => {
                                      const reader = new SshReader(payload);
                                      return {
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
                                      } satisfies SftpStatVfs;
                                  },
                                  catch: SshError.of({ _tag: 'Protocol', detail: 'malformed statvfs reply' }, subject),
                              }),
                          ),
                      ),
              )
            : SshError.of({ _tag: 'Sftp', code: sftp.status.opUnsupported, detail: `${sftp.ext.statvfs} unsupported` }, subject)();
    const uploadNode = (localFs: FileSystem.FileSystem, localPathMod: Path.Path, localPath: string, remotePath: string, followSymlinks: boolean, gate: Semaphore.Semaphore, ancestors: ReadonlySet<string>): Effect.Effect<void, SshError | PlatformError.PlatformError> =>
        Effect.gen(function* () {
            const info = yield* followSymlinks ? localFs.stat(localPath) : localFs.lstat(localPath);
            if (info.type === 'SymbolicLink') {
                const target = yield* localFs.readLink(localPath);
                yield* Effect.ignore(removeFile(remotePath));
                yield* symlink(target, remotePath);
                return;
            }
            if (info.type === 'Directory') {
                const identity = `${info.dev}:${Option.getOrElse(info.ino, () => 0n)}`;
                yield* Effect.when(SshError.of({ _tag: 'Protocol', detail: `symlink cycle at ${localPath}` }, subject)(), Effect.succeed(followSymlinks && Option.isSome(info.ino) && ancestors.has(identity)));
                const nextAncestors = Option.isSome(info.ino) ? new Set([...ancestors, identity]) : ancestors;
                const finalMode = info.mode === 0 ? 0o755 : info.mode & 0o777;
                yield* makeDirectory(remotePath, { recursive: true, mode: finalMode | 0o700 });
                const entries = yield* localFs.readDirectory(localPath);
                yield* Effect.forEach(entries, (entry) => uploadNode(localFs, localPathMod, localPathMod.join(localPath, entry), joinPosix(remotePath, entry), followSymlinks, gate, nextAncestors), { concurrency: 'unbounded', discard: true });
                if ((finalMode & 0o700) !== 0o700) {
                    yield* setStat(remotePath, { mode: finalMode });
                }
                return;
            }
            yield* Effect.when(SshError.of({ _tag: 'Sftp', code: sftp.status.opUnsupported, detail: `cannot upload ${info.type}: ${localPath}` }, subject)(), Effect.succeed(info.type !== 'File'));
            const mode = info.mode === 0 ? 0o644 : info.mode & 0o777;
            yield* gate.withPermits(1)(Stream.run(localFs.stream(localPath), writeSink(remotePath, { mode })));
        });
    const upload = Effect.fn('Sftp.upload')(function* (localPath: string, remotePath: string, transferOptions?: SftpTransferOptions) {
        const [localFs, localPathMod] = yield* Effect.all([FileSystem.FileSystem, Path.Path]);
        const followSymlinks = transferOptions?.followSymlinks ?? true;
        const limit = Math.min(Math.max(1, transferOptions?.concurrency ?? 4), Math.max(1, limits.maxOpenHandles - 2));
        const gate = yield* Semaphore.make(limit);
        yield* uploadNode(localFs, localPathMod, localPathMod.resolve(localPath), remotePath, followSymlinks, gate, new Set());
    });
    const downloadNode = (localFs: FileSystem.FileSystem, localPathMod: Path.Path, remotePath: string, localPath: string, followSymlinks: boolean, gate: Semaphore.Semaphore, ancestors: ReadonlySet<string>): Effect.Effect<void, SshError | PlatformError.PlatformError> =>
        Effect.gen(function* () {
            const info = yield* followSymlinks ? stat(remotePath) : lstat(remotePath);
            if (info.type === 'SymbolicLink') {
                const target = yield* readLink(remotePath);
                yield* Effect.ignore(localFs.remove(localPath, { force: true }));
                yield* localFs.symlink(target, localPath);
                return;
            }
            if (info.type === 'Directory') {
                let nextAncestors = ancestors;
                if (followSymlinks) {
                    const canonical = yield* realPath(remotePath);
                    yield* Effect.when(SshError.of({ _tag: 'Protocol', detail: `symlink cycle at ${remotePath}` }, subject)(), Effect.succeed(ancestors.has(canonical)));
                    nextAncestors = new Set([...ancestors, canonical]);
                }
                const finalMode = info.mode === 0 ? 0o755 : info.mode & 0o777;
                yield* localFs.makeDirectory(localPath, { recursive: true, mode: finalMode | 0o700 });
                const entries = yield* gate.withPermits(1)(readDirectory(remotePath));
                yield* Effect.forEach(entries, ({ name }) => downloadNode(localFs, localPathMod, joinPosix(remotePath, name), localPathMod.join(localPath, name), followSymlinks, gate, nextAncestors), { concurrency: 'unbounded', discard: true });
                if ((finalMode & 0o700) !== 0o700) {
                    yield* localFs.chmod(localPath, finalMode);
                }
                return;
            }
            yield* Effect.when(SshError.of({ _tag: 'Sftp', code: sftp.status.opUnsupported, detail: `cannot download ${info.type}: ${remotePath}` }, subject)(), Effect.succeed(info.type !== 'File'));
            const mode = info.mode === 0 ? 0o644 : info.mode & 0o777;
            yield* gate.withPermits(1)(Stream.run(readStream(remotePath), localFs.sink(localPath, { mode })));
        });
    const download = Effect.fn('Sftp.download')(function* (remotePath: string, localPath: string, transferOptions?: SftpTransferOptions) {
        const [localFs, localPathMod] = yield* Effect.all([FileSystem.FileSystem, Path.Path]);
        const followSymlinks = transferOptions?.followSymlinks ?? true;
        const limit = Math.min(Math.max(1, transferOptions?.concurrency ?? 4), Math.max(1, limits.maxOpenHandles - 2));
        const gate = yield* Semaphore.make(limit);
        yield* downloadNode(localFs, localPathMod, remotePath, localPathMod.resolve(localPath), followSymlinks, gate, new Set());
    });
    const probeAccess = Effect.fnUntraced(function* (remotePath: string, accessOptions?: { readonly ok?: boolean | undefined; readonly readable?: boolean | undefined; readonly writable?: boolean | undefined }) {
        const info = yield* stat(remotePath);
        const wantRead = accessOptions?.readable === true;
        const wantWrite = accessOptions?.writable === true;
        if (!wantRead && !wantWrite) {
            return;
        }
        if (info.type === 'Directory') {
            if (wantRead) {
                yield* Effect.scoped(openDirRaw(remotePath));
            }
            yield* Effect.when(SshError.of({ _tag: 'Sftp', code: sftp.status.permissionDenied, detail: `directory not writable: ${remotePath}` }, subject)(), Effect.succeed(wantWrite && info.mode !== 0 && (info.mode & 0o222) === 0));
            return;
        }
        const flags = (wantRead ? sftp.flags.read : 0) | (wantWrite ? sftp.flags.write : 0);
        yield* Effect.scoped(openRaw(remotePath, flags));
    });
    const session: SftpSession = {
        extensions,
        limits,
        stat,
        lstat,
        setStat,
        realPath,
        readLink,
        open,
        readFile,
        writeFile,
        readStream,
        writeSink,
        readDirectory,
        makeDirectory,
        remove,
        rename,
        symlink,
        hardlink,
        copyRemote,
        statvfs,
        upload,
        download,
        toFileSystem: () => buildFileSystem(session, probeAccess),
    };
    return session;
}, acquireScoped);

// --- [FILESYSTEM]

const mapFsError = (method: string, path?: string) => Effect.mapError((error: SshError) => error.toPlatformError('FileSystem', method, path));
const parseTruncateSize = (length: number | undefined): Effect.Effect<bigint, PlatformError.PlatformError> => {
    if (length === undefined) {
        return Effect.succeed(0n);
    }
    return Number.isInteger(length) && length >= 0 ? Effect.succeed(BigInt(length)) : PlatformError.badArgument({ module: 'FileSystem', method: 'truncate', description: `invalid truncate length: ${length}` });
};
const buildFileHandle = Effect.fnUntraced(function* (session: SftpSession, remotePath: string, flag: FileSystem.OpenFlag, mode: number | undefined): Effect.fn.Return<FileSystem.File, PlatformError.PlatformError, Scope.Scope> {
    const flags = openFlagTable[flag];
    const isAppend = (flags & sftp.flags.append) !== 0;
    const handle = yield* session.open(remotePath, flags, mode === undefined ? undefined : { mode }).pipe(mapFsError('open', remotePath));
    const cursor = yield* Ref.make(0n);
    const readAt = Effect.fnUntraced(function* (buffer: Uint8Array, readOptions?: FileSystem.File.ReadOptions) {
        if (readOptions?.position !== undefined && readOptions.position < 0n) {
            return yield* PlatformError.badArgument({ module: 'FileSystem', method: 'read', description: `negative position: ${readOptions.position}` });
        }
        const pos = readOptions?.position ?? (yield* Ref.get(cursor));
        if (buffer.length === 0) {
            return 0;
        }
        const data = yield* handle.read(pos, buffer.length).pipe(mapFsError('read', remotePath));
        if (Option.isNone(data)) {
            return 0;
        }
        const count = Math.min(buffer.length, data.value.length);
        buffer.set(data.value.subarray(0, count));
        if (readOptions?.position === undefined) {
            yield* Ref.set(cursor, pos + BigInt(count));
        }
        return count;
    });
    const readAlloc = Effect.fnUntraced(function* (size: number, readOptions?: FileSystem.File.ReadOptions) {
        if (!Number.isInteger(size) || size < 0) {
            return yield* PlatformError.badArgument({ module: 'FileSystem', method: 'readAlloc', description: `invalid size: ${size}` });
        }
        if (readOptions?.position !== undefined && readOptions.position < 0n) {
            return yield* PlatformError.badArgument({ module: 'FileSystem', method: 'readAlloc', description: `negative position: ${readOptions.position}` });
        }
        if (size === 0) {
            return Option.none<Uint8Array>();
        }
        const pos = readOptions?.position ?? (yield* Ref.get(cursor));
        const data = yield* handle.read(pos, size).pipe(mapFsError('readAlloc', remotePath));
        if (Option.isSome(data) && readOptions?.position === undefined) {
            yield* Ref.set(cursor, pos + BigInt(data.value.length));
        }
        return data;
    });
    const writeWithMethod = Effect.fnUntraced(function* (buffer: Uint8Array, method: 'write' | 'writeAll') {
        if (buffer.length === 0) {
            return 0;
        }
        const pos = isAppend ? ByteSize.toBigInt((yield* handle.stat.pipe(mapFsError(method, remotePath))).size) : yield* Ref.get(cursor);
        yield* handle.write(pos, buffer).pipe(mapFsError(method, remotePath));
        if (!isAppend) {
            yield* Ref.set(cursor, pos + BigInt(buffer.length));
        }
        return buffer.length;
    });
    const seek = Effect.fnUntraced(function* (offset: bigint, from: FileSystem.SeekMode) {
        const base = from === 'start' ? 0n : yield* Ref.get(cursor);
        const target = base + offset;
        if (target < 0n) {
            return yield* PlatformError.badArgument({ module: 'FileSystem', method: 'seek', description: `seek before start: ${target}` });
        }
        yield* Ref.set(cursor, target);
        return target;
    });
    const truncate = Effect.fnUntraced(function* (length?: number) {
        const size = yield* parseTruncateSize(length);
        yield* handle.setStat({ size }).pipe(mapFsError('truncate', remotePath));
        if (!isAppend) {
            yield* Ref.update(cursor, (pos) => (pos > size ? size : pos));
        }
    });
    return {
        [FileSystem.FileTypeId]: FileSystem.FileTypeId,
        stat: handle.stat.pipe(mapFsError('stat', remotePath)),
        seek,
        sync: handle.sync.pipe(mapFsError('sync', remotePath)),
        read: readAt,
        readAlloc,
        truncate,
        write: (buffer) => writeWithMethod(buffer, 'write'),
        writeAll: (buffer) => Effect.asVoid(writeWithMethod(buffer, 'writeAll')),
    };
});
const applyTimestamps = (session: SftpSession, target: string, info: FileSystem.File.Info) => {
    if (Option.isNone(info.mtime)) {
        return Effect.void;
    }
    const mtime = info.mtime.value;
    return session.setStat(target, { atime: Option.getOrElse(info.atime, () => mtime), mtime }).pipe(mapFsError('copy', target));
};
const copyRemoteTree = (session: SftpSession, fromPath: string, toPath: string, overwrite: boolean, preserveTimestamps: boolean, gate: Semaphore.Semaphore): Effect.Effect<void, PlatformError.PlatformError> =>
    Effect.gen(function* () {
        const info = yield* session.lstat(fromPath).pipe(mapFsError('copy', fromPath));
        const existingDest = yield* Effect.option(session.lstat(toPath));
        if (info.type === 'SymbolicLink') {
            yield* Effect.when(PlatformError.systemError({ _tag: 'AlreadyExists', module: 'FileSystem', method: 'copy', pathOrDescriptor: toPath }), Effect.succeed(!overwrite && Option.isSome(existingDest)));
            const target = yield* session.readLink(fromPath).pipe(mapFsError('copy', fromPath));
            if (overwrite && Option.isSome(existingDest)) {
                yield* Effect.ignore(session.remove(toPath, { force: true }));
            }
            yield* session.symlink(target, toPath).pipe(mapFsError('copy', toPath));
            return;
        }
        if (info.type === 'Directory') {
            const finalMode = info.mode === 0 ? 0o755 : info.mode & 0o777;
            yield* session.makeDirectory(toPath, { recursive: true, mode: finalMode | 0o700 }).pipe(mapFsError('copy', toPath));
            const entries = yield* gate.withPermits(1)(session.readDirectory(fromPath)).pipe(mapFsError('copy', fromPath));
            yield* Effect.forEach(entries, ({ name }) => copyRemoteTree(session, joinPosix(fromPath, name), joinPosix(toPath, name), overwrite, preserveTimestamps, gate), { concurrency: 'unbounded', discard: true });
            if ((finalMode & 0o700) !== 0o700) {
                yield* session.setStat(toPath, { mode: finalMode }).pipe(mapFsError('copy', toPath));
            }
            if (preserveTimestamps) {
                yield* applyTimestamps(session, toPath, info);
            }
            return;
        }
        yield* Effect.when(PlatformError.badArgument({ module: 'FileSystem', method: 'copy', description: `cannot copy ${info.type}: ${fromPath}` }), Effect.succeed(info.type !== 'File'));
        yield* Effect.when(PlatformError.systemError({ _tag: 'AlreadyExists', module: 'FileSystem', method: 'copy', pathOrDescriptor: toPath }), Effect.succeed(!overwrite && Option.isSome(existingDest)));
        if (overwrite && Option.isSome(existingDest) && existingDest.value.type === 'SymbolicLink') {
            yield* session.remove(toPath, { force: true }).pipe(mapFsError('copy', toPath));
        }
        yield* gate.withPermits(1)(session.copyRemote(fromPath, toPath)).pipe(mapFsError('copy', fromPath));
        if (preserveTimestamps) {
            yield* applyTimestamps(session, toPath, info);
        }
    });
const copyRemoteChecked = Effect.fnUntraced(function* (session: SftpSession, fromPath: string, toPath: string, overwrite: boolean, preserveTimestamps: boolean) {
    const info = yield* session.lstat(fromPath).pipe(mapFsError('copy', fromPath));
    if (info.type === 'Directory') {
        const source = yield* session.realPath(fromPath).pipe(mapFsError('copy', fromPath));
        const destCanonical = yield* Effect.option(session.realPath(toPath));
        const target = Option.isSome(destCanonical) ? destCanonical.value : yield* Effect.map(Effect.option(session.realPath(dirnamePosix(toPath))), (parent) => (Option.isSome(parent) ? joinPosix(parent.value, basenamePosix(toPath)) : toPath));
        const prefix = source === '/' ? '/' : `${source}/`;
        yield* Effect.when(PlatformError.badArgument({ module: 'FileSystem', method: 'copy', description: `cannot copy directory into itself: ${fromPath} -> ${toPath}` }), Effect.succeed(target === source || target.startsWith(prefix)));
    }
    const gate = yield* Semaphore.make(Math.min(4, Math.max(1, session.limits.maxOpenHandles - 2)));
    yield* copyRemoteTree(session, fromPath, toPath, overwrite, preserveTimestamps, gate);
});
const listRecursive = (session: SftpSession, root: string, prefix: string): Effect.Effect<string[], PlatformError.PlatformError> =>
    Effect.gen(function* () {
        const entries = yield* session.readDirectory(root).pipe(mapFsError('readDirectory', root));
        const collected: string[] = [];
        for (const entry of entries) {
            const rel = String.isNonEmpty(prefix) ? `${prefix}/${entry.name}` : entry.name;
            collected.push(rel);
            const isDir = entry.info.type === 'Directory' || (entry.info.type === 'Unknown' && Option.isSome(Option.filter(yield* Effect.option(session.lstat(joinPosix(root, entry.name))), ({ type }) => type === 'Directory')));
            if (isDir) {
                const nested = yield* listRecursive(session, joinPosix(root, entry.name), rel);
                collected.push(...nested);
            }
        }
        return collected;
    });
const buildFileSystem = (session: SftpSession, probeAccess: (remotePath: string, options?: { readonly ok?: boolean | undefined; readonly readable?: boolean | undefined; readonly writable?: boolean | undefined }) => Effect.Effect<void, SshError>): FileSystem.FileSystem => {
    const makeTempDirectory = Effect.fnUntraced(function* (options?: { readonly directory?: string | undefined; readonly prefix?: string | undefined }) {
        const base = options?.directory ?? '/tmp';
        const prefix = options?.prefix ?? 'sftp-';
        const target = joinPosix(base, `${prefix}${yield* randomToken}`);
        yield* session.makeDirectory(target, { mode: 0o700 }).pipe(mapFsError('makeTempDirectory', target));
        return target;
    });
    const makeTempFile = Effect.fnUntraced(function* (options?: { readonly directory?: string | undefined; readonly prefix?: string | undefined; readonly suffix?: string | undefined }) {
        const base = options?.directory ?? '/tmp';
        const prefix = options?.prefix ?? 'sftp-';
        const suffix = options?.suffix ?? '';
        const target = joinPosix(base, `${prefix}${yield* randomToken}${suffix}`);
        yield* Effect.scoped(session.open(target, sftp.flags.write | sftp.flags.creat | sftp.flags.excl, { mode: 0o600 })).pipe(mapFsError('makeTempFile', target));
        return target;
    });
    const truncatePath = Effect.fnUntraced(function* (remotePath: string, length?: number) {
        const size = yield* parseTruncateSize(length);
        yield* session.setStat(remotePath, { size }).pipe(mapFsError('truncate', remotePath));
    });
    const setTimes = Effect.fnUntraced(function* (remotePath: string, atime: Date | number, mtime: Date | number) {
        yield* Effect.when(PlatformError.badArgument({ module: 'FileSystem', method: 'utimes', description: 'invalid timestamp' }), Effect.succeed(Option.isNone(toUnixSeconds(atime)) || Option.isNone(toUnixSeconds(mtime))));
        yield* session.setStat(remotePath, { atime, mtime }).pipe(mapFsError('utimes', remotePath));
    });
    return FileSystem.make({
        access: (remotePath, options) => probeAccess(remotePath, options).pipe(mapFsError('access', remotePath)),
        copy: (fromPath, toPath, options) => copyRemoteChecked(session, fromPath, toPath, options?.overwrite ?? false, options?.preserveTimestamps ?? false),
        copyFile: (fromPath, toPath) => session.copyRemote(fromPath, toPath).pipe(mapFsError('copyFile', fromPath)),
        chmod: (remotePath, mode) => session.setStat(remotePath, { mode }).pipe(mapFsError('chmod', remotePath)),
        chown: (remotePath, uid, gid) => session.setStat(remotePath, { uid, gid }).pipe(mapFsError('chown', remotePath)),
        link: (fromPath, toPath) => session.hardlink(fromPath, toPath).pipe(mapFsError('link', fromPath)),
        lstat: (remotePath) => session.lstat(remotePath).pipe(mapFsError('lstat', remotePath)),
        makeDirectory: (remotePath, options) => session.makeDirectory(remotePath, options).pipe(mapFsError('makeDirectory', remotePath)),
        makeTempDirectory,
        makeTempDirectoryScoped: (options) => Effect.acquireRelease(makeTempDirectory(options), (dir) => Effect.ignore(session.remove(dir, { recursive: true, force: true }))),
        makeTempFile,
        makeTempFileScoped: (options) => Effect.acquireRelease(makeTempFile(options), (file) => Effect.ignore(session.remove(file, { force: true }))),
        open: (remotePath, options) => (options?.noFollow === true ? PlatformError.badArgument({ module: 'FileSystem', method: 'open', description: 'SFTP does not support noFollow' }) : buildFileHandle(session, remotePath, options?.flag ?? 'r', options?.mode)),
        readDirectory: (remotePath, options) => (options?.recursive === true ? listRecursive(session, remotePath, '') : Effect.map(session.readDirectory(remotePath).pipe(mapFsError('readDirectory', remotePath)), (entries) => entries.map(({ name }) => name))),
        readDirectoryEntries: (remotePath) => Effect.map(session.readDirectory(remotePath).pipe(mapFsError('readDirectoryEntries', remotePath)), (entries) => entries.map(({ name, info }) => ({ name, type: info.type }))),
        readFile: (remotePath) => session.readFile(remotePath).pipe(mapFsError('readFile', remotePath)),
        readLink: (remotePath) =>
            session
                .readLink(remotePath)
                .pipe(Effect.mapError((error) => (isSftpCode(error, sftp.status.badMessage) ? PlatformError.systemError({ _tag: 'Unknown', module: 'FileSystem', method: 'readLink', pathOrDescriptor: remotePath, description: error.message, cause: error }) : error.toPlatformError('FileSystem', 'readLink', remotePath)))),
        realPath: (remotePath) => session.realPath(remotePath).pipe(mapFsError('realPath', remotePath)),
        remove: (remotePath, options) => session.remove(remotePath, options).pipe(mapFsError('remove', remotePath)),
        rename: (oldPath, newPath) => session.rename(oldPath, newPath).pipe(mapFsError('rename', oldPath)),
        stat: (remotePath) => session.stat(remotePath).pipe(mapFsError('stat', remotePath)),
        symlink: (fromPath, toPath) => session.symlink(fromPath, toPath).pipe(mapFsError('symlink', fromPath)),
        truncate: truncatePath,
        utimes: setTimes,
        watch: () => Stream.fail(PlatformError.badArgument({ module: 'FileSystem', method: 'watch', description: 'SFTP does not support file watching' })),
        writeFile: (remotePath, data, options) => session.writeFile(remotePath, data, { flags: options?.flag === undefined ? undefined : openFlagTable[options.flag], mode: options?.mode }).pipe(mapFsError('writeFile', remotePath)),
    });
};

// --- [COMPOSITION] ---------------------------------------------------------------------

const Sftp = {
    flags: sftp.flags,
    open: openSession,
};

// --- [EXPORTS] -------------------------------------------------------------------------

export { Sftp };
