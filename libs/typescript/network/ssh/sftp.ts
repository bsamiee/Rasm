import { constants } from 'node:fs';
import { layerPosix } from '@effect/platform-node/NodePath';
import { ATTR_SERVER_ADDRESS } from '@opentelemetry/semantic-conventions';
import { SshReader, SshWriter } from '@peculiar/ssh';
import { Array, ByteSize, Bytes, DateTime, Deferred, Duration, Effect, FileSystem, Function, HashSet, Option, Order, Path, PlatformError, Predicate, Record, Result, type Scope, Semaphore, Sink, Stream, Struct, SynchronizedRef } from 'effect';
import { SecureRandom } from 'effect/crypto';
import { SshError } from '#/error';
import { Mux } from '#/mux';

// --- [TYPES] ---------------------------------------------------------------------------

type SubsystemChannel = Effect.Success<ReturnType<typeof Mux.subsystem>>;
type SendArg = Parameters<SubsystemChannel['send']>[1];
interface Packet {
    readonly type: number;
    readonly payload: Uint8Array;
}
interface Limits {
    readonly maxPacketLength: number;
    readonly maxReadLength: number;
    readonly maxWriteLength: number;
    readonly maxOpenHandles: number;
}
interface Attrs {
    readonly size?: bigint | undefined;
    readonly uid?: number | undefined;
    readonly gid?: number | undefined;
    readonly mode?: number | undefined;
    readonly atime?: Date | number | undefined;
    readonly mtime?: Date | number | undefined;
}
interface TransferOptions {
    readonly followSymlinks?: boolean | undefined;
    readonly concurrency?: number | undefined;
}
interface TransferContext {
    readonly isUpload: boolean;
    readonly localFs: FileSystem.FileSystem;
    readonly srcPath: Path.Path;
    readonly dstPath: Path.Path;
    readonly gate: Semaphore.Semaphore;
    readonly follow: boolean;
}
interface CopyContext {
    readonly session: Sftp;
    readonly path: Path.Path;
    readonly overwrite: boolean;
    readonly preserveTimestamps: boolean;
    readonly gate: Semaphore.Semaphore;
}

// --- [CONSTANTS] -----------------------------------------------------------------------

const maxUint32 = 0xff_ff_ff_ff;
const sftp = {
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
const openFlagTable = {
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

// --- [SERVICES] ------------------------------------------------------------------------

class Sftp {
    // --- [STATE]

    readonly extensions: Record.ReadonlyRecord<string, string>;
    private negotiatedLimits: Limits = sftp.defaultLimits;
    private readonly channel: SubsystemChannel;
    private readonly subject: string;
    private readonly path: Path.Path;
    private readonly writeLock = Semaphore.makeUnsafe(1);
    private readonly pending = new Map<number, Deferred.Deferred<Packet, SshError>>();
    private nextId = 1;
    private closed: Option.Option<SshError> = Option.none();

    get limits(): Limits {
        return this.negotiatedLimits;
    }

    // --- [CONSTRUCTORS]

    static readonly open = Effect.fn('Sftp.open')(function* (control: string, subject: string, options?: { readonly timeout?: Duration.Input | undefined }) {
        const timeout = options?.timeout ?? Duration.infinity;
        const [channel, path] = yield* Effect.all([Mux.subsystem(control, subject, 'sftp', { maxFrame: sftp.maxFrameHardCap, timeout }), Effect.provide(Path.Path, layerPosix)]);
        const handshake = Effect.gen(function* () {
            yield* channel.send(sftp.packet.init, sftp.version);
            const extensions = yield* Effect.fromResult(parseVersionFrame(yield* channel.nextFrame, subject));
            const session = new Sftp(channel, subject, path, extensions);
            const close = () => session.failAll(session.sessionClosed());
            yield* Effect.addFinalizer(close);
            yield* Effect.forever(session.dispatchOnce).pipe(Effect.catch(session.failAll), Effect.tapCause(Effect.logError), Effect.ensuring(Effect.suspend(close)), Effect.forkScoped);
            if (session.hasExt(sftp.ext.limits)) {
                session.negotiatedLimits = yield* session.rpcDecode(sftp.packet.extended, sftp.packet.extendedReply, 'malformed limits reply', readLimits, sftp.ext.limits).pipe(Effect.catchReason('SshError', 'Sftp', Function.constant(Effect.succeed(sftp.defaultLimits))));
            }
            return session;
        });
        return yield* Mux.withTimeout(handshake, subject, timeout);
    }, Mux.scoped);

    private constructor(channel: SubsystemChannel, subject: string, path: Path.Path, extensions: Record.ReadonlyRecord<string, string>) {
        this.channel = channel;
        this.subject = subject;
        this.path = path;
        this.extensions = extensions;
    }

    // --- [METHODS]

    readonly stat = (remotePath: string) => this.rpcDecode(sftp.packet.stat, sftp.packet.attrs, 'malformed attrs', readAttrs, remotePath);
    readonly lstat = (remotePath: string) => this.rpcDecode(sftp.packet.lstat, sftp.packet.attrs, 'malformed attrs', readAttrs, remotePath);
    readonly setStat = (remotePath: string, attrs: Attrs) => this.withAttrs(attrs, (encoded) => this.rpcOk(sftp.packet.setstat, remotePath, encoded));
    readonly realPath = (remotePath: string) => this.rpcDecode(sftp.packet.realpath, sftp.packet.name, 'malformed name reply', readFirstName, remotePath);
    readonly readLink = (remotePath: string) => this.rpcDecode(sftp.packet.readlink, sftp.packet.name, 'malformed name reply', readFirstName, remotePath);

    readonly open = (remotePath: string, flag: FileSystem.OpenFlag = 'r', attrs?: Attrs) =>
        Effect.map(this.openRaw(remotePath, openFlagTable[flag], attrs), (handle) => ({
            read: (offset: bigint, length: number) => this.readHandleChunk(handle, offset, length),
            write: (offset: bigint, data: Uint8Array) => this.writeHandleChunk(handle, offset, data),
            stat: this.rpcDecode(sftp.packet.fstat, sftp.packet.attrs, 'malformed attrs', readAttrs, handle),
            setStat: (nextAttrs: Attrs) => this.withAttrs(nextAttrs, (encoded) => this.rpcOk(sftp.packet.fsetstat, handle, encoded)),
            sync: this.requireExt(sftp.ext.fsync, () => this.rpcOk(sftp.packet.extended, sftp.ext.fsync, handle)),
        }));

    readonly readFile = Effect.fnUntraced(
        { self: this },
        function* (this: Sftp, remotePath: string) {
            const handle = yield* this.open(remotePath, 'r');
            const { size } = yield* handle.stat;
            if (ByteSize.isGreaterThan(size, ByteSize.gibibytes(2))) {
                return yield* SshError.of({ _tag: 'Protocol', detail: `file size ${ByteSize.format(size)} exceeds readFile limit` }, this.subject)();
            }
            const chunkSize = this.limits.maxReadLength;
            const total = ByteSize.toNumberUnsafe(size);
            const offsets = Array.makeBy(Math.ceil(total / chunkSize), (index) => ({ offset: BigInt(index) * BigInt(chunkSize), length: Math.min(chunkSize, total - index * chunkSize) }));
            const results = yield* Effect.forEach(offsets, ({ offset, length }) => handle.read(offset, length), { concurrency: sftp.pipelineConcurrency });
            const shortIndex = Array.findFirstIndex(Array.zip(results, offsets), ([part, { length }]) => Option.isNone(part) || part.value.length < length);
            const [prefix, resumeAt] = Option.match(shortIndex, {
                onNone: () => [results, ByteSize.toBigInt(size)] as const,
                onSome: (index) => [results.slice(0, index), BigInt(index) * BigInt(chunkSize)] as const,
            });
            const tail = yield* Stream.unfold(
                resumeAt,
                Effect.fnUntraced(function* (offset) {
                    const chunk = yield* handle.read(offset, chunkSize);
                    return Option.isNone(chunk) ? undefined : ([chunk.value, offset + BigInt(chunk.value.length)] as const);
                }),
            ).pipe(Stream.runCollect);
            return Bytes.concat([...Array.getSomes(prefix), ...tail]);
        },
        Effect.scoped,
    );

    readonly writeFile = Effect.fnUntraced(
        { self: this },
        function* (this: Sftp, remotePath: string, data: Uint8Array, options?: Parameters<FileSystem.FileSystem['writeFile']>[2]) {
            const flag = options?.flag ?? 'w';
            const handle = yield* this.openRaw(remotePath, openFlagTable[flag], { mode: options?.mode });
            if (data.length === 0) {
                return;
            }
            const isAppend = (openFlagTable[flag] & sftp.flags.append) !== 0;
            const baseOffset = isAppend ? ByteSize.toBigInt((yield* this.rpcDecode(sftp.packet.fstat, sftp.packet.attrs, 'malformed attrs', readAttrs, handle)).size) : 0n;
            yield* this.writeHandleChunk(handle, baseOffset, data, isAppend ? 1 : sftp.pipelineConcurrency);
        },
        Effect.scoped,
    );

    readonly readStream = Effect.fnUntraced(
        { self: this },
        function* (this: Sftp, remotePath: string, options?: { readonly offset?: bigint | undefined; readonly bytesToRead?: bigint | undefined; readonly chunkSize?: number | undefined }) {
            const startOffset = options?.offset ?? 0n;
            const remaining = options?.bytesToRead;
            const requestedChunk = options?.chunkSize ?? this.limits.maxReadLength;
            if (startOffset < 0n || (remaining !== undefined && remaining < 0n) || !Number.isInteger(requestedChunk) || requestedChunk <= 0) {
                return yield* SshError.of({ _tag: 'Protocol', detail: 'invalid readStream bounds' }, this.subject)();
            }
            const handle = yield* this.open(remotePath, 'r');
            const chunkSize = Math.min(requestedChunk, this.limits.maxReadLength);
            return Stream.unfold(
                { offset: startOffset, left: remaining },
                Effect.fnUntraced(function* ({ offset, left }) {
                    if (left !== undefined && left <= 0n) {
                        return;
                    }
                    const requestLen = left === undefined ? chunkSize : Number(Order.min(Order.BigInt)(left, BigInt(chunkSize)));
                    const data = yield* handle.read(offset, requestLen);
                    if (Option.isNone(data)) {
                        return;
                    }
                    return [data.value, { offset: offset + BigInt(data.value.length), left: left === undefined ? undefined : left - BigInt(data.value.length) }] as const;
                }),
            );
        },
        Stream.unwrap,
    );

    readonly writeSink = Effect.fnUntraced(
        { self: this },
        function* (this: Sftp, remotePath: string, options?: Parameters<FileSystem.FileSystem['writeFile']>[2]) {
            const flag = options?.flag ?? 'w';
            const handle = yield* this.open(remotePath, flag, { mode: options?.mode });
            const start = (openFlagTable[flag] & sftp.flags.append) === 0 ? 0n : ByteSize.toBigInt((yield* handle.stat).size);
            return Sink.foldArray(
                () => start,
                Function.constTrue,
                (offset, chunks: Array.NonEmptyReadonlyArray<Uint8Array>) => {
                    const payload = chunks.length === 1 ? Array.headNonEmpty(chunks) : Bytes.concat(chunks);
                    return Effect.as(handle.write(offset, payload), offset + BigInt(payload.length));
                },
            ).pipe(Sink.map(Function.constVoid));
        },
        Sink.unwrap,
    );

    readonly readDirectory = Effect.fnUntraced(
        { self: this },
        function* (this: Sftp, remotePath: string) {
            const handle = yield* this.openDirRaw(remotePath);
            return yield* Stream.paginate(
                undefined,
                Effect.fnUntraced({ self: this }, function* (this: Sftp) {
                    const batch = Option.flatten(yield* this.rpcOrEof(sftp.packet.readdir, sftp.packet.name, 'malformed readdir reply', readDirBatch, handle));
                    return Option.isNone(batch) ? ([[], Option.none()] as const) : ([batch.value, Option.some(undefined)] as const);
                }),
            ).pipe(Stream.runCollect);
        },
        Effect.scoped,
    );

    readonly makeDirectory = Effect.fnUntraced({ self: this }, function* (this: Sftp, remotePath: string, options?: Parameters<FileSystem.FileSystem['makeDirectory']>[1]): Effect.fn.Return<void, SshError> {
        const makeSingle = (target: string) => this.withAttrs({ mode: options?.mode }, (encoded) => this.rpcOk(sftp.packet.mkdir, target, encoded).pipe(this.refineExistsFailure(target)));
        if (options?.recursive !== true) {
            return yield* makeSingle(remotePath);
        }
        const existing = yield* catchMissing(this.stat(remotePath));
        if (Option.isSome(existing)) {
            if (existing.value.type === 'Directory') {
                return;
            }
            return yield* SshError.of({ _tag: 'Sftp', code: SshError.sftpStatus.alreadyExists, detail: `already exists: ${remotePath}` }, this.subject)();
        }
        const parent = this.path.dirname(remotePath);
        if (parent !== remotePath && parent !== '.') {
            yield* this.makeDirectory(parent, options);
        }
        yield* makeSingle(remotePath).pipe(
            Effect.catchReason(
                'SshError',
                'Sftp',
                Effect.fnUntraced({ self: this }, function* (this: Sftp, _reason, error) {
                    const after = yield* probeSftp(this.stat(remotePath));
                    if (Option.isNone(after) || after.value.type !== 'Directory') {
                        return yield* error;
                    }
                }),
            ),
        );
    });

    readonly remove = (remotePath: string, options?: Parameters<FileSystem.FileSystem['remove']>[1]) => {
        const force = options?.force === true;
        const recursive = options?.recursive === true;
        const gate = Semaphore.makeUnsafe(gateLimit(this.limits.maxOpenHandles, 8));
        const ignoreMissing = (effect: Effect.Effect<void, SshError>) => (force ? Effect.catchReason(effect, 'SshError', 'Sftp', (reason, error) => (isMissingCode(reason.code) ? Effect.void : error)) : effect);
        const walk = Effect.fnUntraced({ self: this }, function* (this: Sftp, target: string): Effect.fn.Return<void, SshError> {
            const statResult = yield* Effect.result(this.lstat(target));
            if (Result.isFailure(statResult)) {
                const { failure } = statResult;
                if (force && SshError.fields.reason.guards.Sftp(failure.reason) && isMissingCode(failure.reason.code)) {
                    return;
                }
                return yield* failure;
            }
            if (statResult.success.type !== 'Directory') {
                return yield* this.rpcOk(sftp.packet.remove, target).pipe(ignoreMissing);
            }
            if (recursive) {
                const children = yield* gate.withPermit(this.readDirectory(target)).pipe(Effect.catchReason('SshError', 'Sftp', (reason, error) => (force && isMissingCode(reason.code) ? Effect.succeed([]) : error)));
                yield* Effect.forEach(children, ({ name }) => walk(this.path.join(target, name)), { concurrency: 'unbounded', discard: true });
            }
            yield* this.rpcOk(sftp.packet.rmdir, target).pipe(
                ignoreMissing,
                Effect.catchReason(
                    'SshError',
                    'Sftp',
                    Effect.fnUntraced({ self: this }, function* (this: Sftp, reason, error) {
                        if (!recursive && reason.code === SshError.sftpStatus.failure) {
                            const entries = yield* probeSftp(this.readDirectory(target));
                            if (Option.exists(entries, Array.isReadonlyArrayNonEmpty)) {
                                return yield* SshError.of({ _tag: 'Sftp', code: SshError.sftpStatus.dirNotEmpty, detail: `directory not empty: ${target}` }, this.subject)();
                            }
                        }
                        return yield* error;
                    }),
                ),
            );
        });
        return walk(remotePath);
    };

    readonly rename = (oldPath: string, newPath: string) => (this.hasExt(sftp.ext.posixRename) ? this.rpcOk(sftp.packet.extended, sftp.ext.posixRename, oldPath, newPath) : this.rpcOk(sftp.packet.rename, oldPath, newPath));
    readonly symlink = (target: string, linkPath: string) => this.rpcOk(sftp.packet.symlink, target, linkPath).pipe(this.refineExistsFailure(linkPath));
    readonly hardlink = (oldPath: string, newPath: string) => this.requireExt(sftp.ext.hardlink, () => this.rpcOk(sftp.packet.extended, sftp.ext.hardlink, oldPath, newPath).pipe(this.refineExistsFailure(newPath)));

    readonly copyRemote = Effect.fnUntraced(
        { self: this },
        function* (this: Sftp, fromPath: string, toPath: string): Effect.fn.Return<void, SshError, Scope.Scope> {
            const info = yield* this.stat(fromPath);
            if (info.type !== 'File') {
                return yield* SshError.of({ _tag: 'Sftp', code: info.type === 'Directory' ? SshError.sftpStatus.fileIsDirectory : SshError.sftpStatus.opUnsupported, detail: `cannot copy ${info.type}: ${fromPath}` }, this.subject)();
            }
            const [canonicalFrom, canonicalTo] = yield* Effect.all([this.realPath(fromPath), catchMissing(this.realPath(toPath))], { concurrency: 'unbounded' });
            if (Option.contains(canonicalTo, canonicalFrom)) {
                return;
            }
            const mode = info.mode === 0 ? undefined : info.mode & 0o777;
            if (this.hasExt(sftp.ext.copyData)) {
                const [srcHandle, dstHandle] = yield* Effect.all([this.openRaw(fromPath, sftp.flags.read), this.openRaw(toPath, openFlagTable.w, { mode })]);
                return yield* this.rpcOk(sftp.packet.extended, sftp.ext.copyData, srcHandle, 0n, 0n, dstHandle, 0n);
            }
            yield* Stream.run(this.readStream(fromPath), this.writeSink(toPath, { mode }));
        },
        Effect.scoped,
    );

    readonly statvfs = (remotePath: string) => this.requireExt(sftp.ext.statvfs, () => this.rpcDecode(sftp.packet.extended, sftp.packet.extendedReply, 'malformed statvfs reply', readStatVfs, sftp.ext.statvfs, remotePath), '2');
    readonly upload = Effect.fn('Sftp.upload')((localPath: string, remotePath: string, options?: TransferOptions) => this.transfer(true, localPath, remotePath, options));
    readonly download = Effect.fn('Sftp.download')((remotePath: string, localPath: string, options?: TransferOptions) => this.transfer(false, remotePath, localPath, options));

    readonly toFileSystem = (): FileSystem.FileSystem => {
        const tempTarget = Effect.fnUntraced({ self: this }, function* (this: Sftp, options?: { readonly directory?: string | undefined; readonly prefix?: string | undefined; readonly suffix?: string | undefined }) {
            const random = yield* Effect.serviceOption(SecureRandom.SecureRandom);
            const token = Option.isSome(random) ? yield* random.value.uuidV7() : SecureRandom.uuidV7Unsafe();
            return this.path.join(options?.directory ?? '/tmp', `${options?.prefix ?? 'sftp-'}${token}${options?.suffix ?? ''}`);
        });
        const makeTempDir = (options?: Parameters<FileSystem.FileSystem['makeTempDirectory']>[0]) => Effect.tap(tempTarget(options), (target) => this.makeDirectory(target, { mode: 0o700 }).pipe(mapFsError('makeTempDirectory', target)));
        const makeTempFile = (options?: Parameters<FileSystem.FileSystem['makeTempFile']>[0]) => Effect.tap(tempTarget(options), (target) => Effect.scoped(this.openRaw(target, openFlagTable.wx, { mode: 0o600 })).pipe(mapFsError('makeTempFile', target)));
        return FileSystem.make({
            access: Effect.fnUntraced(
                { self: this },
                function* (this: Sftp, remotePath, options) {
                    const info = yield* this.stat(remotePath);
                    const wantRead = options?.readable === true;
                    const wantWrite = options?.writable === true;
                    if (!wantRead && !wantWrite) {
                        return;
                    }
                    if (info.type !== 'Directory') {
                        return yield* Effect.scoped(this.openRaw(remotePath, (wantRead ? sftp.flags.read : 0) | (wantWrite ? sftp.flags.write : 0))).pipe(Effect.asVoid);
                    }
                    if (wantRead) {
                        yield* Effect.scoped(this.openDirRaw(remotePath));
                    }
                    if (wantWrite && info.mode !== 0 && (info.mode & 0o222) === 0) {
                        return yield* SshError.of({ _tag: 'Sftp', code: SshError.sftpStatus.permissionDenied, detail: `directory not writable: ${remotePath}` }, this.subject)();
                    }
                },
                (effect, remotePath) => mapFsError('access', remotePath)(effect),
            ),
            copy: Effect.fnUntraced({ self: this }, function* (this: Sftp, fromPath, toPath, options) {
                const info = yield* this.lstat(fromPath).pipe(mapFsError('copy', fromPath));
                if (info.type === 'Directory') {
                    const source = yield* this.realPath(fromPath).pipe(mapFsError('copy', fromPath));
                    const target = yield* this.resolveCanonicalTarget(toPath).pipe(mapFsError('copy', toPath));
                    if (Option.isSome(this.path.resolveWithin(source, this.path.relative(source, target)))) {
                        return yield* PlatformError.badArgument({ module: 'FileSystem', method: 'copy', description: `cannot copy directory into itself: ${fromPath} -> ${toPath}` });
                    }
                }
                const copyPermits = Math.max(1, Math.floor(gateLimit(this.limits.maxOpenHandles, 8) / 2));
                yield* copyRemoteTree({ session: this, path: this.path, overwrite: options?.overwrite ?? false, preserveTimestamps: options?.preserveTimestamps ?? false, gate: Semaphore.makeUnsafe(copyPermits) }, fromPath, toPath, info);
            }),
            copyFile: (fromPath, toPath) => this.copyRemote(fromPath, toPath).pipe(mapFsError('copyFile', fromPath)),
            chmod: (remotePath, mode) => this.setStat(remotePath, { mode }).pipe(mapFsError('chmod', remotePath)),
            chown: (remotePath, uid, gid) => this.setStat(remotePath, { uid, gid }).pipe(mapFsError('chown', remotePath)),
            link: (fromPath, toPath) => this.hardlink(fromPath, toPath).pipe(mapFsError('link', fromPath)),
            lstat: (remotePath) => this.lstat(remotePath).pipe(mapFsError('lstat', remotePath)),
            makeDirectory: (remotePath, options) => this.makeDirectory(remotePath, options).pipe(mapFsError('makeDirectory', remotePath)),
            makeTempDirectory: makeTempDir,
            makeTempDirectoryScoped: (options) => Effect.acquireRelease(makeTempDir(options), (dir) => Effect.ignore(this.remove(dir, { recursive: true, force: true }))),
            makeTempFile,
            makeTempFileScoped: (options) => Effect.acquireRelease(makeTempFile(options), (file) => Effect.ignore(this.remove(file, { force: true }))),
            open: (remotePath, options) => (options?.noFollow === true ? PlatformError.badArgument({ module: 'FileSystem', method: 'open', description: 'SFTP does not support noFollow' }) : buildFileHandle(this, remotePath, options?.flag ?? 'r', options?.mode)),
            readDirectory: (remotePath, options) => (options?.recursive === true ? listRecursive(this, this.path, remotePath, '') : Effect.map(this.readDirectory(remotePath).pipe(mapFsError('readDirectory', remotePath)), Array.map(Struct.get('name')))),
            readDirectoryEntries: (remotePath) => Effect.map(this.readDirectory(remotePath).pipe(mapFsError('readDirectoryEntries', remotePath)), (entries) => entries.map(({ name, info }) => ({ name, type: info.type }))),
            readFile: (remotePath) => this.readFile(remotePath).pipe(mapFsError('readFile', remotePath)),
            readLink: (remotePath) =>
                this.readLink(remotePath).pipe(
                    Effect.mapError((error) =>
                        SshError.fields.reason.guards.Sftp(error.reason) && error.reason.code === SshError.sftpStatus.badMessage
                            ? PlatformError.systemError({ _tag: 'Unknown', module: 'FileSystem', method: 'readLink', pathOrDescriptor: remotePath, description: error.message, cause: error })
                            : error.toPlatformError('FileSystem', 'readLink', remotePath),
                    ),
                ),
            realPath: (remotePath) => this.realPath(remotePath).pipe(mapFsError('realPath', remotePath)),
            remove: (remotePath, options) => this.remove(remotePath, options).pipe(mapFsError('remove', remotePath)),
            rename: (oldPath, newPath) => this.rename(oldPath, newPath).pipe(mapFsError('rename', oldPath)),
            stat: (remotePath) => this.stat(remotePath).pipe(mapFsError('stat', remotePath)),
            symlink: (fromPath, toPath) => this.symlink(fromPath, toPath).pipe(mapFsError('symlink', fromPath)),
            truncate: (remotePath, length) => Effect.fromResult(parseTruncateSize(length)).pipe(Effect.flatMap((size) => this.setStat(remotePath, { size }).pipe(mapFsError('truncate', remotePath)))),
            utimes: (remotePath, atime, mtime) => this.setStat(remotePath, { atime, mtime }).pipe(mapFsError('utimes', remotePath)),
            watch: () => Stream.fail(PlatformError.badArgument({ module: 'FileSystem', method: 'watch', description: 'SFTP does not support file watching' })),
            writeFile: (remotePath, data, options) => this.writeFile(remotePath, data, options).pipe(mapFsError('writeFile', remotePath)),
        });
    };

    // --- [PROTOCOL]

    private sessionClosed() {
        return SshError.of({ _tag: 'Unreachable', output: 'sftp session closed' }, this.subject)();
    }

    private deletePending(id: number, deferred: Deferred.Deferred<Packet, SshError>) {
        return Effect.sync(() => {
            if (this.pending.get(id) === deferred) {
                this.pending.delete(id);
            }
        });
    }

    private readonly failAll = Effect.fnUntraced({ self: this }, function* (this: Sftp, error: SshError) {
        if (Option.isNone(this.closed)) {
            this.closed = Option.some(error);
        }
        const waiters = this.pending.values().toArray();
        this.pending.clear();
        yield* Effect.forEach(waiters, Deferred.fail(error), { discard: true });
    });

    private readonly sendRequest = Effect.fnUntraced({ self: this }, function* (this: Sftp, type: number, deferred: Deferred.Deferred<Packet, SshError>, args: readonly SendArg[]) {
        if (Option.isSome(this.closed)) {
            return yield* this.closed.value;
        }
        if (this.pending.size >= maxUint32) {
            return yield* SshError.of({ _tag: 'Protocol', detail: 'sftp request id space exhausted' }, this.subject)();
        }
        let id = this.nextId;
        while (this.pending.has(id)) {
            id = (id + 1) >>> 0 || 1;
        }
        this.nextId = (id + 1) >>> 0 || 1;
        this.pending.set(id, deferred);
        yield* this.channel.send(type, id, ...args).pipe(
            Effect.tapError(this.failAll),
            Effect.tapDefect(() => this.failAll(this.sessionClosed())),
            Effect.onInterrupt(() => this.failAll(this.sessionClosed())),
        );
        return id;
    });

    private rpc(type: number, ...args: readonly SendArg[]): Effect.Effect<Packet, SshError> {
        return Effect.uninterruptibleMask(
            Effect.fnUntraced({ self: this }, function* (this: Sftp, restore) {
                const deferred = Deferred.makeUnsafe<Packet, SshError>();
                const id = yield* restore(this.writeLock.withPermit(this.sendRequest(type, deferred, args)));
                return yield* restore(Deferred.await(deferred)).pipe(Effect.ensuring(this.deletePending(id, deferred)));
            }),
        );
    }

    private readonly dispatchOnce = Effect.gen({ self: this }, function* () {
        const frame = yield* this.channel.nextFrame;
        const type = frame[0] ?? 0;
        const payload = frame.subarray(1);
        if (payload.length < 4) {
            return yield* SshError.of({ _tag: 'Protocol', detail: `sftp packet ${type} missing id` }, this.subject)();
        }
        const id = new SshReader(payload).readUint32();
        const waiter = this.pending.get(id);
        if (waiter !== undefined) {
            this.pending.delete(id);
            yield* Deferred.succeed(waiter, { type, payload: payload.subarray(4) });
        }
    });

    private hasExt(name: string, version = '1') {
        return this.extensions[name] === version;
    }

    private requireExt<A>(name: string, effect: () => Effect.Effect<A, SshError>, version = '1'): Effect.Effect<A, SshError> {
        return this.hasExt(name, version) ? effect() : SshError.of({ _tag: 'Sftp', code: SshError.sftpStatus.opUnsupported, detail: `${name} unsupported` }, this.subject)();
    }

    private rpcDecode<A>(type: number, expected: number, detail: string, decode: (reader: SshReader) => A, ...args: readonly SendArg[]): Effect.Effect<A, SshError> {
        return Effect.gen({ self: this }, function* () {
            const packet = yield* this.rpc(type, ...args);
            if (packet.type === expected) {
                return yield* Effect.fromResult(Result.try({ try: () => decode(new SshReader(packet.payload)), catch: SshError.of({ _tag: 'Protocol', detail }, this.subject) }));
            }
            if (packet.type === sftp.packet.status) {
                const { code, detail: message } = yield* Effect.fromResult(Result.try({ try: () => readStatus(new SshReader(packet.payload)), catch: SshError.of({ _tag: 'Protocol', detail: 'malformed sftp status' }, this.subject) }));
                return yield* SshError.of({ _tag: 'Sftp', code, detail: message }, this.subject)();
            }
            return yield* SshError.of({ _tag: 'Protocol', detail: `expected ${expected}, got ${packet.type}` }, this.subject)();
        });
    }

    private rpcOk(type: number, ...args: readonly SendArg[]): Effect.Effect<void, SshError> {
        return this.rpcDecode(type, sftp.packet.status, 'malformed sftp status', readStatus, ...args).pipe(
            Effect.filterOrFail(
                ({ code }) => code === SshError.sftpStatus.ok,
                ({ code, detail }) => SshError.of({ _tag: 'Sftp', code, detail }, this.subject)(),
            ),
            Effect.asVoid,
        );
    }

    private rpcOrEof<A>(type: number, expected: number, detail: string, decode: (reader: SshReader) => A, ...args: readonly SendArg[]): Effect.Effect<Option.Option<A>, SshError> {
        return this.rpcDecode(type, expected, detail, decode, ...args).pipe(
            Effect.asSome,
            Effect.catchReason('SshError', 'Sftp', (reason, error) => (reason.code === SshError.sftpStatus.eof ? Effect.succeedNone : error)),
        );
    }

    private withAttrs<A, R = never>(attrs: Attrs | undefined, send: (encoded: { readonly raw: Uint8Array }) => Effect.Effect<A, SshError, R>): Effect.Effect<A, SshError, R> {
        return Effect.gen({ self: this }, function* () {
            return yield* send(yield* Effect.fromResult(encodeAttrs(attrs, this.subject)));
        });
    }

    private refineExistsFailure(remotePath: string) {
        return <A, R>(effect: Effect.Effect<A, SshError, R>): Effect.Effect<A, SshError, R> =>
            Effect.catchReason(
                effect,
                'SshError',
                'Sftp',
                Effect.fnUntraced({ self: this }, function* (this: Sftp, reason, error) {
                    if (reason.code === SshError.sftpStatus.failure && Option.isSome(yield* probeSftp(this.lstat(remotePath)))) {
                        return yield* SshError.of({ _tag: 'Sftp', code: SshError.sftpStatus.alreadyExists, detail: `already exists: ${remotePath}` }, this.subject)();
                    }
                    return yield* error;
                }),
            );
    }

    private openRaw(remotePath: string, flags: number, attrs?: Attrs) {
        const refine = (flags & sftp.flags.excl) === 0 ? Function.identity : this.refineExistsFailure(remotePath);
        return Effect.acquireRelease(
            this.withAttrs(attrs, (encoded) => this.rpcDecode(sftp.packet.open, sftp.packet.handle, 'malformed handle', Mux.readLengthBytes, remotePath, flags, encoded).pipe(refine)),
            (handle) => Effect.ignore(this.rpcOk(sftp.packet.close, handle)),
        );
    }

    private openDirRaw(remotePath: string) {
        return Effect.acquireRelease(this.rpcDecode(sftp.packet.opendir, sftp.packet.handle, 'malformed handle', Mux.readLengthBytes, remotePath), (handle) => Effect.ignore(this.rpcOk(sftp.packet.close, handle)));
    }

    private readHandleChunk(handle: Uint8Array, offset: bigint, length: number): Effect.Effect<Option.Option<Uint8Array>, SshError> {
        if (offset < 0n || !Number.isInteger(length) || length < 0) {
            return SshError.of({ _tag: 'Protocol', detail: `invalid read offset/length (${offset}, ${length})` }, this.subject)();
        }
        if (length === 0) {
            return Effect.succeedNone;
        }
        const requested = Math.min(length, this.limits.maxReadLength);
        return this.rpcOrEof(sftp.packet.read, sftp.packet.data, 'malformed data reply', Mux.readLengthBytes, handle, offset, requested).pipe(Effect.map(Option.flatMap((bytes) => (bytes.length === 0 ? Option.none() : Option.some(bytes.length > requested ? bytes.subarray(0, requested) : bytes)))));
    }

    private writeHandleChunk(handle: Uint8Array, offset: bigint, data: Uint8Array, concurrency = 1): Effect.Effect<void, SshError> {
        if (offset < 0n) {
            return SshError.of({ _tag: 'Protocol', detail: `invalid write offset ${offset}` }, this.subject)();
        }
        const maxChunk = this.limits.maxWriteLength;
        if (data.length <= maxChunk) {
            return data.length === 0 ? Effect.void : this.rpcOk(sftp.packet.write, handle, offset, data);
        }
        return Effect.forEach(
            Array.makeBy(Math.ceil(data.length / maxChunk), (index) => index * maxChunk),
            (written) => this.rpcOk(sftp.packet.write, handle, offset + BigInt(written), data.subarray(written, written + maxChunk)),
            { concurrency, discard: true },
        );
    }

    private readonly resolveCanonicalTarget = Effect.fnUntraced({ self: this }, function* (this: Sftp, targetPath: string): Effect.fn.Return<string, SshError> {
        let probe = this.path.isAbsolute(targetPath) ? this.path.normalize(targetPath) : this.path.resolve(yield* this.realPath('.'), targetPath);
        const tail: string[] = [];
        for (;;) {
            const resolved = yield* catchMissing(this.realPath(probe));
            if (Option.isSome(resolved)) {
                return tail.length === 0 ? resolved.value : this.path.join(resolved.value, ...tail.toReversed());
            }
            const parent = this.path.dirname(probe);
            if (parent === probe) {
                return tail.length === 0 ? probe : this.path.join(probe, ...tail.toReversed());
            }
            tail.push(this.path.basename(probe));
            probe = parent;
        }
    });

    private readonly transferNode = Effect.fnUntraced({ self: this }, function* (this: Sftp, ctx: TransferContext, from: string, to: string, ancestors: HashSet.HashSet<string>): Effect.fn.Return<void, SshError | PlatformError.PlatformError> {
        const srcFs = ctx.isUpload ? ctx.localFs : this;
        const dstFs = ctx.isUpload ? this : ctx.localFs;
        const info = yield* ctx.follow ? srcFs.stat(from) : srcFs.lstat(from);
        if (info.type === 'SymbolicLink') {
            const target = yield* srcFs.readLink(from);
            yield* dstFs.remove(to, { force: true });
            return yield* dstFs.symlink(target, to);
        }
        if (info.type === 'Directory') {
            let key = Option.none<string>();
            if (ctx.follow && ctx.isUpload) {
                key = Option.map(info.ino, (ino) => `${info.dev}:${ino}`);
            } else if (ctx.follow) {
                key = Option.some(yield* this.realPath(from));
            }
            if (Option.isSome(key) && HashSet.has(ancestors, key.value)) {
                return yield* SshError.of({ _tag: 'Protocol', detail: `symlink cycle at ${from}` }, this.subject)();
            }
            const nextAncestors = Option.isSome(key) ? HashSet.add(ancestors, key.value) : ancestors;
            const finalMode = effectiveMode(info.mode, 0o755);
            yield* dstFs.makeDirectory(to, { recursive: true, mode: finalMode | 0o700 });
            const entries = ctx.isUpload ? yield* ctx.localFs.readDirectory(from) : Array.map(yield* ctx.gate.withPermit(this.readDirectory(from)), Struct.get('name'));
            yield* Effect.forEach(entries, (entry) => this.transferNode(ctx, ctx.srcPath.join(from, entry), ctx.dstPath.join(to, entry), nextAncestors), { concurrency: 'unbounded', discard: true });
            if ((finalMode & 0o700) !== 0o700) {
                yield* ctx.isUpload ? this.setStat(to, { mode: finalMode }) : ctx.localFs.chmod(to, finalMode);
            }
            return;
        }
        if (info.type !== 'File') {
            return yield* SshError.of({ _tag: 'Sftp', code: SshError.sftpStatus.opUnsupported, detail: `cannot ${ctx.isUpload ? 'upload' : 'download'} ${info.type}: ${from}` }, this.subject)();
        }
        const existingDst = ctx.isUpload ? yield* catchMissing(this.lstat(to)) : yield* Effect.option(ctx.localFs.lstat(to));
        if (Option.isSome(existingDst) && existingDst.value.type === 'SymbolicLink') {
            yield* dstFs.remove(to, { force: true });
        }
        const fileMode = effectiveMode(info.mode, 0o644);
        yield* ctx.gate.withPermit(ctx.isUpload ? Stream.run(ctx.localFs.stream(from), this.writeSink(to, { mode: fileMode })) : Stream.run(this.readStream(from), ctx.localFs.sink(to, { mode: fileMode })));
    });

    private readonly transfer = Effect.fnUntraced({ self: this }, function* (this: Sftp, isUpload: boolean, src: string, dst: string, options?: TransferOptions) {
        yield* Effect.annotateCurrentSpan(ATTR_SERVER_ADDRESS, this.subject);
        const [localFs, localPath] = yield* Effect.all([FileSystem.FileSystem, Path.Path]);
        const ctx: TransferContext = {
            isUpload,
            localFs,
            srcPath: isUpload ? localPath : this.path,
            dstPath: isUpload ? this.path : localPath,
            gate: Semaphore.makeUnsafe(gateLimit(this.limits.maxOpenHandles, options?.concurrency ?? 4)),
            follow: options?.followSymlinks ?? true,
        };
        yield* this.transferNode(ctx, isUpload ? localPath.resolve(src) : src, isUpload ? dst : localPath.resolve(dst), HashSet.empty());
    });
}

// --- [OPERATIONS] ----------------------------------------------------------------------

// --- [WIRE]

const readStatus = (reader: SshReader) => ({ code: reader.readUint32(), detail: reader.remaining() > 0 ? reader.readString() : '' });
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
    if (attrs === undefined) {
        return Result.succeed({ raw: Uint8Array.of(0, 0, 0, 0) });
    }
    const hasUidGid = attrs.uid !== undefined || attrs.gid !== undefined;
    const rawAtime = attrs.atime ?? attrs.mtime;
    const rawMtime = attrs.mtime ?? attrs.atime;
    const mask = (attrs.size === undefined ? 0 : sftp.attr.size) | (hasUidGid ? sftp.attr.uidgid : 0) | (attrs.mode === undefined ? 0 : sftp.attr.permissions) | (rawAtime !== undefined && rawMtime !== undefined ? sftp.attr.acmodtime : 0);
    if (mask === 0) {
        return Result.succeed({ raw: Uint8Array.of(0, 0, 0, 0) });
    }
    const writer = new SshWriter();
    writer.writeUint32(mask);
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
    if (rawAtime !== undefined && rawMtime !== undefined) {
        const times = Option.all([toUnixSeconds(rawAtime), toUnixSeconds(rawMtime)]);
        if (Option.isNone(times)) {
            return Result.fail(SshError.of({ _tag: 'Sftp', code: SshError.sftpStatus.invalidParameter, detail: 'invalid timestamp' }, subject)());
        }
        writer.writeUint32(times.value[0]);
        writer.writeUint32(times.value[1]);
    }
    return Result.succeed({ raw: writer.toUint8Array() });
};
const readAttrs = (reader: SshReader): FileSystem.File.Info => {
    const mask = reader.readUint32();
    const size = (mask & sftp.attr.size) === 0 ? 0n : reader.readUint64();
    const [uid, gid] = (mask & sftp.attr.uidgid) === 0 ? ([Option.none<number>(), Option.none<number>()] as const) : ([Option.some(reader.readUint32()), Option.some(reader.readUint32())] as const);
    const mode = (mask & sftp.attr.permissions) === 0 ? 0 : reader.readUint32();
    const [atime, mtime] = (mask & sftp.attr.acmodtime) === 0 ? ([Option.none<Date>(), Option.none<Date>()] as const) : ([DateTime.fromEpochSeconds(reader.readUint32()).pipe(DateTime.toDateUtc, Option.some), DateTime.fromEpochSeconds(reader.readUint32()).pipe(DateTime.toDateUtc, Option.some)] as const);
    if ((mask & sftp.attr.extended) !== 0) {
        const count = reader.readUint32();
        for (let index = 0; index < count; index += 1) {
            Mux.readLengthBytes(reader);
            Mux.readLengthBytes(reader);
        }
    }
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
const readFirstName = (reader: SshReader) => {
    if (reader.readUint32() < 1) {
        throw new Error('empty name reply');
    }
    return reader.readString();
};
const readDirBatch = (reader: SshReader) => {
    const totalCount = reader.readUint32();
    return totalCount === 0 ? Option.none() : Option.some(Array.makeBy(totalCount, () => ({ name: reader.readString(), longname: reader.readString(), info: readAttrs(reader) })).filter(({ name }) => name !== '.' && name !== '..'));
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
    } as const;
    if (reader.remaining() !== 0) {
        throw new Error(`trailing statvfs bytes ${reader.remaining()}`);
    }
    return stats;
};
const clampLimit = (value: bigint, fallback: number, min: number, max: number) => (value <= 0n ? fallback : Number(Order.clamp(Order.BigInt)(value, { minimum: BigInt(min), maximum: BigInt(max) })));
const readLimits = (reader: SshReader): Limits => {
    const maxPacketLength = clampLimit(reader.readUint64(), sftp.defaultLimits.maxPacketLength, 32 * 1024, sftp.maxFrameHardCap);
    const maxPayload = Order.clamp(Order.Number)(maxPacketLength - 1024, { minimum: 1024, maximum: 256 * 1024 });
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
            return Record.fromEntries(Array.unfold(reader, (r) => (r.remaining() > 0 ? Option.some([[r.readString(), r.readString()] as const, r] as const) : Option.none())));
        },
        catch: SshError.of({ _tag: 'Protocol', detail: 'malformed sftp version' }, subject),
    });

// --- [FILESYSTEM]

const gateLimit = (maxOpenHandles: number, cap: number) => Order.clamp(Order.Number)(cap, { minimum: 1, maximum: Math.max(1, maxOpenHandles - 2) });
const effectiveMode = (mode: number, fallback: number) => (mode === 0 ? fallback : mode & 0o777);
const mapFsError = (method: string, path?: string) => Effect.mapError((error: SshError) => error.toPlatformError('FileSystem', method, path));
const parseTruncateSize = (length = 0): Result.Result<bigint, PlatformError.PlatformError> => (Number.isInteger(length) && length >= 0 ? Result.succeed(BigInt(length)) : Result.fail(PlatformError.badArgument({ module: 'FileSystem', method: 'truncate', description: `invalid truncate length: ${length}` })));
const buildFileHandle = Effect.fnUntraced(function* (session: Sftp, remotePath: string, flag: FileSystem.OpenFlag, mode: number | undefined): Effect.fn.Return<FileSystem.File, PlatformError.PlatformError, Scope.Scope> {
    const isAppend = (openFlagTable[flag] & sftp.flags.append) !== 0;
    const handle = yield* session.open(remotePath, flag, { mode }).pipe(mapFsError('open', remotePath));
    const cursor = SynchronizedRef.makeUnsafe(0n);
    const readRange = (size: number, position: bigint | undefined, method: 'read' | 'readAlloc'): Effect.Effect<Option.Option<Uint8Array>, PlatformError.PlatformError> => {
        if (position !== undefined && position < 0n) {
            return PlatformError.badArgument({ module: 'FileSystem', method, description: `negative position: ${position}` });
        }
        if (size === 0) {
            return Effect.succeedNone;
        }
        if (position !== undefined) {
            return handle.read(position, size).pipe(mapFsError(method, remotePath));
        }
        return SynchronizedRef.modifyEffect(
            cursor,
            Effect.fnUntraced(function* (pos) {
                const data = yield* handle.read(pos, size).pipe(mapFsError(method, remotePath));
                return [data, Option.isSome(data) ? pos + BigInt(data.value.length) : pos];
            }),
        );
    };
    const writeWithMethod = (buffer: Uint8Array, method: 'write' | 'writeAll'): Effect.Effect<number, PlatformError.PlatformError> => {
        if (buffer.length === 0) {
            return Effect.succeed(0);
        }
        return SynchronizedRef.modifyEffect(
            cursor,
            Effect.fnUntraced(function* (current) {
                const pos = isAppend ? ByteSize.toBigInt((yield* handle.stat.pipe(mapFsError(method, remotePath))).size) : current;
                yield* handle.write(pos, buffer).pipe(mapFsError(method, remotePath));
                return [buffer.length, isAppend ? current : pos + BigInt(buffer.length)];
            }),
        );
    };
    return {
        [FileSystem.FileTypeId]: FileSystem.FileTypeId,
        stat: handle.stat.pipe(mapFsError('stat', remotePath)),
        seek: (offset, from) =>
            SynchronizedRef.updateAndGetEffect(cursor, (current) => {
                const target = (from === 'start' ? 0n : current) + offset;
                return target < 0n ? PlatformError.badArgument({ module: 'FileSystem', method: 'seek', description: `seek before start: ${target}` }) : Effect.succeed(target);
            }),
        sync: handle.sync.pipe(mapFsError('sync', remotePath)),
        read: Effect.fnUntraced(function* (buffer, readOptions) {
            const data = yield* readRange(buffer.length, readOptions?.position, 'read');
            if (Option.isNone(data)) {
                return 0;
            }
            const count = Math.min(buffer.length, data.value.length);
            buffer.set(data.value.subarray(0, count));
            return count;
        }),
        readAlloc: (size, readOptions) => (!Number.isInteger(size) || size < 0 ? PlatformError.badArgument({ module: 'FileSystem', method: 'readAlloc', description: `invalid size: ${size}` }) : readRange(size, readOptions?.position, 'readAlloc')),
        truncate: (length) => {
            const parsed = parseTruncateSize(length);
            if (Result.isFailure(parsed)) {
                return parsed.failure;
            }
            const size = parsed.success;
            return SynchronizedRef.updateEffect(cursor, (pos) => Effect.as(handle.setStat({ size }).pipe(mapFsError('truncate', remotePath)), isAppend ? pos : Order.min(Order.BigInt)(pos, size)));
        },
        write: (buffer) => writeWithMethod(buffer, 'write'),
        writeAll: (buffer) => Effect.asVoid(writeWithMethod(buffer, 'writeAll')),
    };
});
const applyTimestamps = (session: Sftp, target: string, info: FileSystem.File.Info) => Option.map(info.mtime, (mtime) => session.setStat(target, { atime: Option.getOrElse(info.atime, () => mtime), mtime }).pipe(mapFsError('copy', target))).pipe(Effect.transposeOption, Effect.asVoid);
const copyRemoteTree = Effect.fnUntraced(function* (ctx: CopyContext, fromPath: string, toPath: string, initialInfo?: FileSystem.File.Info): Effect.fn.Return<void, PlatformError.PlatformError> {
    const { session, path, overwrite, preserveTimestamps, gate } = ctx;
    const info = initialInfo ?? (yield* session.lstat(fromPath).pipe(mapFsError('copy', fromPath)));
    const existingDest = yield* catchMissing(session.lstat(toPath)).pipe(mapFsError('copy', toPath));
    if (!overwrite && Option.isSome(existingDest)) {
        return yield* PlatformError.systemError({ _tag: 'AlreadyExists', module: 'FileSystem', method: 'copy', pathOrDescriptor: toPath });
    }
    if (info.type === 'SymbolicLink') {
        const target = yield* session.readLink(fromPath).pipe(mapFsError('copy', fromPath));
        if (overwrite && Option.isSome(existingDest)) {
            yield* session.remove(toPath, { force: true }).pipe(mapFsError('copy', toPath));
        }
        return yield* session.symlink(target, toPath).pipe(mapFsError('copy', toPath));
    }
    if (info.type === 'Directory') {
        const finalMode = effectiveMode(info.mode, 0o755);
        yield* session.makeDirectory(toPath, { recursive: true, mode: finalMode | 0o700 }).pipe(mapFsError('copy', toPath));
        const entries = yield* gate.withPermit(session.readDirectory(fromPath)).pipe(mapFsError('copy', fromPath));
        yield* Effect.forEach(entries, ({ name }) => copyRemoteTree(ctx, path.join(fromPath, name), path.join(toPath, name)), { concurrency: 'unbounded', discard: true });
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
    if (overwrite && Option.exists(existingDest, ({ type }) => type === 'SymbolicLink')) {
        yield* session.remove(toPath, { force: true }).pipe(mapFsError('copy', toPath));
    }
    yield* gate.withPermit(session.copyRemote(fromPath, toPath)).pipe(mapFsError('copy', fromPath));
    if (preserveTimestamps) {
        yield* applyTimestamps(session, toPath, info);
    }
});
const listRecursive = Effect.fnUntraced(function* (session: Sftp, path: Path.Path, root: string, prefix: string): Effect.fn.Return<string[], PlatformError.PlatformError> {
    const entries = yield* session.readDirectory(root).pipe(mapFsError('readDirectory', root));
    const nested = yield* Effect.forEach(
        entries,
        Effect.fnUntraced(function* (entry) {
            const rel = path.join(prefix, entry.name);
            const full = path.join(root, entry.name);
            const resolved = entry.info.type === 'Unknown' ? yield* catchMissing(session.lstat(full)).pipe(mapFsError('readDirectory', full)) : Option.some(entry.info);
            return Option.isSome(resolved) && resolved.value.type === 'Directory' ? [rel, ...(yield* listRecursive(session, path, full, rel))] : [rel];
        }),
    );
    return Array.flatten(nested);
});

// --- [EXPORTS] -------------------------------------------------------------------------

export { Sftp };
