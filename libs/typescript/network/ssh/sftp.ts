import { constants } from 'node:fs';
import { basename, dirname, isAbsolute, join, relative } from 'node:path/posix';
import { SshReader, SshWriter } from '@peculiar/ssh';
import { Array, ByteSize, Bytes, DateTime, Deferred, Duration, Effect, FileSystem, HashSet, Option, Path, PlatformError, Ref, Result, type Scope, Semaphore, Sink, Stream, String } from 'effect';
import { SecureRandom } from 'effect/crypto';
import { SshError } from '#/error';
import { Mux } from '#/mux';

// --- [TYPES] ---------------------------------------------------------------------------

type SftpAttrsInput = Readonly<{
    size?: bigint | undefined;
    uid?: number | undefined;
    gid?: number | undefined;
    mode?: number | undefined;
    atime?: Date | number | undefined;
    mtime?: Date | number | undefined;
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
    limits: Readonly<{ maxPacketLength: number; maxReadLength: number; maxWriteLength: number; maxOpenHandles: number }>;
    stat: (remotePath: string) => Effect.Effect<FileSystem.File.Info, SshError>;
    lstat: (remotePath: string) => Effect.Effect<FileSystem.File.Info, SshError>;
    setStat: (remotePath: string, attrs: SftpAttrsInput) => Effect.Effect<void, SshError>;
    realPath: (remotePath: string) => Effect.Effect<string, SshError>;
    readLink: (remotePath: string) => Effect.Effect<string, SshError>;
    open: (remotePath: string, flag?: FileSystem.OpenFlag, attrs?: SftpAttrsInput) => Effect.Effect<SftpFileHandle, SshError, Scope.Scope>;
    readFile: (remotePath: string) => Effect.Effect<Uint8Array, SshError>;
    writeFile: (remotePath: string, data: Uint8Array, options?: { readonly flag?: FileSystem.OpenFlag | undefined; readonly mode?: number | undefined }) => Effect.Effect<void, SshError>;
    readStream: (remotePath: string, options?: { readonly offset?: bigint | undefined; readonly bytesToRead?: bigint | undefined; readonly chunkSize?: number | undefined }) => Stream.Stream<Uint8Array, SshError>;
    writeSink: (remotePath: string, options?: { readonly flag?: FileSystem.OpenFlag | undefined; readonly mode?: number | undefined }) => Sink.Sink<void, Uint8Array, never, SshError>;
    readDirectory: (remotePath: string) => Effect.Effect<readonly Readonly<{ name: string; longname: string; info: FileSystem.File.Info }>[], SshError>;
    makeDirectory: (remotePath: string, options?: { readonly recursive?: boolean | undefined; readonly mode?: number | undefined }) => Effect.Effect<void, SshError>;
    remove: (remotePath: string, options?: { readonly recursive?: boolean | undefined; readonly force?: boolean | undefined }) => Effect.Effect<void, SshError>;
    rename: (oldPath: string, newPath: string) => Effect.Effect<void, SshError>;
    symlink: (target: string, linkPath: string) => Effect.Effect<void, SshError>;
    hardlink: (oldPath: string, newPath: string) => Effect.Effect<void, SshError>;
    copyRemote: (fromPath: string, toPath: string) => Effect.Effect<void, SshError>;
    statvfs: (remotePath: string) => Effect.Effect<Readonly<{ bsize: bigint; frsize: bigint; blocks: bigint; bfree: bigint; bavail: bigint; files: bigint; ffree: bigint; favail: bigint; fsid: bigint; flag: bigint; namemax: bigint }>, SshError>;
    upload: (localPath: string, remotePath: string, options?: SftpTransferOptions) => Effect.Effect<void, SshError | PlatformError.PlatformError, FileSystem.FileSystem | Path.Path>;
    download: (remotePath: string, localPath: string, options?: SftpTransferOptions) => Effect.Effect<void, SshError | PlatformError.PlatformError, FileSystem.FileSystem | Path.Path>;
    toFileSystem: () => FileSystem.FileSystem;
}>;

// --- [CONSTANTS] -----------------------------------------------------------------------

const maxUint32 = 0xff_ff_ff_ff;
const sftp = {
    version: 3,
    defaultLimits: { maxPacketLength: 256 * 1024, maxReadLength: 32 * 1024, maxWriteLength: 32 * 1024, maxOpenHandles: 64 },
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
        invalidParameter: 23,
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
const fileTypes: Readonly<Record<number, FileSystem.File.Type>> = {
    [constants.S_IFREG]: 'File',
    [constants.S_IFDIR]: 'Directory',
    [constants.S_IFLNK]: 'SymbolicLink',
    [constants.S_IFBLK]: 'BlockDevice',
    [constants.S_IFCHR]: 'CharacterDevice',
    [constants.S_IFIFO]: 'FIFO',
    [constants.S_IFSOCK]: 'Socket',
};

// --- [OPERATIONS] ----------------------------------------------------------------------

// --- [WIRE]

const readLengthBytes = (reader: SshReader) => reader.readBytes(reader.readUint32());
const toUnixSeconds = (value: Date | number) => {
    const seconds = typeof value === 'number' ? Math.floor(value) : Math.floor(value.getTime() / 1000);
    return !Number.isFinite(seconds) || seconds < 0 || seconds > maxUint32 ? Option.none<number>() : Option.some(seconds >>> 0);
};
const encodeAttrs = (attrs: SftpAttrsInput | undefined, subject: string): Result.Result<{ readonly raw: Uint8Array }, SshError> => {
    const writer = new SshWriter();
    const hasSize = attrs?.size !== undefined;
    const hasUidGid = attrs?.uid !== undefined || attrs?.gid !== undefined;
    const hasMode = attrs?.mode !== undefined;
    const hasTime = attrs?.atime !== undefined || attrs?.mtime !== undefined;
    writer.writeUint32((hasSize ? sftp.attr.size : 0) | (hasUidGid ? sftp.attr.uidgid : 0) | (hasMode ? sftp.attr.permissions : 0) | (hasTime ? sftp.attr.acmodtime : 0));
    if (attrs !== undefined) {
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
            const atime = toUnixSeconds(attrs.atime ?? attrs.mtime ?? 0);
            const mtime = toUnixSeconds(attrs.mtime ?? attrs.atime ?? 0);
            if (Option.isNone(atime) || Option.isNone(mtime)) {
                return Result.fail(SshError.of({ _tag: 'Sftp', code: sftp.status.invalidParameter, detail: 'invalid timestamp' }, subject)());
            }
            writer.writeUint32(atime.value);
            writer.writeUint32(mtime.value);
        }
    }
    return Result.succeed({ raw: writer.toUint8Array() });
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
    return {
        type: fileTypes[mode & constants.S_IFMT] ?? 'Unknown',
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
const readFirstName = (reader: SshReader) => {
    if (reader.readUint32() < 1) {
        throw new Error('empty name reply');
    }
    return reader.readString();
};
const readDirBatch = (reader: SshReader) => {
    const totalCount = reader.readUint32();
    return totalCount === 0 ? undefined : Array.makeBy(totalCount, () => ({ name: reader.readString(), longname: reader.readString(), info: readAttrs(reader) })).filter(({ name }) => name !== '.' && name !== '..');
};
const readStatVfs = (reader: SshReader) => {
    const stats = {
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
    };
    if (reader.remaining() !== 0) {
        throw new Error(`trailing statvfs bytes ${reader.remaining()}`);
    }
    return stats;
};
const clampLimit = (value: bigint, fallback: number, min: number, max: number) => (value <= 0n ? fallback : Math.max(min, Math.min(max, value > BigInt(max) ? max : Number(value))));
const readLimits = (reader: SshReader) => {
    const maxPacketLength = clampLimit(reader.readUint64(), sftp.defaultLimits.maxPacketLength, 32 * 1024, sftp.maxFrameHardCap);
    const maxPayload = Math.max(1024, Math.min(256 * 1024, maxPacketLength - 1024));
    const parsed = {
        maxPacketLength,
        maxReadLength: clampLimit(reader.readUint64(), Math.min(sftp.defaultLimits.maxReadLength, maxPayload), 1024, maxPayload),
        maxWriteLength: clampLimit(reader.readUint64(), Math.min(sftp.defaultLimits.maxWriteLength, maxPayload), 1024, maxPayload),
        maxOpenHandles: clampLimit(reader.readUint64(), sftp.defaultLimits.maxOpenHandles, 1, 1024),
    };
    if (reader.remaining() !== 0) {
        throw new Error(`trailing limits bytes ${reader.remaining()}`);
    }
    return parsed;
};
const parseStatus = (payload: Uint8Array, subject: string) =>
    Result.try({
        try: () => {
            const reader = new SshReader(payload);
            const code = reader.readUint32();
            return { code, detail: reader.remaining() > 0 ? reader.readString() : '' };
        },
        catch: SshError.of({ _tag: 'Protocol', detail: 'malformed sftp status' }, subject),
    });
const parseVersionFrame = (frame: Uint8Array, subject: string) =>
    Result.try({
        try: () => {
            if (frame[0] !== sftp.packet.version) {
                throw new Error(`expected version packet, got ${frame[0]}`);
            }
            const reader = new SshReader(frame.subarray(1));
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
const gateLimit = (maxOpenHandles: number, cap: number) => Math.min(Math.max(1, cap), Math.max(1, maxOpenHandles - 2));
const effectiveMode = (mode: number, fallback: number) => (mode === 0 ? fallback : mode & 0o777);
const randomToken = Effect.flatMap(Effect.serviceOption(SecureRandom.SecureRandom), Option.match({ onNone: () => Effect.sync(() => SecureRandom.uuidV7Unsafe()), onSome: (random) => random.uuidV7() }));

// --- [SESSION]

const openSftp = Effect.fn('Sftp.open')(function* (control: string, subject: string, options?: { readonly timeout?: Duration.Input | undefined }): Effect.fn.Return<SftpSession, SshError, Scope.Scope> {
    const timeout = options?.timeout ?? Duration.infinity;
    const withHandshakeTimeout = <A, E, R>(effect: Effect.Effect<A, E, R>) => effect.pipe(Effect.timeout(timeout), Effect.catchTag('TimeoutError', SshError.of({ _tag: 'Unreachable' }, subject)));
    const channel = yield* Mux.subsystem(control, subject, 'sftp', { maxFrame: sftp.maxFrameHardCap, timeout });
    type SendArg = Parameters<typeof channel.send>[1];
    const pending = new Map<number, Deferred.Deferred<{ readonly type: number; readonly payload: Uint8Array }, SshError>>();
    const writeLock = Semaphore.makeUnsafe(1);
    const state: { nextId: number; closed: Option.Option<SshError> } = { nextId: 1, closed: Option.none() };
    const failAll = Effect.fnUntraced(function* (error: SshError) {
        if (Option.isNone(state.closed)) {
            state.closed = Option.some(error);
        }
        const waiters = [...pending.values()];
        pending.clear();
        yield* Effect.forEach(waiters, (deferred) => Deferred.fail(deferred, error), { discard: true });
    });
    const sessionClosedError = () => SshError.of({ _tag: 'Unreachable', output: 'sftp session closed' }, subject)();
    const sendPacket = (type: number, ...args: readonly SendArg[]) =>
        channel.send(type, ...args).pipe(
            Effect.onError(() => failAll(sessionClosedError())),
            Effect.uninterruptible,
            writeLock.withPermits(1),
        );
    yield* withHandshakeTimeout(sendPacket(sftp.packet.init, sftp.version));
    const initFrame = yield* withHandshakeTimeout(channel.nextFrame);
    const { extensionMap, extensions } = yield* Effect.fromResult(parseVersionFrame(initFrame, subject));
    const hasExt = (name: string, version = '1') => extensionMap.get(name) === version;
    const dispatchOnce = Effect.gen(function* () {
        const frame = yield* channel.nextFrame;
        const type = frame[0] ?? 0;
        const payload = frame.subarray(1);
        if (payload.length < 4) {
            return yield* SshError.of({ _tag: 'Protocol', detail: `sftp packet ${type} missing id` }, subject)();
        }
        const id = new SshReader(payload).readUint32();
        const waiter = pending.get(id);
        if (waiter !== undefined) {
            pending.delete(id);
            yield* Deferred.succeed(waiter, { type, payload: payload.subarray(4) });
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
    const rpc = Effect.fnUntraced(function* (type: number, ...args: readonly SendArg[]) {
        if (Option.isSome(state.closed)) {
            return yield* state.closed.value;
        }
        const allocated = allocateId();
        if (Option.isNone(allocated)) {
            return yield* SshError.of({ _tag: 'Protocol', detail: 'sftp request id space exhausted' }, subject)();
        }
        const id = allocated.value;
        const deferred = Deferred.makeUnsafe<{ readonly type: number; readonly payload: Uint8Array }, SshError>();
        pending.set(id, deferred);
        yield* sendPacket(type, id, ...args).pipe(
            Effect.onError((cause) => {
                pending.delete(id);
                return Deferred.failCause(deferred, cause);
            }),
        );
        const removePending = Effect.sync(() => {
            pending.delete(id);
        });
        return yield* Deferred.await(deferred).pipe(Effect.onInterrupt(() => removePending));
    });
    const expectStatusOk = Effect.fnUntraced(function* (packet: { readonly type: number; readonly payload: Uint8Array }) {
        if (packet.type !== sftp.packet.status) {
            return yield* SshError.of({ _tag: 'Protocol', detail: `expected status, got ${packet.type}` }, subject)();
        }
        const { code, detail } = yield* Effect.fromResult(parseStatus(packet.payload, subject));
        if (code !== sftp.status.ok) {
            return yield* SshError.of({ _tag: 'Sftp', code, detail }, subject)();
        }
    });
    const expectOrFailStatus = Effect.fnUntraced(function* (packet: { readonly type: number; readonly payload: Uint8Array }, expected: number) {
        if (packet.type === expected) {
            return packet.payload;
        }
        if (packet.type === sftp.packet.status) {
            const { code, detail } = yield* Effect.fromResult(parseStatus(packet.payload, subject));
            return yield* SshError.of({ _tag: 'Sftp', code, detail }, subject)();
        }
        return yield* SshError.of({ _tag: 'Protocol', detail: `expected ${expected}, got ${packet.type}` }, subject)();
    });
    const rpcOk = (type: number, ...args: readonly SendArg[]) => Effect.flatMap(rpc(type, ...args), expectStatusOk);
    const rpcDecode = <A>(type: number, expected: number, detail: string, decode: (reader: SshReader) => A, ...args: readonly SendArg[]) =>
        rpc(type, ...args).pipe(
            Effect.flatMap((packet) => expectOrFailStatus(packet, expected)),
            Effect.flatMap((payload) => Effect.fromResult(Result.try({ try: () => decode(new SshReader(payload)), catch: SshError.of({ _tag: 'Protocol', detail }, subject) }))),
        );
    const limits = hasExt(sftp.ext.limits) ? yield* withHandshakeTimeout(rpcDecode(sftp.packet.extended, sftp.packet.extendedReply, 'malformed limits reply', readLimits, sftp.ext.limits)).pipe(Effect.catchReason('SshError', 'Sftp', () => Effect.succeed(sftp.defaultLimits))) : sftp.defaultLimits;
    const closeHandle = (handle: Uint8Array) => rpcOk(sftp.packet.close, handle);
    const stat = (remotePath: string) => rpcDecode(sftp.packet.stat, sftp.packet.attrs, 'malformed attrs', readAttrs, remotePath);
    const lstat = (remotePath: string) => rpcDecode(sftp.packet.lstat, sftp.packet.attrs, 'malformed attrs', readAttrs, remotePath);
    const refineExistsFailure =
        (remotePath: string) =>
        <A, R>(effect: Effect.Effect<A, SshError, R>): Effect.Effect<A, SshError, R> =>
            Effect.catchReason(effect, 'SshError', 'Sftp', (reason, error) =>
                reason.code === sftp.status.failure ? Effect.flatMap(Effect.option(lstat(remotePath)), (existing) => (Option.isSome(existing) ? SshError.of({ _tag: 'Sftp', code: sftp.status.alreadyExists, detail: `already exists: ${remotePath}` }, subject)() : Effect.fail(error))) : Effect.fail(error),
            );
    const setStat = (remotePath: string, attrs: SftpAttrsInput) => Effect.flatMap(Effect.fromResult(encodeAttrs(attrs, subject)), (encoded) => rpcOk(sftp.packet.setstat, remotePath, encoded));
    const realPath = (remotePath: string) => rpcDecode(sftp.packet.realpath, sftp.packet.name, 'malformed name reply', readFirstName, remotePath);
    const readLink = (remotePath: string) => rpcDecode(sftp.packet.readlink, sftp.packet.name, 'malformed name reply', readFirstName, remotePath);
    const readHandleChunk = Effect.fnUntraced(function* (handle: Uint8Array, offset: bigint, length: number) {
        if (offset < 0n || !Number.isInteger(length) || length < 0) {
            return yield* SshError.of({ _tag: 'Protocol', detail: `invalid read offset/length (${offset}, ${length})` }, subject)();
        }
        if (length === 0) {
            return Option.none<Uint8Array>();
        }
        const reply = yield* rpc(sftp.packet.read, handle, offset, Math.min(length, limits.maxReadLength));
        if (reply.type === sftp.packet.status) {
            const { code, detail } = yield* Effect.fromResult(parseStatus(reply.payload, subject));
            return code === sftp.status.eof ? Option.none<Uint8Array>() : yield* SshError.of({ _tag: 'Sftp', code, detail }, subject)();
        }
        const payload = yield* expectOrFailStatus(reply, sftp.packet.data);
        const bytes = yield* Effect.fromResult(Result.try({ try: () => readLengthBytes(new SshReader(payload)), catch: SshError.of({ _tag: 'Protocol', detail: 'malformed data reply' }, subject) }));
        return bytes.length === 0 ? Option.none<Uint8Array>() : Option.some(bytes);
    });
    const writeHandleChunk = Effect.fnUntraced(function* (handle: Uint8Array, offset: bigint, data: Uint8Array) {
        if (offset < 0n) {
            return yield* SshError.of({ _tag: 'Protocol', detail: `invalid write offset ${offset}` }, subject)();
        }
        let written = 0;
        while (written < data.length) {
            const slice = data.subarray(written, Math.min(data.length, written + limits.maxWriteLength));
            yield* rpcOk(sftp.packet.write, handle, offset + BigInt(written), slice);
            written += slice.length;
        }
    });
    const openRaw = (remotePath: string, flags: number, attrs?: SftpAttrsInput) =>
        Effect.acquireRelease(
            Effect.flatMap(Effect.fromResult(encodeAttrs(attrs, subject)), (encoded) => rpcDecode(sftp.packet.open, sftp.packet.handle, 'malformed handle', readLengthBytes, remotePath, flags, encoded).pipe((flags & sftp.flags.excl) === 0 ? (effect) => effect : refineExistsFailure(remotePath))),
            (handle) => Effect.ignore(closeHandle(handle)),
        );
    const open = (remotePath: string, flag: FileSystem.OpenFlag = 'r', attrs?: SftpAttrsInput) =>
        Effect.map(openRaw(remotePath, openFlagTable[flag], attrs), (handle): SftpFileHandle => ({
            read: (offset, length) => readHandleChunk(handle, offset, length),
            write: (offset, data) => writeHandleChunk(handle, offset, data),
            stat: rpcDecode(sftp.packet.fstat, sftp.packet.attrs, 'malformed attrs', readAttrs, handle),
            setStat: (nextAttrs) => Effect.flatMap(Effect.fromResult(encodeAttrs(nextAttrs, subject)), (encoded) => rpcOk(sftp.packet.fsetstat, handle, encoded)),
            sync: hasExt(sftp.ext.fsync) ? rpcOk(sftp.packet.extended, sftp.ext.fsync, handle) : SshError.of({ _tag: 'Sftp', code: sftp.status.opUnsupported, detail: `${sftp.ext.fsync} unsupported` }, subject)(),
        }));
    const readSequential = (handle: SftpFileHandle, start: bigint) => Stream.unfold(start, (offset) => Effect.map(handle.read(offset, limits.maxReadLength), (chunk) => (Option.isNone(chunk) ? undefined : ([chunk.value, offset + BigInt(chunk.value.length)] as const)))).pipe(Stream.runCollect);
    const readFile = Effect.fnUntraced(function* (remotePath: string) {
        const handle = yield* open(remotePath, 'r');
        const size = ByteSize.toBigInt((yield* handle.stat).size);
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
        const shortIndex = Array.findFirstIndex(results, (part, index) => {
            const expected = offsets[index];
            return Option.isNone(part) || expected === undefined || part.value.length < expected.length;
        });
        if (Option.isSome(shortIndex)) {
            const index = shortIndex.value;
            const tail = yield* readSequential(handle, offsets[index]?.offset ?? BigInt(index) * BigInt(chunkSize));
            return Bytes.concat([...Array.getSomes(results.slice(0, index)), ...tail]);
        }
        const parts = Array.getSomes(results);
        const tail = yield* readSequential(handle, size);
        return tail.length === 0 ? Bytes.concat(parts) : Bytes.concat([...parts, ...tail]);
    }, Effect.scoped);
    const writeFile = Effect.fnUntraced(function* (remotePath: string, data: Uint8Array, writeOptions?: { readonly flag?: FileSystem.OpenFlag | undefined; readonly mode?: number | undefined }) {
        const flag = writeOptions?.flag ?? 'w';
        const handle = yield* open(remotePath, flag, writeOptions?.mode === undefined ? undefined : { mode: writeOptions.mode });
        if (data.length === 0) {
            return;
        }
        const isAppend = (openFlagTable[flag] & sftp.flags.append) !== 0;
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
                const handle = yield* open(remotePath, 'r');
                const chunkSize = Math.min(requestedChunk, limits.maxReadLength);
                return Stream.unfold(
                    { offset: startOffset, left: remaining },
                    Effect.fnUntraced(function* ({ offset, left }): Effect.fn.Return<readonly [Uint8Array, { readonly offset: bigint; readonly left: bigint | undefined }] | undefined, SshError> {
                        if (left !== undefined && left <= 0n) {
                            return undefined;
                        }
                        const requestLen = left === undefined ? chunkSize : Number(left < BigInt(chunkSize) ? left : BigInt(chunkSize));
                        const data = yield* handle.read(offset, requestLen);
                        return Option.isNone(data) ? undefined : ([data.value, { offset: offset + BigInt(data.value.length), left: left === undefined ? undefined : left - BigInt(data.value.length) }] as const);
                    }),
                );
            }),
        );
    const writeSink = (remotePath: string, writeOptions?: { readonly flag?: FileSystem.OpenFlag | undefined; readonly mode?: number | undefined }) =>
        Sink.unwrap(
            Effect.gen(function* () {
                const flag = writeOptions?.flag ?? 'w';
                const handle = yield* open(remotePath, flag, writeOptions?.mode === undefined ? undefined : { mode: writeOptions.mode });
                const cursor = Ref.makeUnsafe((openFlagTable[flag] & sftp.flags.append) === 0 ? 0n : ByteSize.toBigInt((yield* handle.stat).size));
                return Sink.forEach<Uint8Array, void, SshError, never>(
                    Effect.fnUntraced(function* (chunk: Uint8Array) {
                        const offset = yield* Ref.get(cursor);
                        yield* handle.write(offset, chunk);
                        yield* Ref.set(cursor, offset + BigInt(chunk.length));
                    }),
                );
            }),
        );
    const openDirRaw = (remotePath: string) => Effect.acquireRelease(rpcDecode(sftp.packet.opendir, sftp.packet.handle, 'malformed handle', readLengthBytes, remotePath), (opened) => Effect.ignore(closeHandle(opened)));
    const readDirectory = Effect.fnUntraced(function* (remotePath: string) {
        const handle = yield* openDirRaw(remotePath);
        const batches = yield* Stream.unfold(
            undefined,
            Effect.fnUntraced(function* () {
                const reply = yield* rpc(sftp.packet.readdir, handle);
                if (reply.type === sftp.packet.status) {
                    const { code, detail } = yield* Effect.fromResult(parseStatus(reply.payload, subject));
                    return code === sftp.status.eof ? undefined : yield* SshError.of({ _tag: 'Sftp', code, detail }, subject)();
                }
                const payload = yield* expectOrFailStatus(reply, sftp.packet.name);
                const batch = yield* Effect.fromResult(Result.try({ try: () => readDirBatch(new SshReader(payload)), catch: SshError.of({ _tag: 'Protocol', detail: 'malformed readdir reply' }, subject) }));
                return batch === undefined ? undefined : ([batch, undefined] as const);
            }),
        ).pipe(Stream.runCollect);
        return Array.flatten(batches);
    }, Effect.scoped);
    const makeSingleDirectory = (remotePath: string, mode?: number) => Effect.flatMap(Effect.fromResult(encodeAttrs(mode === undefined ? undefined : { mode }, subject)), (encoded) => rpcOk(sftp.packet.mkdir, remotePath, encoded).pipe(refineExistsFailure(remotePath)));
    const makeDirectory = (remotePath: string, dirOptions?: { readonly recursive?: boolean | undefined; readonly mode?: number | undefined }): Effect.Effect<void, SshError> => {
        if (dirOptions?.recursive !== true) {
            return makeSingleDirectory(remotePath, dirOptions?.mode);
        }
        return Effect.gen(function* () {
            const existing = yield* Effect.option(stat(remotePath));
            if (Option.isSome(existing)) {
                if (existing.value.type !== 'Directory') {
                    return yield* SshError.of({ _tag: 'Sftp', code: sftp.status.alreadyExists, detail: `already exists: ${remotePath}` }, subject)();
                }
                return;
            }
            const parent = dirname(remotePath);
            if (parent !== remotePath && parent !== '.') {
                yield* makeDirectory(parent, dirOptions);
            }
            const created = yield* Effect.result(makeSingleDirectory(remotePath, dirOptions.mode));
            if (Result.isFailure(created)) {
                if (created.failure.reason._tag !== 'Sftp') {
                    return yield* created.failure;
                }
                const after = yield* Effect.option(stat(remotePath));
                if (Option.isNone(after) || after.value.type !== 'Directory') {
                    return yield* created.failure;
                }
            }
        });
    };
    const removeFile = (remotePath: string) => rpcOk(sftp.packet.remove, remotePath);
    const removeDir = (remotePath: string) => rpcOk(sftp.packet.rmdir, remotePath);
    const ignoreMissing =
        (force: boolean) =>
        <R>(effect: Effect.Effect<void, SshError, R>): Effect.Effect<void, SshError, R> =>
            Effect.catchReason(effect, 'SshError', 'Sftp', (reason, error) => (force && reason.code === sftp.status.noSuchFile ? Effect.void : Effect.fail(error)));
    const removeWithGate = (remotePath: string, removeOptions: { readonly recursive?: boolean | undefined; readonly force?: boolean | undefined } | undefined, gate: Semaphore.Semaphore): Effect.Effect<void, SshError> =>
        Effect.gen(function* () {
            const force = removeOptions?.force === true;
            const infoResult = yield* Effect.result(lstat(remotePath));
            if (Result.isFailure(infoResult)) {
                if (!(force && infoResult.failure.reason._tag === 'Sftp' && infoResult.failure.reason.code === sftp.status.noSuchFile)) {
                    return yield* infoResult.failure;
                }
                return;
            }
            if (infoResult.success.type !== 'Directory') {
                yield* removeFile(remotePath).pipe(ignoreMissing(force));
                return;
            }
            if (removeOptions?.recursive === true) {
                const children = yield* gate
                    .withPermits(1)(readDirectory(remotePath))
                    .pipe(Effect.catchReason('SshError', 'Sftp', (reason, error) => (force && reason.code === sftp.status.noSuchFile ? Effect.succeed([]) : Effect.fail(error))));
                yield* Effect.forEach(children, ({ name }) => removeWithGate(join(remotePath, name), removeOptions, gate), { concurrency: 'unbounded', discard: true });
            }
            const removed = yield* Effect.result(removeDir(remotePath).pipe(ignoreMissing(force)));
            if (Result.isFailure(removed)) {
                if (removeOptions?.recursive !== true && removed.failure.reason._tag === 'Sftp' && removed.failure.reason.code === sftp.status.failure) {
                    const entries = yield* Effect.option(readDirectory(remotePath));
                    if (Option.isSome(entries) && entries.value.length > 0) {
                        return yield* SshError.of({ _tag: 'Sftp', code: sftp.status.dirNotEmpty, detail: `directory not empty: ${remotePath}` }, subject)();
                    }
                }
                return yield* removed.failure;
            }
        });
    const remove = (remotePath: string, removeOptions?: { readonly recursive?: boolean | undefined; readonly force?: boolean | undefined }) => removeWithGate(remotePath, removeOptions, Semaphore.makeUnsafe(gateLimit(limits.maxOpenHandles, 8)));
    const rename = (oldPath: string, newPath: string) => (hasExt(sftp.ext.posixRename) ? rpcOk(sftp.packet.extended, sftp.ext.posixRename, oldPath, newPath) : rpcOk(sftp.packet.rename, oldPath, newPath));
    const symlink = (target: string, linkPath: string) => rpcOk(sftp.packet.symlink, target, linkPath).pipe(refineExistsFailure(linkPath));
    const hardlink = (oldPath: string, newPath: string) => (hasExt(sftp.ext.hardlink) ? rpcOk(sftp.packet.extended, sftp.ext.hardlink, oldPath, newPath).pipe(refineExistsFailure(newPath)) : SshError.of({ _tag: 'Sftp', code: sftp.status.opUnsupported, detail: `${sftp.ext.hardlink} unsupported` }, subject)());
    const copyRemote = Effect.fnUntraced(function* (fromPath: string, toPath: string) {
        const info = yield* stat(fromPath);
        if (info.type !== 'File') {
            return yield* SshError.of({ _tag: 'Sftp', code: info.type === 'Directory' ? sftp.status.fileIsDirectory : sftp.status.opUnsupported, detail: `cannot copy ${info.type}: ${fromPath}` }, subject)();
        }
        const [canonicalFrom, canonicalTo] = yield* Effect.all([realPath(fromPath), Effect.option(realPath(toPath))], { concurrency: 'unbounded' });
        if (Option.isSome(canonicalTo) && canonicalTo.value === canonicalFrom) {
            return;
        }
        const mode = info.mode === 0 ? undefined : info.mode & 0o777;
        if (hasExt(sftp.ext.copyData)) {
            const [srcHandle, dstHandle] = yield* Effect.all([openRaw(fromPath, sftp.flags.read), openRaw(toPath, openFlagTable.w, mode === undefined ? undefined : { mode })]);
            yield* rpcOk(sftp.packet.extended, sftp.ext.copyData, srcHandle, 0n, 0n, dstHandle, 0n);
            return;
        }
        yield* Stream.run(readStream(fromPath), writeSink(toPath, { mode }));
    }, Effect.scoped);
    const statvfs = (remotePath: string) =>
        hasExt(sftp.ext.statvfs, '2') ? rpcDecode(sftp.packet.extended, sftp.packet.extendedReply, 'malformed statvfs reply', readStatVfs, sftp.ext.statvfs, remotePath) : SshError.of({ _tag: 'Sftp', code: sftp.status.opUnsupported, detail: `${sftp.ext.statvfs} unsupported` }, subject)();
    const uploadNode = (localFs: FileSystem.FileSystem, localPathMod: Path.Path, localPath: string, remotePath: string, followSymlinks: boolean, gate: Semaphore.Semaphore, ancestors: HashSet.HashSet<string>): Effect.Effect<void, SshError | PlatformError.PlatformError> =>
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
                if (followSymlinks && Option.isSome(info.ino) && HashSet.has(ancestors, identity)) {
                    return yield* SshError.of({ _tag: 'Protocol', detail: `symlink cycle at ${localPath}` }, subject)();
                }
                const nextAncestors = Option.isSome(info.ino) ? HashSet.add(ancestors, identity) : ancestors;
                const finalMode = effectiveMode(info.mode, 0o755);
                yield* makeDirectory(remotePath, { recursive: true, mode: finalMode | 0o700 });
                const entries = yield* localFs.readDirectory(localPath);
                yield* Effect.forEach(entries, (entry) => uploadNode(localFs, localPathMod, localPathMod.join(localPath, entry), join(remotePath, entry), followSymlinks, gate, nextAncestors), { concurrency: 'unbounded', discard: true });
                if ((finalMode & 0o700) !== 0o700) {
                    yield* setStat(remotePath, { mode: finalMode });
                }
                return;
            }
            if (info.type !== 'File') {
                return yield* SshError.of({ _tag: 'Sftp', code: sftp.status.opUnsupported, detail: `cannot upload ${info.type}: ${localPath}` }, subject)();
            }
            yield* gate.withPermits(1)(Stream.run(localFs.stream(localPath), writeSink(remotePath, { mode: effectiveMode(info.mode, 0o644) })));
        });
    const upload = Effect.fn('Sftp.upload')(function* (localPath: string, remotePath: string, transferOptions?: SftpTransferOptions) {
        const [localFs, localPathMod] = yield* Effect.all([FileSystem.FileSystem, Path.Path]);
        const gate = Semaphore.makeUnsafe(gateLimit(limits.maxOpenHandles, transferOptions?.concurrency ?? 4));
        yield* uploadNode(localFs, localPathMod, localPathMod.resolve(localPath), remotePath, transferOptions?.followSymlinks ?? true, gate, HashSet.empty());
    });
    const downloadNode = (localFs: FileSystem.FileSystem, localPathMod: Path.Path, remotePath: string, localPath: string, followSymlinks: boolean, gate: Semaphore.Semaphore, ancestors: HashSet.HashSet<string>): Effect.Effect<void, SshError | PlatformError.PlatformError> =>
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
                    if (HashSet.has(ancestors, canonical)) {
                        return yield* SshError.of({ _tag: 'Protocol', detail: `symlink cycle at ${remotePath}` }, subject)();
                    }
                    nextAncestors = HashSet.add(ancestors, canonical);
                }
                const finalMode = effectiveMode(info.mode, 0o755);
                yield* localFs.makeDirectory(localPath, { recursive: true, mode: finalMode | 0o700 });
                const entries = yield* gate.withPermits(1)(readDirectory(remotePath));
                yield* Effect.forEach(entries, ({ name }) => downloadNode(localFs, localPathMod, join(remotePath, name), localPathMod.join(localPath, name), followSymlinks, gate, nextAncestors), { concurrency: 'unbounded', discard: true });
                if ((finalMode & 0o700) !== 0o700) {
                    yield* localFs.chmod(localPath, finalMode);
                }
                return;
            }
            if (info.type !== 'File') {
                return yield* SshError.of({ _tag: 'Sftp', code: sftp.status.opUnsupported, detail: `cannot download ${info.type}: ${remotePath}` }, subject)();
            }
            yield* gate.withPermits(1)(Stream.run(readStream(remotePath), localFs.sink(localPath, { mode: effectiveMode(info.mode, 0o644) })));
        });
    const download = Effect.fn('Sftp.download')(function* (remotePath: string, localPath: string, transferOptions?: SftpTransferOptions) {
        const [localFs, localPathMod] = yield* Effect.all([FileSystem.FileSystem, Path.Path]);
        const gate = Semaphore.makeUnsafe(gateLimit(limits.maxOpenHandles, transferOptions?.concurrency ?? 4));
        yield* downloadNode(localFs, localPathMod, remotePath, localPathMod.resolve(localPath), transferOptions?.followSymlinks ?? true, gate, HashSet.empty());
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
            if (wantWrite && info.mode !== 0 && (info.mode & 0o222) === 0) {
                return yield* SshError.of({ _tag: 'Sftp', code: sftp.status.permissionDenied, detail: `directory not writable: ${remotePath}` }, subject)();
            }
            return;
        }
        yield* Effect.scoped(openRaw(remotePath, (wantRead ? sftp.flags.read : 0) | (wantWrite ? sftp.flags.write : 0)));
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
}, Mux.scoped);

// --- [FILESYSTEM]

const mapFsError = (method: string, path?: string) => Effect.mapError((error: SshError) => error.toPlatformError('FileSystem', method, path));
const parseTruncateSize = (length: number | undefined): Effect.Effect<bigint, PlatformError.PlatformError> => {
    if (length === undefined) {
        return Effect.succeed(0n);
    }
    return Number.isInteger(length) && length >= 0 ? Effect.succeed(BigInt(length)) : PlatformError.badArgument({ module: 'FileSystem', method: 'truncate', description: `invalid truncate length: ${length}` });
};
const validatePosition = (method: string, position: bigint | undefined) => (position !== undefined && position < 0n ? PlatformError.badArgument({ module: 'FileSystem', method, description: `negative position: ${position}` }) : Effect.void);
const buildFileHandle = Effect.fnUntraced(function* (session: SftpSession, remotePath: string, flag: FileSystem.OpenFlag, mode: number | undefined): Effect.fn.Return<FileSystem.File, PlatformError.PlatformError, Scope.Scope> {
    const isAppend = (openFlagTable[flag] & sftp.flags.append) !== 0;
    const handle = yield* session.open(remotePath, flag, mode === undefined ? undefined : { mode }).pipe(mapFsError('open', remotePath));
    const cursor = Ref.makeUnsafe(0n);
    const cursorLock = Semaphore.makeUnsafe(1);
    const readAt = Effect.fnUntraced(
        function* (buffer: Uint8Array, readOptions?: FileSystem.File.ReadOptions) {
            yield* validatePosition('read', readOptions?.position);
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
        },
        (effect, _buffer, readOptions) => (readOptions?.position === undefined ? cursorLock.withPermits(1)(effect) : effect),
    );
    const readAlloc = Effect.fnUntraced(
        function* (size: number, readOptions?: FileSystem.File.ReadOptions) {
            if (!Number.isInteger(size) || size < 0) {
                return yield* PlatformError.badArgument({ module: 'FileSystem', method: 'readAlloc', description: `invalid size: ${size}` });
            }
            yield* validatePosition('readAlloc', readOptions?.position);
            if (size === 0) {
                return Option.none<Uint8Array>();
            }
            const pos = readOptions?.position ?? (yield* Ref.get(cursor));
            const data = yield* handle.read(pos, size).pipe(mapFsError('readAlloc', remotePath));
            if (Option.isSome(data) && readOptions?.position === undefined) {
                yield* Ref.set(cursor, pos + BigInt(data.value.length));
            }
            return data;
        },
        (effect, _size, readOptions) => (readOptions?.position === undefined ? cursorLock.withPermits(1)(effect) : effect),
    );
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
    }, cursorLock.withPermits(1));
    const seek = Effect.fnUntraced(function* (offset: bigint, from: FileSystem.SeekMode) {
        const target = (from === 'start' ? 0n : yield* Ref.get(cursor)) + offset;
        if (target < 0n) {
            return yield* PlatformError.badArgument({ module: 'FileSystem', method: 'seek', description: `seek before start: ${target}` });
        }
        yield* Ref.set(cursor, target);
        return target;
    }, cursorLock.withPermits(1));
    const truncate = Effect.fnUntraced(function* (length?: number) {
        const size = yield* parseTruncateSize(length);
        yield* handle.setStat({ size }).pipe(mapFsError('truncate', remotePath));
        if (!isAppend) {
            yield* Ref.update(cursor, (pos) => (pos > size ? size : pos));
        }
    }, cursorLock.withPermits(1));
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
        if (!overwrite && Option.isSome(existingDest)) {
            return yield* PlatformError.systemError({ _tag: 'AlreadyExists', module: 'FileSystem', method: 'copy', pathOrDescriptor: toPath });
        }
        if (info.type === 'SymbolicLink') {
            const target = yield* session.readLink(fromPath).pipe(mapFsError('copy', fromPath));
            if (overwrite && Option.isSome(existingDest)) {
                yield* Effect.ignore(session.remove(toPath, { force: true }));
            }
            yield* session.symlink(target, toPath).pipe(mapFsError('copy', toPath));
            return;
        }
        if (info.type === 'Directory') {
            const finalMode = effectiveMode(info.mode, 0o755);
            yield* session.makeDirectory(toPath, { recursive: true, mode: finalMode | 0o700 }).pipe(mapFsError('copy', toPath));
            const entries = yield* gate.withPermits(1)(session.readDirectory(fromPath)).pipe(mapFsError('copy', fromPath));
            yield* Effect.forEach(entries, ({ name }) => copyRemoteTree(session, join(fromPath, name), join(toPath, name), overwrite, preserveTimestamps, gate), { concurrency: 'unbounded', discard: true });
            if ((finalMode & 0o700) !== 0o700) {
                yield* session.setStat(toPath, { mode: finalMode }).pipe(mapFsError('copy', toPath));
            }
            if (preserveTimestamps) {
                yield* applyTimestamps(session, toPath, info);
            }
            return;
        }
        if (info.type !== 'File') {
            return yield* PlatformError.badArgument({ module: 'FileSystem', method: 'copy', description: `cannot copy ${info.type}: ${fromPath}` });
        }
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
        const target = Option.isSome(destCanonical) ? destCanonical.value : yield* Effect.map(Effect.option(session.realPath(dirname(toPath))), (parent) => (Option.isSome(parent) ? join(parent.value, basename(toPath)) : toPath));
        const rel = relative(source, target);
        if (rel === '' || (rel !== '..' && !rel.startsWith('../') && !isAbsolute(rel))) {
            return yield* PlatformError.badArgument({ module: 'FileSystem', method: 'copy', description: `cannot copy directory into itself: ${fromPath} -> ${toPath}` });
        }
    }
    const copyPermits = Math.max(1, Math.floor(gateLimit(session.limits.maxOpenHandles, 8) / 2));
    yield* copyRemoteTree(session, fromPath, toPath, overwrite, preserveTimestamps, Semaphore.makeUnsafe(copyPermits));
});
const listRecursive = (session: SftpSession, root: string, prefix: string): Effect.Effect<string[], PlatformError.PlatformError> =>
    Effect.gen(function* () {
        const entries = yield* session.readDirectory(root).pipe(mapFsError('readDirectory', root));
        const nested = yield* Effect.forEach(
            entries,
            Effect.fnUntraced(function* (entry) {
                const rel = String.isNonEmpty(prefix) ? `${prefix}/${entry.name}` : entry.name;
                const full = join(root, entry.name);
                let isDir = entry.info.type === 'Directory';
                if (!isDir && entry.info.type === 'Unknown') {
                    const info = yield* Effect.option(session.lstat(full));
                    isDir = Option.isSome(info) && info.value.type === 'Directory';
                }
                return isDir ? [rel, ...(yield* listRecursive(session, full, rel))] : [rel];
            }),
        );
        return Array.flatten(nested);
    });
const tempTarget = (options?: { readonly directory?: string | undefined; readonly prefix?: string | undefined; readonly suffix?: string | undefined }) => Effect.map(randomToken, (token) => join(options?.directory ?? '/tmp', `${options?.prefix ?? 'sftp-'}${token}${options?.suffix ?? ''}`));
const buildFileSystem = (session: SftpSession, probeAccess: (remotePath: string, options?: { readonly ok?: boolean | undefined; readonly readable?: boolean | undefined; readonly writable?: boolean | undefined }) => Effect.Effect<void, SshError>): FileSystem.FileSystem => {
    const makeTempDirectory = Effect.fnUntraced(function* (options?: { readonly directory?: string | undefined; readonly prefix?: string | undefined }) {
        const target = yield* tempTarget(options);
        yield* session.makeDirectory(target, { mode: 0o700 }).pipe(mapFsError('makeTempDirectory', target));
        return target;
    });
    const makeTempFile = Effect.fnUntraced(function* (options?: { readonly directory?: string | undefined; readonly prefix?: string | undefined; readonly suffix?: string | undefined }) {
        const target = yield* tempTarget(options);
        yield* Effect.scoped(session.open(target, 'wx', { mode: 0o600 })).pipe(mapFsError('makeTempFile', target));
        return target;
    });
    const truncatePath = Effect.fnUntraced(function* (remotePath: string, length?: number) {
        const size = yield* parseTruncateSize(length);
        yield* session.setStat(remotePath, { size }).pipe(mapFsError('truncate', remotePath));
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
                .pipe(
                    Effect.mapError((error) =>
                        error.reason._tag === 'Sftp' && error.reason.code === sftp.status.badMessage
                            ? PlatformError.systemError({ _tag: 'Unknown', module: 'FileSystem', method: 'readLink', pathOrDescriptor: remotePath, description: error.message, cause: error })
                            : error.toPlatformError('FileSystem', 'readLink', remotePath),
                    ),
                ),
        realPath: (remotePath) => session.realPath(remotePath).pipe(mapFsError('realPath', remotePath)),
        remove: (remotePath, options) => session.remove(remotePath, options).pipe(mapFsError('remove', remotePath)),
        rename: (oldPath, newPath) => session.rename(oldPath, newPath).pipe(mapFsError('rename', oldPath)),
        stat: (remotePath) => session.stat(remotePath).pipe(mapFsError('stat', remotePath)),
        symlink: (fromPath, toPath) => session.symlink(fromPath, toPath).pipe(mapFsError('symlink', fromPath)),
        truncate: truncatePath,
        utimes: (remotePath, atime, mtime) => session.setStat(remotePath, { atime, mtime }).pipe(mapFsError('utimes', remotePath)),
        watch: () => Stream.fail(PlatformError.badArgument({ module: 'FileSystem', method: 'watch', description: 'SFTP does not support file watching' })),
        writeFile: (remotePath, data, options) => session.writeFile(remotePath, data, { flag: options?.flag, mode: options?.mode }).pipe(mapFsError('writeFile', remotePath)),
    });
};

// --- [EXPORTS] -------------------------------------------------------------------------

export { openSftp };
