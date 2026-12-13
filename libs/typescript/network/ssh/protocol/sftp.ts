import { constants } from 'node:fs';
import { layerPosix } from '@effect/platform-node/NodePath';
import { ATTR_SERVER_ADDRESS } from '@opentelemetry/semantic-conventions';
import { SshReader, SshWriter } from '@peculiar/ssh';
import { Array, ByteSize, Bytes, Context, DateTime, Deferred, Effect, Equal, FileSystem, Function, HashMap, HashSet, Layer, Match, Option, Order, Path, PlatformError, Predicate, Record, Result, type Scope, Semaphore, Sink, Stream, Struct, SynchronizedRef, TxRef } from 'effect';
import { SecureRandom } from 'effect/crypto';
import { SshError } from '#/errors';
import { Mux } from '#/protocol/mux';

// --- [TYPES] ---------------------------------------------------------------------------

type SubsystemChannel = Effect.Success<ReturnType<Mux['subsystem']>>;
type SendArg = Parameters<SubsystemChannel['send']>[1];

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

interface Packet {
    readonly type: number;
    readonly payload: Uint8Array;
}

interface TransferOptions {
    readonly followSymlinks?: boolean | undefined;
    readonly concurrency?: number | undefined;
}

interface SessionState {
    readonly nextId: number;
    readonly closed: Option.Option<SshError>;
    readonly pending: HashMap.HashMap<number, Deferred.Deferred<Packet, SshError>>;
}

interface TransferEndpoint<E> {
    readonly stat: (path: string) => Effect.Effect<FileSystem.File.Info, E>;
    readonly lstatOpt: (path: string) => Effect.Effect<Option.Option<FileSystem.File.Info>, E>;
    readonly readLink: (path: string) => Effect.Effect<string, E>;
    readonly remove: (path: string) => Effect.Effect<void, E>;
    readonly symlink: (target: string, linkPath: string) => Effect.Effect<void, E>;
    readonly mkdir: (path: string, mode: number) => Effect.Effect<void, E>;
    readonly readdir: (path: string) => Effect.Effect<readonly string[], E>;
    readonly join: (dir: string, name: string) => string;
    readonly setMode: (path: string, mode: number) => Effect.Effect<void, E>;
    readonly directoryKey?: ((from: string, info: FileSystem.File.Info) => Effect.Effect<Option.Option<string>, E>) | undefined;
}

// --- [CONSTANTS] -----------------------------------------------------------------------

const maxUint32 = 0xff_ff_ff_ff;
const maxFrame = 4 * 1024 * 1024;
const pipelineConcurrency = 16;
const packet = {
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
} as const;
const flags = { read: 0x01, write: 0x02, append: 0x04, creat: 0x08, trunc: 0x10, excl: 0x20 } as const;
const attr = { size: 0x01, uidgid: 0x02, permissions: 0x04, acmodtime: 0x08, extended: 0x80_00_00_00 } as const;
const ext = {
    limits: 'limits@openssh.com',
    posixRename: 'posix-rename@openssh.com',
    hardlink: 'hardlink@openssh.com',
    fsync: 'fsync@openssh.com',
    copyData: 'copy-data',
    statvfs: 'statvfs@openssh.com',
} as const;
const defaultLimits: Limits = { maxPacketLength: 256 * 1024, maxReadLength: 32 * 1024, maxWriteLength: 32 * 1024, maxOpenHandles: 64 };
const openFlags = {
    r: flags.read,
    'r+': flags.read | flags.write,
    w: flags.write | flags.creat | flags.trunc,
    wx: flags.write | flags.creat | flags.trunc | flags.excl,
    'w+': flags.read | flags.write | flags.creat | flags.trunc,
    'wx+': flags.read | flags.write | flags.creat | flags.trunc | flags.excl,
    a: flags.write | flags.creat | flags.append,
    ax: flags.write | flags.creat | flags.append | flags.excl,
    'a+': flags.read | flags.write | flags.creat | flags.append,
    'ax+': flags.read | flags.write | flags.creat | flags.append | flags.excl,
} as const satisfies Record.ReadonlyRecord<FileSystem.OpenFlag, number>;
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
    // --- [CONSTRUCTORS]

    static readonly open = Effect.fn('Sftp.open')(function* (mux: Mux) {
        const [channel, posix] = yield* Effect.all([mux.subsystem('sftp', maxFrame), Layer.build(layerPosix)]);
        const link = { channel, state: TxRef.makeUnsafe<SessionState>({ nextId: 1, closed: Option.none(), pending: HashMap.empty() }), writeLock: Semaphore.makeUnsafe(1) };
        const handshake = Effect.gen(function* () {
            yield* channel.send(packet.init, 3);
            const frame = yield* channel.nextFrame;
            const reader = new SshReader(frame.subarray(1));
            const malformed = SshError.from({ _tag: 'Protocol', detail: 'malformed sftp version' }, mux.subject);
            const { extensions } = yield* Effect.try({
                try: () => ({ type: frame[0], version: reader.readUint32(), extensions: Record.fromEntries(Array.unfold(reader, (rest) => (rest.remaining() > 0 ? Option.some([[rest.readString(), rest.readString()] as const, rest] as const) : Option.none()))) }),
                catch: malformed,
            }).pipe(Effect.filterOrFail(({ type, version }) => type === packet.version && version === 3, malformed));
            const fields = { subject: mux.subject, path: Context.get(posix, Path.Path), extensions };
            const draft = new Sftp({ ...fields, link, limits: defaultLimits });
            yield* Effect.addFinalizer(() => draft.failAll(draft.closed()));
            yield* Effect.forever(draft.dispatch).pipe(Effect.catch(draft.failAll), Effect.tapCause(Effect.logError), Effect.ensuring(Effect.suspend(() => draft.failAll(draft.closed()))), Effect.forkScoped);
            const limits = yield* draft.hasExt(ext.limits) ? Effect.asSome(draft.request(packet.extended, replies.limits, ext.limits).pipe(Effect.catchReason('SshError', 'Sftp', Function.constant(Effect.succeed(defaultLimits))))) : Effect.succeedNone;
            return new Sftp({ ...fields, link, limits: Option.getOrElse(limits, () => defaultLimits) });
        });
        return yield* Effect.timeoutOrElse(handshake, { duration: mux.timeout, orElse: SshError.from({ _tag: 'Unreachable' }, mux.subject) });
    }, Mux.scoped);

    readonly subject: string;
    readonly path: Path.Path;
    readonly extensions: Record.ReadonlyRecord<string, string>;
    readonly limits: Limits;
    readonly #link: { readonly channel: SubsystemChannel; readonly state: TxRef.TxRef<SessionState>; readonly writeLock: Semaphore.Semaphore };

    private constructor(fields: Pick<Sftp, 'subject' | 'path' | 'extensions' | 'limits'> & { readonly link: { readonly channel: SubsystemChannel; readonly state: TxRef.TxRef<SessionState>; readonly writeLock: Semaphore.Semaphore } }) {
        this.subject = fields.subject;
        this.path = fields.path;
        this.extensions = fields.extensions;
        this.limits = fields.limits;
        this.#link = fields.link;
    }

    // --- [METHODS]

    readonly stat = (remotePath: string) => this.request(packet.stat, replies.attrs, remotePath);
    readonly lstat = (remotePath: string) => this.request(packet.lstat, replies.attrs, remotePath);
    readonly setStat = (remotePath: string, attrs: Attrs) => Effect.flatMap(this.encode(attrs), (encoded) => this.ok(packet.setstat, remotePath, encoded));
    readonly realPath = (remotePath: string) => this.request(packet.realpath, replies.name, remotePath);
    readonly readLink = (remotePath: string) => this.request(packet.readlink, replies.name, remotePath);

    readonly open = (remotePath: string, flag: FileSystem.OpenFlag = 'r', attrs?: Attrs) =>
        Effect.map(this.openRaw(remotePath, openFlags[flag], attrs), (handle) => ({
            read: (offset: bigint, length: number) =>
                (offset < 0n || !Number.isInteger(length) || length < 0 ? SshError.of({ _tag: 'Protocol', detail: `invalid read offset/length (${offset}, ${length})` }, this.subject) : Effect.void).pipe(
                    Effect.andThen(length > 0 ? absentWhen((code) => code === sftpStatuses.eof.code)(this.request(packet.read, replies.data, handle, offset, Math.min(length, this.limits.maxReadLength))) : Effect.succeedNone),
                    Effect.map((read) => Option.filter(read, (bytes) => bytes.length > 0)),
                    Effect.map(Option.map((bytes) => bytes.subarray(0, Math.min(length, this.limits.maxReadLength)))),
                ),
            write: (offset: bigint, data: Uint8Array, concurrency = 1) =>
                (offset < 0n ? SshError.of({ _tag: 'Protocol', detail: `invalid write offset ${offset}` }, this.subject) : Effect.void).pipe(
                    Effect.andThen(
                        Effect.forEach(
                            Array.unfold(0, (written) => (written < data.length ? Option.some([written, written + this.limits.maxWriteLength] as const) : Option.none())),
                            (written) => this.ok(packet.write, handle, offset + BigInt(written), data.subarray(written, written + this.limits.maxWriteLength)),
                            { concurrency, discard: true },
                        ),
                    ),
                ),
            stat: this.request(packet.fstat, replies.attrs, handle),
            setStat: (nextAttrs: Attrs) => Effect.flatMap(this.encode(nextAttrs), (encoded) => this.ok(packet.fsetstat, handle, encoded)),
            sync: this.requireExt(ext.fsync, () => this.ok(packet.extended, ext.fsync, handle)),
        }));

    readonly openRaw = (remotePath: string, pflags: number, attrs?: Attrs) =>
        Effect.acquireRelease(Effect.flatMap(this.encode(attrs), (encoded) => this.request(packet.open, replies.handle, remotePath, pflags, encoded)).pipe((pflags & flags.excl) === 0 ? Function.identity : this.refineExistsFailure(remotePath)), (handle) => Effect.ignore(this.ok(packet.close, handle)));

    readonly openDirRaw = (remotePath: string) => Effect.acquireRelease(this.request(packet.opendir, replies.handle, remotePath), (handle) => Effect.ignore(this.ok(packet.close, handle)));

    readonly readFile = Effect.fnUntraced(
        { self: this },
        function* (this: Sftp, remotePath: string) {
            const handle = yield* this.open(remotePath, 'r');
            const { size } = yield* Effect.filterOrFail(handle.stat, Function.flow(Struct.get('size'), Predicate.not(ByteSize.isGreaterThan(ByteSize.gibibytes(2)))), ({ size: held }) => SshError.of({ _tag: 'Protocol', detail: `file size ${ByteSize.format(held)} exceeds readFile limit` }, this.subject));
            const chunkSize = this.limits.maxReadLength;
            const total = ByteSize.toNumberUnsafe(size);
            const offsets = total === 0 ? [] : Array.makeBy(Math.ceil(total / chunkSize), (index) => ({ offset: BigInt(index) * BigInt(chunkSize), length: Math.min(chunkSize, total - index * chunkSize) }));
            const results = yield* Effect.forEach(offsets, ({ offset, length }) => handle.read(offset, length), { concurrency: pipelineConcurrency });
            const shortIndex = Array.findFirstIndex(Array.zip(results, offsets), ([part, { length }]) => !Option.exists(part, (bytes) => bytes.length >= length));
            const [prefix, resumeAt] = Option.match(shortIndex, { onNone: () => [results, ByteSize.toBigInt(size)] as const, onSome: (index) => [results.slice(0, index), BigInt(index) * BigInt(chunkSize)] as const });
            const tail = yield* Stream.unfold(resumeAt, (offset) => Effect.map(handle.read(offset, chunkSize), Option.match({ onNone: Function.constUndefined, onSome: (bytes) => [bytes, offset + BigInt(bytes.length)] as const }))).pipe(Stream.runCollect);
            return Bytes.concat([...Array.getSomes(prefix), ...tail]);
        },
        Effect.scoped,
    );

    readonly writeFile = Effect.fnUntraced(
        { self: this },
        function* (this: Sftp, remotePath: string, data: Uint8Array, options?: Parameters<FileSystem.FileSystem['writeFile']>[2]) {
            const flag = options?.flag ?? 'w';
            const handle = yield* this.open(remotePath, flag, { mode: options?.mode });
            const isAppend = (openFlags[flag] & flags.append) !== 0;
            const baseOffset = data.length > 0 && isAppend ? ByteSize.toBigInt((yield* handle.stat).size) : 0n;
            yield* handle.write(baseOffset, data, isAppend ? 1 : pipelineConcurrency);
        },
        Effect.scoped,
    );

    readonly readStream = Effect.fnUntraced(
        { self: this },
        function* (this: Sftp, remotePath: string, options?: { readonly offset?: bigint | undefined; readonly bytesToRead?: bigint | undefined; readonly chunkSize?: number | undefined }) {
            const startOffset = options?.offset ?? 0n;
            const remaining = options?.bytesToRead;
            const requestedChunk = yield* Effect.fromResult(
                Result.liftPredicate(options?.chunkSize ?? this.limits.maxReadLength, (chunk) => startOffset >= 0n && (remaining === undefined || remaining >= 0n) && Number.isInteger(chunk) && chunk > 0, SshError.from({ _tag: 'Protocol', detail: 'invalid readStream bounds' }, this.subject)),
            );
            const handle = yield* this.open(remotePath, 'r');
            const chunkSize = Math.min(requestedChunk, this.limits.maxReadLength);
            return Stream.unfold({ offset: startOffset, left: remaining }, ({ offset, left }) => {
                const requestLen = left === undefined ? chunkSize : Number(Order.min(Order.BigInt)(left, BigInt(chunkSize)));
                return left !== undefined && left <= 0n ? Effect.undefined : Effect.map(handle.read(offset, requestLen), Option.match({ onNone: Function.constUndefined, onSome: (bytes) => [bytes, { offset: offset + BigInt(bytes.length), left: left === undefined ? undefined : left - BigInt(bytes.length) }] as const }));
            });
        },
        Stream.unwrap,
    );

    readonly writeSink = Effect.fnUntraced(
        { self: this },
        function* (this: Sftp, remotePath: string, options?: Parameters<FileSystem.FileSystem['writeFile']>[2]) {
            const flag = options?.flag ?? 'w';
            const handle = yield* this.open(remotePath, flag, { mode: options?.mode });
            const start = (openFlags[flag] & flags.append) === 0 ? 0n : ByteSize.toBigInt((yield* handle.stat).size);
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
            return yield* Stream.paginate(undefined, () =>
                this.request(packet.readdir, replies.directory, handle).pipe(
                    absentWhen((code) => code === sftpStatuses.eof.code),
                    Effect.map(Option.flatten),
                    Effect.map(Option.match({ onNone: () => [[], Option.none()] as const, onSome: (entries) => [entries, Option.some(undefined)] as const })),
                ),
            ).pipe(Stream.runCollect);
        },
        Effect.scoped,
    );

    readonly makeDirectory = Effect.fnUntraced({ self: this }, function* (this: Sftp, remotePath: string, options?: Parameters<FileSystem.FileSystem['makeDirectory']>[1]): Effect.fn.Return<void, SshError> {
        const single = Effect.flatMap(this.encode({ mode: options?.mode }), (encoded) => this.ok(packet.mkdir, remotePath, encoded).pipe(this.refineExistsFailure(remotePath)));
        const parent = this.path.dirname(remotePath);
        yield* options?.recursive === true
            ? Option.match(yield* absentWhen(isMissingCode)(this.stat(remotePath)), {
                  onSome: ({ type }) => (type === 'Directory' ? Effect.void : SshError.of({ _tag: 'Sftp', code: sftpStatuses.alreadyExists.code, detail: `already exists: ${remotePath}` }, this.subject)),
                  onNone: () =>
                      (parent !== remotePath && parent !== '.' ? this.makeDirectory(parent, options) : Effect.void).pipe(
                          Effect.andThen(
                              single.pipe(
                                  Effect.catchReason('SshError', 'Sftp', (_reason, error) =>
                                      Effect.when(
                                          error,
                                          this.stat(remotePath).pipe(
                                              absentWhen(Function.constTrue),
                                              Effect.map((found) => !Option.exists(found, ({ type }) => type === 'Directory')),
                                          ),
                                      ),
                                  ),
                              ),
                          ),
                      ),
              })
            : single;
    });

    readonly remove = (remotePath: string, options?: Parameters<FileSystem.FileSystem['remove']>[1]) => {
        const recursive = options?.recursive === true;
        const tolerated = absentWhen(options?.force === true ? isMissingCode : Function.constFalse);
        const gate = Semaphore.makeUnsafe(this.handleBudget(8));
        const walk = Effect.fnUntraced({ self: this }, function* (this: Sftp, target: string): Effect.fn.Return<void, SshError> {
            const info = yield* tolerated(this.lstat(target));
            yield* info.pipe(
                Option.map(({ type }) =>
                    type === 'Directory'
                        ? (recursive ? gate.withPermit(this.readDirectory(target)).pipe(tolerated, Effect.map(Option.getOrElse(() => [])), Effect.flatMap(Effect.forEach(({ name }: { readonly name: string }) => walk(this.path.join(target, name)), { concurrency: 'unbounded', discard: true }))) : Effect.void).pipe(
                              Effect.andThen(tolerated(this.ok(packet.rmdir, target))),
                              Effect.catchReason('SshError', 'Sftp', (reason, error) =>
                                  (recursive || reason.code !== sftpStatuses.failure.code ? error : Effect.void).pipe(
                                      Effect.andThen(
                                          Effect.when(
                                              error,
                                              this.readDirectory(target).pipe(
                                                  absentWhen(Function.constTrue),
                                                  Effect.map((listing) => !Option.exists(listing, Array.isReadonlyArrayNonEmpty)),
                                              ),
                                          ),
                                      ),
                                      Effect.andThen(SshError.of({ _tag: 'Sftp', code: sftpStatuses.dirNotEmpty.code, detail: `directory not empty: ${target}` }, this.subject)),
                                  ),
                              ),
                          )
                        : tolerated(this.ok(packet.remove, target)),
                ),
                Effect.transposeOption,
            );
        });
        return walk(remotePath);
    };

    readonly rename = (oldPath: string, newPath: string) => (this.hasExt(ext.posixRename) ? this.ok(packet.extended, ext.posixRename, oldPath, newPath) : this.ok(packet.rename, oldPath, newPath));
    readonly symlink = (target: string, linkPath: string) => this.ok(packet.symlink, target, linkPath).pipe(this.refineExistsFailure(linkPath));
    readonly hardlink = (oldPath: string, newPath: string) => this.requireExt(ext.hardlink, () => this.ok(packet.extended, ext.hardlink, oldPath, newPath).pipe(this.refineExistsFailure(newPath)));

    readonly copyRemote = Effect.fnUntraced(
        { self: this },
        function* (this: Sftp, fromPath: string, toPath: string): Effect.fn.Return<void, SshError, Scope.Scope> {
            const info = yield* Effect.filterOrFail(this.stat(fromPath), Function.flow(Struct.get('type'), Equal.equals('File')), ({ type }) =>
                SshError.of({ _tag: 'Sftp', code: type === 'Directory' ? sftpStatuses.fileIsDirectory.code : sftpStatuses.opUnsupported.code, detail: `cannot copy ${type}: ${fromPath}` }, this.subject),
            );
            const mode = Option.getOrUndefined(permissions(info));
            yield* (
                this.hasExt(ext.copyData)
                    ? Effect.all([this.openRaw(fromPath, flags.read), this.openRaw(toPath, openFlags.w, { mode })]).pipe(Effect.flatMap(([source, target]) => this.ok(packet.extended, ext.copyData, source, 0n, 0n, target, 0n)))
                    : Stream.run(this.readStream(fromPath), this.writeSink(toPath, { mode }))
            ).pipe(Effect.when(Effect.map(Effect.all([this.realPath(fromPath), absentWhen(isMissingCode)(this.realPath(toPath))], { concurrency: 'unbounded' }), ([canonicalFrom, canonicalTo]) => !Option.contains(canonicalTo, canonicalFrom))));
        },
        Effect.scoped,
    );

    readonly statvfs = (remotePath: string) => this.requireExt(ext.statvfs, () => this.request(packet.extended, replies.statvfs, ext.statvfs, remotePath), '2');
    readonly upload = Effect.fn('Sftp.upload')((localPath: string, remotePath: string, options?: TransferOptions) => this.transfer(true, { from: localPath, to: remotePath }, options));
    readonly download = Effect.fn('Sftp.download')((remotePath: string, localPath: string, options?: TransferOptions) => this.transfer(false, { from: remotePath, to: localPath }, options));

    readonly toFileSystem = (): FileSystem.FileSystem => {
        const tempTarget = (options?: { readonly directory?: string | undefined; readonly prefix?: string | undefined; readonly suffix?: string | undefined }) =>
            Effect.serviceOption(SecureRandom.SecureRandom).pipe(
                Effect.flatMap(Option.match({ onNone: () => Effect.sync(() => SecureRandom.uuidV7Unsafe()), onSome: (service) => service.uuidV7() })),
                Effect.map((token) => this.path.join(options?.directory ?? '/tmp', `${options?.prefix ?? 'sftp-'}${token}${options?.suffix ?? ''}`)),
            );
        const makeTempDirectory = (options?: Parameters<FileSystem.FileSystem['makeTempDirectory']>[0]) => Effect.tap(tempTarget(options), (target) => this.makeDirectory(target, { mode: 0o700 }).pipe(mapFsError('makeTempDirectory', target)));
        const makeTempFile = (options?: Parameters<FileSystem.FileSystem['makeTempFile']>[0]) => Effect.tap(tempTarget(options), (target) => Effect.scoped(this.openRaw(target, openFlags.wx, { mode: 0o600 })).pipe(mapFsError('makeTempFile', target)));
        const listRecursive = Effect.fnUntraced({ self: this }, function* (this: Sftp, root: string, prefix: string): Effect.fn.Return<string[], PlatformError.PlatformError> {
            const entries = yield* this.readDirectory(root).pipe(mapFsError('readDirectory', root));
            const nested = yield* Effect.forEach(
                entries,
                Effect.fnUntraced({ self: this }, function* (this: Sftp, { name, info }: (typeof entries)[number]) {
                    const relative = this.path.join(prefix, name);
                    const full = this.path.join(root, name);
                    const resolved = info.type === 'Unknown' ? yield* absentWhen(isMissingCode)(this.lstat(full)).pipe(mapFsError('readDirectory', full)) : Option.some(info);
                    return Option.exists(resolved, ({ type }) => type === 'Directory') ? [relative, ...(yield* listRecursive(full, relative))] : [relative];
                }),
            );
            return Array.flatten(nested);
        });
        return FileSystem.make({
            access: (remotePath, options) =>
                Effect.gen({ self: this }, function* () {
                    const info = yield* this.stat(remotePath);
                    const wantRead = options?.readable === true;
                    const wantWrite = options?.writable === true;
                    const checkDirectory = (wantRead ? Effect.scoped(this.openDirRaw(remotePath)) : Effect.void).pipe(
                        Effect.andThen(wantWrite && info.mode !== 0 && (info.mode & 0o222) === 0 ? SshError.of({ _tag: 'Sftp', code: sftpStatuses.permissionDenied.code, detail: `directory not writable: ${remotePath}` }, this.subject) : Effect.void),
                        Effect.asVoid,
                    );
                    const checkFile = wantRead || wantWrite ? Effect.scoped(this.openRaw(remotePath, (wantRead ? flags.read : 0) | (wantWrite ? flags.write : 0))).pipe(Effect.asVoid) : Effect.void;
                    yield* info.type === 'Directory' ? checkDirectory : checkFile;
                }).pipe(mapFsError('access', remotePath)),
            copy: (fromPath, toPath, options) =>
                Effect.gen({ self: this }, function* () {
                    const guardSelfCopy = Effect.gen({ self: this }, function* () {
                        const source = yield* this.realPath(fromPath).pipe(mapFsError('copy', fromPath));
                        const start = this.path.isAbsolute(toPath) ? this.path.normalize(toPath) : this.path.resolve(yield* this.realPath('.').pipe(mapFsError('copy', toPath)), toPath);
                        const resolve = (probe: string, tail: readonly string[]): Effect.Effect<string, SshError> =>
                            this.realPath(probe).pipe(
                                absentWhen(isMissingCode),
                                Effect.map(Option.orElse(() => Option.liftPredicate(probe, (root) => this.path.dirname(root) === root))),
                                Effect.flatMap(
                                    Option.match({
                                        onSome: (found) => Effect.succeed(this.path.join(found, ...tail.toReversed())),
                                        onNone: () => resolve(this.path.dirname(probe), [...tail, this.path.basename(probe)]),
                                    }),
                                ),
                            );
                        const target = yield* resolve(start, []).pipe(mapFsError('copy', toPath));
                        yield* Effect.when(PlatformError.badArgument({ module: 'FileSystem', method: 'copy', description: `cannot copy directory into itself: ${fromPath} -> ${toPath}` }), this.path.resolveWithin(source, this.path.relative(source, target)).pipe(Option.isSome, Effect.succeed));
                    });
                    const info = yield* this.lstat(fromPath).pipe(
                        mapFsError('copy', fromPath),
                        Effect.filterOrElse(
                            ({ type }) => type !== 'Directory',
                            (found) => Effect.as(guardSelfCopy, found),
                        ),
                    );
                    const gate = Semaphore.makeUnsafe(Math.max(1, Math.floor(this.handleBudget(8) / 2)));
                    const remote = {
                        stat: (path: string) => this.lstat(path).pipe(mapFsError('copy', path)),
                        lstatOpt: (path: string) => absentWhen(isMissingCode)(this.lstat(path)).pipe(mapFsError('copy', path)),
                        readLink: (path: string) => this.readLink(path).pipe(mapFsError('copy', path)),
                        remove: (path: string) => this.remove(path, { force: true }).pipe(mapFsError('copy', path)),
                        symlink: (target: string, linkPath: string) => this.symlink(target, linkPath).pipe(mapFsError('copy', linkPath)),
                        mkdir: (path: string, mode: number) => this.makeDirectory(path, { recursive: true, mode }).pipe(mapFsError('copy', path)),
                        readdir: (path: string) => gate.withPermit(this.readDirectory(path)).pipe(Effect.map(Array.map(Struct.get('name'))), mapFsError('copy', path)),
                        join: this.path.join,
                        setMode: (path: string, mode: number) => this.setStat(path, { mode }).pipe(mapFsError('copy', path)),
                    };
                    yield* transferTree(
                        {
                            source: remote,
                            dest: remote,
                            copyFile: (from, to) => gate.withPermit(this.copyRemote(from, to)).pipe(mapFsError('copy', from)),
                            onExists: options?.overwrite === true ? undefined : (path) => PlatformError.systemError({ _tag: 'AlreadyExists', module: 'FileSystem', method: 'copy', pathOrDescriptor: path }),
                            onUnsupported: (path, type) => PlatformError.badArgument({ module: 'FileSystem', method: 'copy', description: `cannot copy ${type}: ${path}` }),
                            afterNode: options?.preserveTimestamps === true ? (path, node) => Option.map(node.mtime, (mtime) => this.setStat(path, { atime: Option.getOrElse(node.atime, () => mtime), mtime }).pipe(mapFsError('copy', path))).pipe(Effect.transposeOption, Effect.asVoid) : undefined,
                        },
                        { from: fromPath, to: toPath, info },
                    );
                }),
            copyFile: (fromPath, toPath) => this.copyRemote(fromPath, toPath).pipe(mapFsError('copyFile', fromPath)),
            chmod: (remotePath, mode) => this.setStat(remotePath, { mode }).pipe(mapFsError('chmod', remotePath)),
            chown: (remotePath, uid, gid) => this.setStat(remotePath, { uid, gid }).pipe(mapFsError('chown', remotePath)),
            link: (fromPath, toPath) => this.hardlink(fromPath, toPath).pipe(mapFsError('link', fromPath)),
            lstat: (remotePath) => this.lstat(remotePath).pipe(mapFsError('lstat', remotePath)),
            makeDirectory: (remotePath, options) => this.makeDirectory(remotePath, options).pipe(mapFsError('makeDirectory', remotePath)),
            makeTempDirectory,
            makeTempDirectoryScoped: (options) => Effect.acquireRelease(makeTempDirectory(options), (dir) => Effect.ignore(this.remove(dir, { recursive: true, force: true }))),
            makeTempFile,
            makeTempFileScoped: (options) => Effect.acquireRelease(makeTempFile(options), (file) => Effect.ignore(this.remove(file, { force: true }))),
            open: (remotePath, options) =>
                Effect.gen({ self: this }, function* () {
                    const { flag = 'r', mode } = yield* Effect.fromResult(
                        Result.liftPredicate(
                            options ?? {},
                            ({ noFollow }) => noFollow !== true,
                            () => PlatformError.badArgument({ module: 'FileSystem', method: 'open', description: 'SFTP does not support noFollow' }),
                        ),
                    );
                    const isAppend = (openFlags[flag] & flags.append) !== 0;
                    const handle = yield* this.open(remotePath, flag, { mode }).pipe(mapFsError('open', remotePath));
                    const cursor = SynchronizedRef.makeUnsafe(0n);
                    const readRange = (size: number, position: bigint | undefined, method: 'read' | 'readAlloc'): Effect.Effect<Option.Option<Uint8Array>, PlatformError.PlatformError> =>
                        Match.value(position).pipe(
                            Match.when(
                                (at) => at !== undefined && at < 0n,
                                (at) => PlatformError.badArgument({ module: 'FileSystem', method, description: `negative position: ${at}` }),
                            ),
                            Match.when(
                                () => size === 0,
                                () => Effect.succeedNone,
                            ),
                            Match.when(Predicate.isBigInt, (at) => handle.read(at, size).pipe(mapFsError(method, remotePath))),
                            Match.orElse(() =>
                                SynchronizedRef.modifyEffect(cursor, (at) =>
                                    handle.read(at, size).pipe(
                                        mapFsError(method, remotePath),
                                        Effect.map((data) => [data, at + Option.match(data, { onNone: () => 0n, onSome: ({ length }) => BigInt(length) })] as const),
                                    ),
                                ),
                            ),
                        );
                    const writeAt = (buffer: Uint8Array, method: 'write' | 'writeAll'): Effect.Effect<number, PlatformError.PlatformError> =>
                        buffer.length > 0
                            ? SynchronizedRef.modifyEffect(cursor, (current) =>
                                  (isAppend ? Effect.map(handle.stat, ({ size }) => ByteSize.toBigInt(size)) : Effect.succeed(current)).pipe(
                                      Effect.tap((at) => handle.write(at, buffer)),
                                      Effect.map((at) => [buffer.length, isAppend ? current : at + BigInt(buffer.length)] as const),
                                      mapFsError(method, remotePath),
                                  ),
                              )
                            : Effect.succeed(0);
                    return {
                        [FileSystem.FileTypeId]: FileSystem.FileTypeId,
                        stat: handle.stat.pipe(mapFsError('stat', remotePath)),
                        seek: (offset, from) =>
                            SynchronizedRef.updateAndGetEffect(cursor, (current) => {
                                const target = (from === 'start' ? 0n : current) + offset;
                                return target >= 0n ? Effect.succeed(target) : Effect.fail(PlatformError.badArgument({ module: 'FileSystem', method: 'seek', description: `seek before start: ${target}` }));
                            }),
                        sync: handle.sync.pipe(mapFsError('sync', remotePath)),
                        read: (buffer, readOptions) =>
                            Effect.map(
                                readRange(buffer.length, readOptions?.position, 'read'),
                                Option.match({
                                    onNone: () => 0,
                                    onSome: (bytes) => {
                                        buffer.set(bytes.subarray(0, buffer.length));
                                        return Math.min(buffer.length, bytes.length);
                                    },
                                }),
                            ),
                        readAlloc: (size, readOptions) => (!Number.isInteger(size) || size < 0 ? PlatformError.badArgument({ module: 'FileSystem', method: 'readAlloc', description: `invalid size: ${size}` }) : Effect.void).pipe(Effect.andThen(readRange(size, readOptions?.position, 'readAlloc'))),
                        truncate: (length) => Effect.flatMap(truncateSize(length), (size) => SynchronizedRef.updateEffect(cursor, (at) => Effect.as(handle.setStat({ size }).pipe(mapFsError('truncate', remotePath)), isAppend ? at : Order.min(Order.BigInt)(at, size)))),
                        write: (buffer) => writeAt(buffer, 'write'),
                        writeAll: (buffer) => Effect.asVoid(writeAt(buffer, 'writeAll')),
                    } satisfies FileSystem.File;
                }),
            readDirectory: (remotePath, options) => (options?.recursive === true ? listRecursive(remotePath, '') : Effect.map(this.readDirectory(remotePath).pipe(mapFsError('readDirectory', remotePath)), Array.map(Struct.get('name')))),
            readDirectoryEntries: (remotePath) =>
                Effect.map(
                    this.readDirectory(remotePath).pipe(mapFsError('readDirectoryEntries', remotePath)),
                    Array.map(({ name, info }) => ({ name, type: info.type })),
                ),
            readFile: (remotePath) => this.readFile(remotePath).pipe(mapFsError('readFile', remotePath)),
            readLink: (remotePath) =>
                this.readLink(remotePath).pipe(
                    Effect.mapError((error) =>
                        SshError.fields.reason.guards.Sftp(error.reason) && error.reason.code === sftpStatuses.badMessage.code
                            ? PlatformError.systemError({ _tag: 'Unknown', module: 'FileSystem', method: 'readLink', pathOrDescriptor: remotePath, description: error.message, cause: error })
                            : toSftpPlatformError(error, 'readLink', remotePath),
                    ),
                ),
            realPath: (remotePath) => this.realPath(remotePath).pipe(mapFsError('realPath', remotePath)),
            remove: (remotePath, options) => this.remove(remotePath, options).pipe(mapFsError('remove', remotePath)),
            rename: (oldPath, newPath) => this.rename(oldPath, newPath).pipe(mapFsError('rename', oldPath)),
            stat: (remotePath) => this.stat(remotePath).pipe(mapFsError('stat', remotePath)),
            symlink: (fromPath, toPath) => this.symlink(fromPath, toPath).pipe(mapFsError('symlink', fromPath)),
            truncate: (remotePath, length) => Effect.flatMap(truncateSize(length), (size) => this.setStat(remotePath, { size }).pipe(mapFsError('truncate', remotePath))),
            utimes: (remotePath, atime, mtime) => this.setStat(remotePath, { atime, mtime }).pipe(mapFsError('utimes', remotePath)),
            watch: () => Stream.fail(PlatformError.badArgument({ module: 'FileSystem', method: 'watch', description: 'SFTP does not support file watching' })),
            writeFile: (remotePath, data, options) => this.writeFile(remotePath, data, options).pipe(mapFsError('writeFile', remotePath)),
        });
    };

    // --- [PROTOCOL]

    private readonly closed = () => SshError.of({ _tag: 'Unreachable', output: 'sftp session closed' }, this.subject);

    private readonly failAll = (error: SshError) =>
        this.#link.state.pipe(
            TxRef.modify((state): [readonly Deferred.Deferred<Packet, SshError>[], SessionState] => [state.pending.pipe(HashMap.values, Array.fromIterable), { ...state, closed: Option.orElseSome(state.closed, Function.constant(error)), pending: HashMap.empty() }]),
            Effect.tx,
            Effect.flatMap(Effect.forEach(Deferred.fail(error), { discard: true })),
        );

    private readonly dispatch = Effect.gen({ self: this }, function* () {
        const frame = yield* Effect.filterOrFail(
            this.#link.channel.nextFrame,
            (held) => held.length >= 5,
            (held) => SshError.of({ _tag: 'Protocol', detail: `sftp packet ${held[0] ?? 0} missing id` }, this.subject),
        );
        const type = frame[0] ?? 0;
        const payload = frame.subarray(1);
        const id = new SshReader(payload).readUint32();
        const waiter = yield* Effect.tx(TxRef.modify(this.#link.state, (state): [Option.Option<Deferred.Deferred<Packet, SshError>>, SessionState] => [HashMap.get(state.pending, id), { ...state, pending: HashMap.remove(state.pending, id) }]));
        yield* waiter.pipe(
            Option.map((deferred) => Deferred.succeed(deferred, { type, payload: payload.subarray(4) })),
            Effect.transposeOption,
        );
    });

    private request<A>(type: number, reply: { readonly type: number; readonly detail: string; readonly decode: (reader: SshReader) => Result.Result<A, unknown> }, ...args: readonly SendArg[]): Effect.Effect<A, SshError> {
        const protocol = SshError.from({ _tag: 'Protocol', detail: reply.detail }, this.subject);
        return Effect.uninterruptibleMask(
            Effect.fnUntraced({ self: this }, function* (this: Sftp, restore) {
                const deferred = Deferred.makeUnsafe<Packet, SshError>();
                const id = yield* Effect.tx(
                    Effect.gen({ self: this }, function* () {
                        const state = yield* TxRef.get(this.#link.state).pipe(
                            Effect.tap(({ closed }) => closed.pipe(Option.map(Effect.fail), Effect.transposeOption)),
                            Effect.filterOrFail(
                                ({ pending }) => HashMap.size(pending) < maxUint32,
                                () => SshError.of({ _tag: 'Protocol', detail: 'sftp request id space exhausted' }, this.subject),
                            ),
                        );
                        const free = nextFreeRequestId(state.pending, state.nextId);
                        yield* TxRef.set(this.#link.state, { ...state, nextId: (free + 1) >>> 0 || 1, pending: HashMap.set(state.pending, free, deferred) });
                        return free;
                    }),
                ).pipe(
                    Effect.tap((free) =>
                        this.#link.channel.send(type, free, ...args).pipe(
                            Effect.tapError(this.failAll),
                            Effect.tapDefect(() => this.failAll(this.closed())),
                            Effect.onInterrupt(() => this.failAll(this.closed())),
                        ),
                    ),
                    this.#link.writeLock.withPermit,
                    restore,
                );
                return yield* restore(Deferred.await(deferred)).pipe(
                    Effect.ensuring(
                        this.#link.state.pipe(
                            TxRef.update((state) => (state.pending.pipe(HashMap.get(id), Option.contains(deferred)) ? { ...state, pending: HashMap.remove(state.pending, id) } : state)),
                            Effect.tx,
                        ),
                    ),
                );
            }),
        ).pipe(
            Effect.flatMap((response) =>
                Match.value(response.type).pipe(
                    Match.when(reply.type, () => reply.decode(new SshReader(response.payload)).pipe(Result.mapError(protocol), Effect.fromResult)),
                    Match.when(packet.status, () =>
                        replies.status.decode(new SshReader(response.payload)).pipe(
                            Result.mapError(SshError.from({ _tag: 'Protocol', detail: replies.status.detail }, this.subject)),
                            Effect.fromResult,
                            Effect.flatMap(({ code, detail }) => SshError.of({ _tag: 'Sftp', code, detail }, this.subject)),
                        ),
                    ),
                    Match.orElse((actual) => SshError.of({ _tag: 'Protocol', detail: `expected ${reply.type}, got ${actual}` }, this.subject)),
                ),
            ),
        );
    }

    private ok(type: number, ...args: readonly SendArg[]): Effect.Effect<void, SshError> {
        return this.request(type, replies.status, ...args).pipe(
            Effect.filterOrFail(
                ({ code }) => code === sftpStatuses.ok.code,
                ({ code, detail }) => SshError.of({ _tag: 'Sftp', code, detail }, this.subject),
            ),
            Effect.asVoid,
        );
    }

    private hasExt(name: string, version = '1') {
        return this.extensions[name] === version;
    }

    private requireExt<A>(name: string, effect: () => Effect.Effect<A, SshError>, version = '1'): Effect.Effect<A, SshError> {
        return this.hasExt(name, version) ? effect() : SshError.of({ _tag: 'Sftp', code: sftpStatuses.opUnsupported.code, detail: `${name} unsupported` }, this.subject);
    }

    private handleBudget(cap: number) {
        return Order.clamp(Order.Number)(cap, { minimum: 1, maximum: Math.max(1, this.limits.maxOpenHandles - 2) });
    }

    private encode(attrs: Attrs = {}): Effect.Effect<{ readonly raw: Uint8Array }, SshError> {
        const ids = attrs.uid === undefined && attrs.gid === undefined ? [] : [attrs.uid ?? maxUint32, attrs.gid ?? maxUint32];
        return Option.fromUndefinedOr(attrs.atime ?? attrs.mtime).pipe(
            Option.map((first) => Result.fromOption(Option.all([toUnixSeconds(first), toUnixSeconds(attrs.mtime ?? first)]), SshError.from({ _tag: 'Sftp', code: sftpStatuses.invalidParameter.code, detail: 'invalid timestamp' }, this.subject))),
            Option.getOrElse(() => Result.succeed<readonly number[]>([])),
            Effect.fromResult,
            Effect.map((times) => {
                const writer = new SshWriter();
                writer.writeUint32((attrs.size === undefined ? 0 : attr.size) | (ids.length === 0 ? 0 : attr.uidgid) | (attrs.mode === undefined ? 0 : attr.permissions) | (times.length === 0 ? 0 : attr.acmodtime));
                Option.toArray(Option.fromUndefinedOr(attrs.size)).forEach((size) => writer.writeUint64(size));
                [...ids, ...Option.toArray(Option.fromUndefinedOr(attrs.mode)), ...times].forEach((value) => writer.writeUint32(value));
                return { raw: writer.toUint8Array() };
            }),
        );
    }

    private refineExistsFailure(remotePath: string) {
        return <A, R>(effect: Effect.Effect<A, SshError, R>): Effect.Effect<A, SshError, R> =>
            Effect.catchReason(effect, 'SshError', 'Sftp', (reason, error) =>
                (reason.code === sftpStatuses.failure.code ? Effect.void : error).pipe(
                    Effect.andThen(Effect.when(error, this.lstat(remotePath).pipe(absentWhen(Function.constTrue), Effect.map(Option.isNone)))),
                    Effect.andThen(SshError.of({ _tag: 'Sftp', code: sftpStatuses.alreadyExists.code, detail: `already exists: ${remotePath}` }, this.subject)),
                ),
            );
    }

    private readonly transfer = Effect.fnUntraced({ self: this }, function* (this: Sftp, upload: boolean, route: { readonly from: string; readonly to: string }, options?: TransferOptions): Effect.fn.Return<void, SshError | PlatformError.PlatformError, FileSystem.FileSystem | Path.Path> {
        yield* Effect.annotateCurrentSpan(ATTR_SERVER_ADDRESS, this.subject);
        const [localFs, localPath] = yield* Effect.all([FileSystem.FileSystem, Path.Path]);
        const gate = Semaphore.makeUnsafe(this.handleBudget(options?.concurrency ?? 4));
        const follow = options?.followSymlinks ?? true;
        const remote = {
            stat: (path: string) => (follow ? this.stat(path) : this.lstat(path)),
            lstatOpt: (path: string) => absentWhen(isMissingCode)(this.lstat(path)),
            readLink: this.readLink,
            remove: (path: string) => this.remove(path, { force: true }),
            symlink: this.symlink,
            mkdir: (path: string, mode: number) => this.makeDirectory(path, { recursive: true, mode }),
            readdir: (path: string) => gate.withPermit(this.readDirectory(path)).pipe(Effect.map(Array.map(Struct.get('name')))),
            join: this.path.join,
            setMode: (path: string, mode: number) => this.setStat(path, { mode }),
            directoryKey: follow ? (from: string) => Effect.asSome(this.realPath(from)) : undefined,
        };
        const local = {
            stat: (path: string) => (follow ? localFs.stat(path) : localFs.lstat(path)),
            lstatOpt: (path: string) => Effect.option(localFs.lstat(path)),
            readLink: (path: string) => localFs.readLink(path),
            remove: (path: string) => localFs.remove(path, { force: true }),
            symlink: (target: string, linkPath: string) => localFs.symlink(target, linkPath),
            mkdir: (path: string, mode: number) => localFs.makeDirectory(path, { recursive: true, mode }),
            readdir: (path: string) => localFs.readDirectory(path),
            join: localPath.join,
            setMode: (path: string, mode: number) => localFs.chmod(path, mode),
            directoryKey: follow
                ? (_from: string, info: FileSystem.File.Info) =>
                      info.ino.pipe(
                          Option.map((ino) => `${info.dev}:${ino}`),
                          Effect.succeed,
                      )
                : undefined,
        };
        yield* transferTree<SshError | PlatformError.PlatformError>(
            {
                source: upload ? local : remote,
                dest: upload ? remote : local,
                onCycle: (from) => SshError.of({ _tag: 'Protocol', detail: `symlink cycle at ${from}` }, this.subject),
                copyFile: (from, to, mode) => gate.withPermit(upload ? Stream.run(localFs.stream(from), this.writeSink(to, { mode })) : Stream.run(this.readStream(from), localFs.sink(to, { mode }))),
                onUnsupported: (from, type) => SshError.of({ _tag: 'Sftp', code: sftpStatuses.opUnsupported.code, detail: `cannot ${upload ? 'upload' : 'download'} ${type}: ${from}` }, this.subject),
            },
            { from: upload ? localPath.resolve(route.from) : route.from, to: upload ? route.to : localPath.resolve(route.to) },
        );
    });
}

// --- [OPERATIONS] ----------------------------------------------------------------------

const isMissingCode = (code: number) => code === sftpStatuses.noSuchFile.code || code === sftpStatuses.noSuchPath.code || code === sftpStatuses.notDirectory.code;

const absentWhen =
    (accept: Predicate.Predicate<number>) =>
    <A, R>(effect: Effect.Effect<A, SshError, R>) =>
        effect.pipe(
            Effect.asSome,
            Effect.catchReason('SshError', 'Sftp', (reason, error) => (accept(reason.code) ? Effect.succeed(Option.none<A>()) : error)),
        );

const permissions = ({ mode }: FileSystem.File.Info) => (mode === 0 ? Option.none() : Option.some(mode & 0o777));

const toUnixSeconds = (value: Date | number) =>
    (Predicate.isNumber(value) ? Option.some(Math.floor(value)) : Option.map(DateTime.make(value), DateTime.toEpochSeconds)).pipe(
        Option.filter(Order.isBetween(Order.Number)({ minimum: 0, maximum: maxUint32 })),
        Option.map((seconds) => seconds >>> 0),
    );

const readAttrs = (reader: SshReader): FileSystem.File.Info => {
    const mask = reader.readUint32();
    const size = (mask & attr.size) === 0 ? 0n : reader.readUint64();
    const [uid, gid] = (mask & attr.uidgid) === 0 ? ([Option.none<number>(), Option.none<number>()] as const) : ([Option.some(reader.readUint32()), Option.some(reader.readUint32())] as const);
    const mode = (mask & attr.permissions) === 0 ? 0 : reader.readUint32();
    const [atime, mtime] = (mask & attr.acmodtime) === 0 ? ([Option.none<Date>(), Option.none<Date>()] as const) : ([DateTime.fromEpochSeconds(reader.readUint32()).pipe(DateTime.toDateUtc, Option.some), DateTime.fromEpochSeconds(reader.readUint32()).pipe(DateTime.toDateUtc, Option.some)] as const);
    globalThis.Array.from({ length: (mask & attr.extended) === 0 ? 0 : reader.readUint32() }, () => [reader.readMpInt(), reader.readMpInt()]);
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

const readBytes = (reader: SshReader) => Result.try(() => reader.readMpInt());

const requireExhausted = <A>(reader: SshReader, label: string) =>
    Result.filterOrFail<A, unknown>(
        () => reader.remaining() === 0,
        () => `trailing ${label} bytes ${reader.remaining()}`,
    );

const clampLimit = (value: bigint, fallback: number, bounds: { readonly minimum: number; readonly maximum: number }) => (value <= 0n ? fallback : Number(Order.clamp(Order.BigInt)(value, { minimum: BigInt(bounds.minimum), maximum: BigInt(bounds.maximum) })));

const replies = {
    status: { type: packet.status, detail: 'malformed sftp status', decode: (reader: SshReader) => Result.try(() => ({ code: reader.readUint32(), detail: reader.remaining() > 0 ? reader.readString() : '' })) },
    handle: { type: packet.handle, detail: 'malformed handle', decode: readBytes },
    data: { type: packet.data, detail: 'malformed data reply', decode: readBytes },
    attrs: { type: packet.attrs, detail: 'malformed attrs', decode: (reader: SshReader) => Result.try(() => readAttrs(reader)) },
    name: {
        type: packet.name,
        detail: 'malformed name reply',
        decode: (reader: SshReader) =>
            Result.flatMap(
                Result.try(() => reader.readUint32()),
                (count) => (count < 1 ? Result.fail('empty name reply') : Result.try(() => reader.readString())),
            ),
    },
    directory: {
        type: packet.name,
        detail: 'malformed readdir reply',
        decode: (reader: SshReader) =>
            Result.try(() => {
                const count = reader.readUint32();
                return count === 0 ? Option.none() : Option.some(Array.makeBy(count, () => ({ name: reader.readString(), longname: reader.readString(), info: readAttrs(reader) })).filter(({ name }) => name !== '.' && name !== '..'));
            }),
    },
    statvfs: {
        type: packet.extendedReply,
        detail: 'malformed statvfs reply',
        decode: (reader: SshReader) =>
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
            })).pipe(requireExhausted(reader, 'statvfs')),
    },
    limits: {
        type: packet.extendedReply,
        detail: 'malformed limits reply',
        decode: (reader: SshReader) =>
            Result.try((): Limits => {
                const maxPacketLength = clampLimit(reader.readUint64(), defaultLimits.maxPacketLength, { minimum: 32 * 1024, maximum: maxFrame });
                const maxPayload = Order.clamp(Order.Number)(maxPacketLength - 1024, { minimum: 1024, maximum: 256 * 1024 });
                return {
                    maxPacketLength,
                    maxReadLength: clampLimit(reader.readUint64(), Math.min(defaultLimits.maxReadLength, maxPayload), { minimum: 1024, maximum: maxPayload }),
                    maxWriteLength: clampLimit(reader.readUint64(), Math.min(defaultLimits.maxWriteLength, maxPayload), { minimum: 1024, maximum: maxPayload }),
                    maxOpenHandles: clampLimit(reader.readUint64(), defaultLimits.maxOpenHandles, { minimum: 1, maximum: 1024 }),
                };
            }).pipe(requireExhausted(reader, 'limits')),
    },
};

const nextFreeRequestId = (pending: HashMap.HashMap<number, Deferred.Deferred<Packet, SshError>>, candidate: number): number => (HashMap.has(pending, candidate) ? nextFreeRequestId(pending, (candidate + 1) >>> 0 || 1) : candidate);

const toSftpPlatformError = (error: SshError, method: string, path?: string) =>
    Mux.toPlatformError(error, {
        module: 'FileSystem',
        method,
        pathOrDescriptor: path,
        onSftp: (code) =>
            code === sftpStatuses.invalidParameter.code
                ? PlatformError.badArgument({ module: 'FileSystem', method, description: error.message, cause: error })
                : PlatformError.systemError({ _tag: sftpTags.get(code) ?? 'Unknown', module: 'FileSystem', method, description: error.message, ...(path === undefined ? {} : { pathOrDescriptor: path }), cause: error }),
    });

const mapFsError = (method: string, path?: string) => Effect.mapError((error: SshError) => toSftpPlatformError(error, method, path));

const truncateSize = (length = 0) => (Number.isInteger(length) && length >= 0 ? Effect.succeed(length) : Effect.fail(PlatformError.badArgument({ module: 'FileSystem', method: 'truncate', description: `invalid truncate length: ${length}` }))).pipe(Effect.map(BigInt));

const transferTree = Effect.fnUntraced(function* <E>(
    ops: {
        readonly source: TransferEndpoint<E>;
        readonly dest: TransferEndpoint<E>;
        readonly copyFile: (from: string, to: string, mode: number) => Effect.Effect<void, E>;
        readonly onUnsupported: (from: string, type: FileSystem.File.Type) => Effect.Effect<never, E>;
        readonly onExists?: ((to: string) => Effect.Effect<never, E>) | undefined;
        readonly onCycle?: ((from: string) => Effect.Effect<never, E>) | undefined;
        readonly afterNode?: ((to: string, info: FileSystem.File.Info) => Effect.Effect<void, E>) | undefined;
    },
    node: { readonly from: string; readonly to: string; readonly info?: FileSystem.File.Info | undefined },
    ancestors = HashSet.empty<string>(),
): Effect.fn.Return<void, E> {
    const { from, to } = node;
    const info = node.info ?? (yield* ops.source.stat(from));
    const existing = yield* ops.dest.lstatOpt(to);
    yield* existing.pipe(
        Option.flatMap(() => Option.fromUndefinedOr(ops.onExists)),
        Option.map((refuse) => refuse(to)),
        Effect.transposeOption,
    );
    const key = yield* Option.fromUndefinedOr(ops.source.directoryKey).pipe(
        Option.filter(() => info.type === 'Directory'),
        Option.map((directoryKey) => directoryKey(from, info)),
        Effect.transposeOption,
        Effect.map(Option.flatten),
    );
    yield* Option.fromUndefinedOr(ops.onCycle).pipe(
        Option.filter(() => Option.exists(key, (value) => HashSet.has(ancestors, value))),
        Option.map((refuse) => refuse(from)),
        Effect.transposeOption,
    );
    const mode = Option.getOrElse(permissions(info), () => (info.type === 'Directory' ? 0o755 : 0o644));
    yield* Match.value(info.type).pipe(
        Match.when('SymbolicLink', () =>
            ops.source.readLink(from).pipe(
                Effect.tap(() =>
                    existing.pipe(
                        Option.map(() => ops.dest.remove(to)),
                        Effect.transposeOption,
                    ),
                ),
                Effect.flatMap((target) => ops.dest.symlink(target, to)),
            ),
        ),
        Match.when('Directory', () =>
            ops.dest
                .mkdir(to, mode | 0o700)
                .pipe(
                    Effect.andThen(ops.source.readdir(from)),
                    Effect.flatMap(Effect.forEach((entry) => transferTree(ops, { from: ops.source.join(from, entry), to: ops.dest.join(to, entry) }, Option.match(key, { onNone: () => ancestors, onSome: (value) => HashSet.add(ancestors, value) })), { concurrency: 'unbounded', discard: true })),
                    Effect.andThen((mode & 0o700) === 0o700 ? Effect.void : ops.dest.setMode(to, mode)),
                ),
        ),
        Match.when('File', () =>
            ops.dest.remove(to).pipe(
                Effect.when(
                    existing.pipe(
                        Option.exists(({ type }) => type === 'SymbolicLink'),
                        Effect.succeed,
                    ),
                ),
                Effect.andThen(ops.copyFile(from, to, mode)),
            ),
        ),
        Match.orElse((type) => ops.onUnsupported(from, type)),
    );
    yield* Option.fromUndefinedOr(ops.afterNode).pipe(
        Option.filter(() => info.type === 'Directory' || info.type === 'File'),
        Option.map((after) => after(to, info)),
        Effect.transposeOption,
    );
});

// --- [EXPORTS] -------------------------------------------------------------------------

export { Sftp };
