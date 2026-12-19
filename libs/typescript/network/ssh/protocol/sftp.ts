import { constants } from 'node:fs';
import { layerPosix } from '@effect/platform-node/NodePath';
import { ATTR_SERVER_ADDRESS } from '@opentelemetry/semantic-conventions';
import { SshReader, SshWriter } from '@peculiar/ssh';
import { Array, ByteSize, Bytes, Context, DateTime, Deferred, Effect, Equal, FileSystem, Function, HashMap, HashSet, Iterable, Layer, Match, Option, Order, Path, pipe, PlatformError, Predicate, Record, Result, type Scope, Semaphore, Sink, Stream, Struct, SynchronizedRef, TxRef } from 'effect';
import { SecureRandom } from 'effect/crypto';
import { SshError } from '#/errors';
import { Mux } from '#/protocol/mux';

// --- [TYPES] ---------------------------------------------------------------------------

type SubsystemChannel = Effect.Success<ReturnType<Mux['subsystem']>>;
type SendArg = Parameters<SubsystemChannel['send']>[1];

interface TransferOptions {
    readonly followSymlinks?: boolean | undefined;
    readonly concurrency?: number | undefined;
}

interface Attrs {
    readonly size?: bigint | undefined;
    readonly uid?: number | undefined;
    readonly gid?: number | undefined;
    readonly mode?: number | undefined;
    readonly atime?: Date | number | undefined;
    readonly mtime?: Date | number | undefined;
}

// --- [CONSTANTS] -----------------------------------------------------------------------

const maxUint32 = 0xff_ff_ff_ff;
const maxFrame = 4 * 1024 * 1024;
const wireVersion = 3;
const pipelineConcurrency = 16;
const firstId = 1;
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
} satisfies Record.ReadonlyRecord<FileSystem.OpenFlag, number>;
const attr = { size: 0x01, uidgid: 0x02, permissions: 0x04, acmodtime: 0x08, extended: 0x80_00_00_00 } as const;
const ext = { limits: 'limits@openssh.com', posixRename: 'posix-rename@openssh.com', hardlink: 'hardlink@openssh.com', fsync: 'fsync@openssh.com', copyData: 'copy-data', statvfs: 'statvfs@openssh.com' } as const;
const defaultLimits = { maxPacketLength: 256 * 1024, maxReadLength: 32 * 1024, maxWriteLength: 32 * 1024, maxOpenHandles: 64 };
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
const statvfsFields = Struct.Record(['bsize', 'frsize', 'blocks', 'bfree', 'bavail', 'files', 'ffree', 'favail', 'fsid', 'flag', 'namemax'], undefined);

// --- [CODECS] --------------------------------------------------------------------------

const handleBudget = (maxOpenHandles: number, cap: number) => Order.clamp(Order.Number)(cap, { minimum: 1, maximum: Math.max(1, maxOpenHandles - 2) });
const appends = (flag: FileSystem.OpenFlag) => (openFlags[flag] & flags.append) !== 0;

const readHeader = (frame: Uint8Array) => {
    const reader = new SshReader(frame);
    const type = reader.readUint8();
    const id = reader.readUint32();
    return { id, type, payload: frame.subarray(reader.getOffset()) };
};

const toUnixSeconds = (value: Date | number) =>
    (Predicate.isNumber(value) ? Option.some(Math.floor(value)) : Option.map(DateTime.make(value), DateTime.toEpochSeconds)).pipe(
        Option.filter(Order.isBetween(Order.Number)({ minimum: 0, maximum: maxUint32 })),
        Option.map((seconds) => seconds >>> 0),
    );

const readAttrs = (reader: SshReader): FileSystem.File.Info => {
    const mask = reader.readUint32();
    const read = <A>(flag: number, fallback: A, decode: () => A) => ((mask & flag) === 0 ? fallback : decode());
    const readPair = <A>(flag: number, decode: () => A): readonly [Option.Option<A>, Option.Option<A>] => ((mask & flag) === 0 ? [Option.none(), Option.none()] : [Option.some(decode()), Option.some(decode())]);
    const size = read(attr.size, 0n, () => reader.readUint64());
    const [uid, gid] = readPair(attr.uidgid, () => reader.readUint32());
    const mode = read(attr.permissions, 0, () => reader.readUint32());
    const [atime, mtime] = readPair(attr.acmodtime, () => DateTime.toDateUtc(DateTime.fromEpochSeconds(reader.readUint32())));
    Iterator.from(Iterable.range(0))
        .take(2 * read(attr.extended, 0, () => reader.readUint32()))
        .forEach(() => {
            readBytes(reader);
        });
    return { type: fileTypes.get(mode & constants.S_IFMT) ?? 'Unknown', mtime, atime, birthtime: Option.none(), dev: 0n, ino: Option.none(), mode, nlink: Option.none(), uid, gid, rdev: Option.none(), size: ByteSize.bytes(size), blksize: Option.none(), blocks: Option.none() };
};

const readBytes = (reader: SshReader) => reader.readBytes(reader.readUint32());

const replyCodec = <A>(type: number, detail: string, read: (reader: SshReader) => A) => ({ type, detail, decode: (reader: SshReader) => Result.try(() => read(reader)) });
const extendedReply = <A>(name: string, read: (reader: SshReader) => A) => ({
    type: packet.extendedReply,
    detail: `malformed ${name} reply`,
    decode: (reader: SshReader) =>
        Result.try(() => read(reader)).pipe(
            Result.filterOrFail(
                () => reader.remaining() === 0,
                () => `trailing ${name} bytes ${reader.remaining()}`,
            ),
        ),
});

const clampLimit = (value: bigint, fallback: number, bounds: { readonly minimum: number; readonly maximum: number }) => (value <= 0n ? fallback : Number(Order.clamp(Order.BigInt)(value, { minimum: BigInt(bounds.minimum), maximum: BigInt(bounds.maximum) })));

const replies = {
    status: replyCodec(packet.status, 'malformed sftp status', (reader) => ({ code: reader.readUint32(), detail: reader.remaining() > 0 ? reader.readString() : '' })),
    handle: replyCodec(packet.handle, 'malformed handle', readBytes),
    data: replyCodec(packet.data, 'malformed data reply', readBytes),
    attrs: replyCodec(packet.attrs, 'malformed attrs', readAttrs),
    name: {
        type: packet.name,
        detail: 'malformed name reply',
        decode: (reader: SshReader) =>
            Result.flatMap(
                Result.try(() => reader.readUint32()),
                (count) => (count < 1 ? Result.fail('empty name reply') : Result.try(() => reader.readString())),
            ),
    },
    directory: replyCodec(packet.name, 'malformed readdir reply', (reader) => {
        const count = reader.readUint32();
        return count === 0
            ? Option.none()
            : Option.some(
                  Iterator.from(Iterable.range(0))
                      .take(count)
                      .map(() => ({ name: reader.readString(), longname: reader.readString(), info: readAttrs(reader) }))
                      .filter(({ name }) => name !== '.' && name !== '..')
                      .toArray(),
              );
    }),
    statvfs: extendedReply('statvfs', (reader) => Record.map(statvfsFields, () => reader.readUint64())),
    limits: extendedReply('limits', (reader) => {
        const maxPacketLength = clampLimit(reader.readUint64(), defaultLimits.maxPacketLength, { minimum: 32 * 1024, maximum: maxFrame });
        const maxPayload = Order.clamp(Order.Number)(maxPacketLength - 1024, { minimum: 1024, maximum: defaultLimits.maxPacketLength });
        const payloadLimit = (fallback: number) => clampLimit(reader.readUint64(), Math.min(fallback, maxPayload), { minimum: 1024, maximum: maxPayload });
        return { maxPacketLength, maxReadLength: payloadLimit(defaultLimits.maxReadLength), maxWriteLength: payloadLimit(defaultLimits.maxWriteLength), maxOpenHandles: clampLimit(reader.readUint64(), defaultLimits.maxOpenHandles, { minimum: 1, maximum: 1024 }) };
    }),
};

const readReply = <A>(response: ReturnType<typeof readHeader>, expected: ReturnType<typeof replyCodec<A>>, subject: string): Result.Result<A, SshError> => {
    const reader = new SshReader(response.payload);
    const decode = <Value>(contract: ReturnType<typeof replyCodec<Value>>) => contract.decode(reader).pipe(Result.mapError(SshError.from({ _tag: 'Protocol', detail: contract.detail }, subject)));
    return Match.value(response.type).pipe(
        Match.when(expected.type, () => decode(expected)),
        Match.when(packet.status, () => decode(replies.status).pipe(Result.flatMap(({ code, detail }) => Result.fail(SshError.of({ _tag: 'Sftp', code, detail }, subject))))),
        Match.orElse((actual) => Result.fail(SshError.of({ _tag: 'Protocol', detail: `expected ${expected.type}, got ${actual}` }, subject))),
    );
};

// --- [STATUS] --------------------------------------------------------------------------

const isMissingCode = (code: number) => code === sftpStatuses.noSuchFile.code || code === sftpStatuses.noSuchPath.code || code === sftpStatuses.notDirectory.code;

const absentWhen =
    (accept: Predicate.Predicate<number>) =>
    <A, R>(effect: Effect.Effect<A, SshError, R>) =>
        effect.pipe(
            Effect.asSome,
            Effect.catchReason('SshError', 'Sftp', (reason, error) => (accept(reason.code) ? Effect.succeed(Option.none<A>()) : error)),
        );
const endOfFile = absentWhen((code) => code === sftpStatuses.eof.code);

const offsets = (chunkSize: number, length: number) =>
    Iterable.take(
        Iterable.makeBy((index) => index * chunkSize),
        Math.ceil(length / chunkSize),
    );

const readChunks = (read: Effect.Success<ReturnType<Sftp['open']>>['read'], { chunkSize, start, bytesToRead }: { readonly chunkSize: number; readonly start: bigint; readonly bytesToRead?: bigint | undefined }) =>
    Stream.unfold({ offset: start, remaining: bytesToRead }, ({ offset, remaining }) => {
        const length = remaining === undefined ? chunkSize : Number(Order.min(Order.BigInt)(remaining, BigInt(chunkSize)));
        return length <= 0 ? Effect.undefined : read(offset, length).pipe(Effect.map(Option.map((bytes) => [bytes, { offset: offset + BigInt(bytes.length), remaining: remaining === undefined ? undefined : remaining - BigInt(bytes.length) }] as const)), Effect.map(Option.getOrUndefined));
    });

// --- [SERVICES] ------------------------------------------------------------------------

const sessionLink = (channel: SubsystemChannel) => ({ channel, writeLock: Semaphore.makeUnsafe(1), state: TxRef.makeUnsafe({ nextId: firstId, closed: Option.none<SshError>(), pending: HashMap.empty<number, Deferred.Deferred<ReturnType<typeof readHeader>, SshError>>() }) });

class Sftp {
    // --- [CONSTRUCTORS]

    static readonly open = Effect.fn('Sftp.open')(function* (mux: Mux) {
        const [channel, posix] = yield* Effect.all([mux.subsystem('sftp', maxFrame), Layer.build(layerPosix)]);
        const link = sessionLink(channel);
        const handshake = Effect.gen(function* () {
            yield* channel.send(packet.init, wireVersion);
            const extensions = yield* channel.nextFrame.pipe(
                Effect.flatMap((frame) => {
                    const reader = new SshReader(frame);
                    const malformed = SshError.from({ _tag: 'Protocol', detail: 'malformed sftp version' }, mux.subject);
                    return Effect.try({ try: () => reader.readUint8() === packet.version && reader.readUint32() === wireVersion, catch: malformed }).pipe(
                        Effect.filterOrFail(Function.identity, malformed),
                        Effect.andThen(Effect.try({ try: () => Record.fromEntries(Iterable.unfold(reader, (rest) => (rest.remaining() > 0 ? Option.some([[rest.readString(), rest.readString()] as const, rest] as const) : Option.none()))), catch: malformed })),
                    );
                }),
            );
            const fields = { subject: mux.subject, path: Context.get(posix, Path.Path), extensions };
            const draft = new Sftp({ ...fields, limits: defaultLimits }, link);
            yield* Effect.addFinalizer(() => draft.failAll(draft.closed()));
            yield* Effect.forever(draft.dispatch).pipe(Effect.catch(draft.failAll), Effect.tapCause(Effect.logError), Effect.ensuring(Effect.suspend(() => draft.failAll(draft.closed()))), Effect.forkScoped);
            const limits = yield* draft.hasExt(ext.limits) ? draft.request(packet.extended, replies.limits, ext.limits).pipe(Effect.catchReason('SshError', 'Sftp', () => Effect.succeed(defaultLimits))) : Effect.succeed(defaultLimits);
            return new Sftp({ ...fields, limits }, link);
        });
        return yield* Effect.timeoutOrElse(handshake, { duration: mux.timeout, orElse: SshError.from({ _tag: 'Unreachable' }, mux.subject) });
    }, Mux.scoped);

    readonly subject: string;
    readonly path: Path.Path;
    readonly extensions: Record.ReadonlyRecord<string, string>;
    readonly limits: Readonly<typeof defaultLimits>;
    readonly #link: ReturnType<typeof sessionLink>;

    private constructor(fields: Pick<Sftp, 'subject' | 'path' | 'extensions' | 'limits'>, link: ReturnType<typeof sessionLink>) {
        this.subject = fields.subject;
        this.path = fields.path;
        this.extensions = fields.extensions;
        this.limits = fields.limits;
        this.#link = link;
    }

    // --- [METHODS]

    readonly stat = (remotePath: string) => this.request(packet.stat, replies.attrs, remotePath);
    readonly lstat = (remotePath: string) => this.request(packet.lstat, replies.attrs, remotePath);
    readonly setStat = (remotePath: string, attrs: Attrs) => Effect.flatMap(this.encode(attrs), (encoded) => this.ok(packet.setstat, remotePath, encoded));
    readonly realPath = (remotePath: string) => this.request(packet.realpath, replies.name, remotePath);
    readonly readLink = (remotePath: string) => this.request(packet.readlink, replies.name, remotePath);

    readonly open = (remotePath: string, flag: FileSystem.OpenFlag = 'r', attrs?: Attrs) =>
        Effect.map(this.openRaw(remotePath, openFlags[flag], attrs), (handle) => ({
            read: (offset: bigint, length: number) => {
                const requested = Math.min(length, this.limits.maxReadLength);
                return (offset < 0n || !Number.isInteger(length) || length < 0 ? SshError.of({ _tag: 'Protocol', detail: `invalid read offset/length (${offset}, ${length})` }, this.subject) : Effect.void).pipe(
                    Effect.andThen(length > 0 ? endOfFile(this.request(packet.read, replies.data, handle, offset, requested)) : Effect.succeedNone),
                    Effect.map(Option.filter((bytes: Uint8Array) => bytes.length > 0)),
                    Effect.map(Option.map((bytes) => bytes.subarray(0, requested))),
                );
            },
            write: (offset: bigint, data: Uint8Array, concurrency = 1) =>
                (offset < 0n ? SshError.of({ _tag: 'Protocol', detail: `invalid write offset ${offset}` }, this.subject) : Effect.void).pipe(
                    Effect.andThen(Effect.forEach(offsets(this.limits.maxWriteLength, data.length), (written) => this.ok(packet.write, handle, offset + BigInt(written), data.subarray(written, written + this.limits.maxWriteLength)), { concurrency, discard: true })),
                ),
            stat: this.request(packet.fstat, replies.attrs, handle),
            setStat: (nextAttrs: Attrs) => Effect.flatMap(this.encode(nextAttrs), (encoded) => this.ok(packet.fsetstat, handle, encoded)),
            sync: this.requireExt(ext.fsync, () => this.ok(packet.extended, ext.fsync, handle)),
        }));

    readonly openRaw = (remotePath: string, pflags: number, attrs?: Attrs) => this.scopedHandle(Effect.flatMap(this.encode(attrs), (encoded) => this.request(packet.open, replies.handle, remotePath, pflags, encoded)).pipe((pflags & flags.excl) === 0 ? Function.identity : this.refineExistsFailure(remotePath)));

    readonly openDirRaw = (remotePath: string) => this.scopedHandle(this.request(packet.opendir, replies.handle, remotePath));

    readonly readFile = Effect.fnUntraced(
        { self: this },
        function* (this: Sftp, remotePath: string) {
            const handle = yield* this.open(remotePath, 'r');
            const { size } = yield* Effect.filterOrFail(handle.stat, Function.flow(Struct.get('size'), Predicate.not(ByteSize.isGreaterThan(ByteSize.gibibytes(2)))), ({ size: held }) => SshError.of({ _tag: 'Protocol', detail: `file size ${ByteSize.format(held)} exceeds readFile limit` }, this.subject));
            const chunkSize = this.limits.maxReadLength;
            const total = ByteSize.toNumberUnsafe(size);
            const readLength = (offset: number) => Math.min(chunkSize, total - offset);
            const results = yield* Effect.forEach(offsets(chunkSize, total), (offset) => handle.read(BigInt(offset), readLength(offset)), { concurrency: pipelineConcurrency });
            const shortIndex = Array.findFirstIndex(results, (part, index) => !Option.exists(part, (bytes) => bytes.length >= readLength(index * chunkSize)));
            const [prefix, resumeAt] = Option.match(shortIndex, { onNone: () => [results, ByteSize.toBigInt(size)] as const, onSome: (index) => [results.slice(0, index), BigInt(index) * BigInt(chunkSize)] as const });
            const tail = yield* readChunks(handle.read, { chunkSize, start: resumeAt }).pipe(Stream.runCollect);
            return Bytes.concat([...Array.getSomes(prefix), ...tail]);
        },
        Effect.scoped,
    );

    readonly writeFile = Effect.fnUntraced(
        { self: this },
        function* (this: Sftp, remotePath: string, data: Uint8Array, options?: Parameters<FileSystem.FileSystem['writeFile']>[2]) {
            const flag = options?.flag ?? 'w';
            const handle = yield* this.open(remotePath, flag, { mode: options?.mode });
            const isAppend = appends(flag);
            const baseOffset = data.length > 0 && isAppend ? ByteSize.toBigInt((yield* handle.stat).size) : 0n;
            yield* handle.write(baseOffset, data, isAppend ? 1 : pipelineConcurrency);
        },
        Effect.scoped,
    );

    readonly readStream = Effect.fnUntraced(
        { self: this },
        function* (this: Sftp, remotePath: string, options?: { readonly offset?: bigint | undefined; readonly bytesToRead?: bigint | undefined; readonly chunkSize?: number | undefined }) {
            const { offset = 0n, bytesToRead, chunkSize = this.limits.maxReadLength } = options ?? {};
            yield* Effect.filterOrFail(Effect.succeed(chunkSize), (chunk) => offset >= 0n && (bytesToRead === undefined || bytesToRead >= 0n) && Number.isInteger(chunk) && chunk > 0, SshError.from({ _tag: 'Protocol', detail: 'invalid readStream bounds' }, this.subject));
            const { read } = yield* this.open(remotePath, 'r');
            return readChunks(read, { chunkSize: Math.min(chunkSize, this.limits.maxReadLength), start: offset, bytesToRead });
        },
        Stream.unwrap,
    );

    readonly writeSink = Effect.fnUntraced(
        { self: this },
        function* (this: Sftp, remotePath: string, options?: Parameters<FileSystem.FileSystem['writeFile']>[2]) {
            const flag = options?.flag ?? 'w';
            const handle = yield* this.open(remotePath, flag, { mode: options?.mode });
            const start = appends(flag) ? ByteSize.toBigInt((yield* handle.stat).size) : 0n;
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
            return yield* Stream.paginate(undefined, () => this.request(packet.readdir, replies.directory, handle).pipe(endOfFile, Effect.map(Option.flatten), Effect.map(Option.match({ onNone: () => [[], Option.none()] as const, onSome: (entries) => [entries, Option.some(undefined)] as const })))).pipe(
                Stream.runCollect,
            );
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
        const gate = Semaphore.makeUnsafe(handleBudget(this.limits.maxOpenHandles, 8));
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
                                Effect.flatMap(Option.match({ onSome: (found) => Effect.succeed(this.path.join(found, ...tail.toReversed())), onNone: () => resolve(this.path.dirname(probe), [...tail, this.path.basename(probe)]) })),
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
                    const gate = Semaphore.makeUnsafe(Math.max(1, Math.floor(handleBudget(this.limits.maxOpenHandles, 8) / 2)));
                    const remote = sftpTransferEndpoint(this, gate, false, (operation, path) => operation.pipe(mapFsError('copy', path)));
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
                    const isAppend = appends(flag);
                    const handle = yield* this.open(remotePath, flag, { mode }).pipe(mapFsError('open', remotePath));
                    const cursor = SynchronizedRef.makeUnsafe(0n);
                    const readRange = (size: number, position: bigint | undefined, method: 'read' | 'readAlloc'): Effect.Effect<Option.Option<Uint8Array>, PlatformError.PlatformError> =>
                        Match.value({ position, size }).pipe(
                            Match.when(
                                ({ position: at }) => at !== undefined && at < 0n,
                                ({ position: at }) => PlatformError.badArgument({ module: 'FileSystem', method, description: `negative position: ${at}` }),
                            ),
                            Match.when({ size: 0 }, () => Effect.succeedNone),
                            Match.when({ position: Predicate.isBigInt }, ({ position: at }) => handle.read(at, size).pipe(mapFsError(method, remotePath))),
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
                                        buffer.set(bytes);
                                        return bytes.length;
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
    private readonly scopedHandle = (open: Effect.Effect<Uint8Array, SshError>) => Effect.acquireRelease(open, (handle) => Effect.ignore(this.ok(packet.close, handle)));

    private readonly failAll = (error: SshError) =>
        this.#link.state.pipe(
            TxRef.modify((state) => [HashMap.values(state.pending), { ...state, closed: Option.orElseSome(state.closed, Function.constant(error)), pending: HashMap.empty() }]),
            Effect.tx,
            Effect.flatMap(Effect.forEach(Deferred.fail(error), { discard: true })),
        );

    private readonly dispatch = Effect.gen({ self: this }, function* () {
        const frame = yield* Effect.filterOrFail(
            this.#link.channel.nextFrame,
            (held) => held.length >= Uint8Array.BYTES_PER_ELEMENT + Uint32Array.BYTES_PER_ELEMENT,
            (held) => SshError.of({ _tag: 'Protocol', detail: `sftp packet ${held[0] ?? 0} missing id` }, this.subject),
        );
        const reply = readHeader(frame);
        const waiter = yield* Effect.tx(TxRef.modify(this.#link.state, (state) => [HashMap.get(state.pending, reply.id), { ...state, pending: HashMap.remove(state.pending, reply.id) }]));
        yield* waiter.pipe(
            Option.map((deferred) => Deferred.succeed(deferred, reply)),
            Effect.transposeOption,
        );
    });

    private request<A>(type: number, reply: Parameters<typeof readReply<A>>[1], ...args: readonly SendArg[]): Effect.Effect<A, SshError> {
        return Effect.uninterruptibleMask(
            Effect.fnUntraced({ self: this }, function* (this: Sftp, restore) {
                const deferred = Deferred.makeUnsafe<ReturnType<typeof readHeader>, SshError>();
                const id = yield* Effect.tx(
                    Effect.gen({ self: this }, function* () {
                        const state = yield* TxRef.get(this.#link.state).pipe(Effect.tap(({ closed }) => closed.pipe(Option.map(Effect.fail), Effect.transposeOption)));
                        const free = yield* pipe(
                            Iterable.range(0, Math.min(HashMap.size(state.pending), maxUint32 - 1)),
                            Iterable.map((offset) => ((state.nextId - firstId + offset) % maxUint32) + firstId),
                            Iterable.findFirst((candidate) => !HashMap.has(state.pending, candidate)),
                            Effect.fromOption,
                            Effect.mapError(SshError.from({ _tag: 'Protocol', detail: 'sftp request id space exhausted' }, this.subject)),
                        );
                        yield* TxRef.set(this.#link.state, { ...state, nextId: (free % maxUint32) + firstId, pending: HashMap.set(state.pending, free, deferred) });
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
        ).pipe(Effect.flatMap((response) => Effect.fromResult(readReply(response, reply, this.subject))));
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

    private encode(attrs: Attrs = {}) {
        const { size, mode, uid, gid, atime, mtime } = attrs;
        const ids = (uid ?? gid) === undefined ? [] : [uid ?? maxUint32, gid ?? maxUint32];
        return Option.fromUndefinedOr(atime ?? mtime).pipe(
            Option.map((first) => Result.fromOption(Option.all([toUnixSeconds(first), toUnixSeconds(mtime ?? first)]), Function.constant('invalid timestamp'))),
            Result.transposeOption,
            Result.map((timestamps) => {
                const times = Option.getOrElse(timestamps, () => [] as const);
                const words = [...ids, ...Array.fromNullishOr(mode), ...times];
                const writer = new SshWriter((1 + words.length) * Uint32Array.BYTES_PER_ELEMENT + (size === undefined ? 0 : BigUint64Array.BYTES_PER_ELEMENT));
                writer.writeUint32((size === undefined ? 0 : attr.size) | (ids.length === 0 ? 0 : attr.uidgid) | (mode === undefined ? 0 : attr.permissions) | (times.length === 0 ? 0 : attr.acmodtime));
                Array.fromNullishOr(size).forEach((bytes) => writer.writeUint64(bytes));
                words.forEach((value) => writer.writeUint32(value));
                return { raw: writer.toUint8Array() };
            }),
            Result.mapError((detail) => SshError.of({ _tag: 'Sftp', code: sftpStatuses.invalidParameter.code, detail }, this.subject)),
            Effect.fromResult,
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
        const gate = Semaphore.makeUnsafe(handleBudget(this.limits.maxOpenHandles, options?.concurrency ?? 4));
        const follow = options?.followSymlinks ?? true;
        const remote = sftpTransferEndpoint<SshError>(this, gate, follow, Function.identity);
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

// --- [FILE_SYSTEM] ---------------------------------------------------------------------

type TransferEndpoint<E> = Omit<ReturnType<typeof sftpTransferEndpoint<E>>, 'directoryKey' | 'readdir'> & { readonly readdir: (path: string) => Effect.Effect<readonly string[], E>; readonly directoryKey?: ((from: string, info: FileSystem.File.Info) => Effect.Effect<Option.Option<string>, E>) | undefined };

// --- [OPERATIONS] ----------------------------------------------------------------------

const toSftpPlatformError = (error: SshError, method: string, path?: string) =>
    Mux.toPlatformError(error, {
        module: 'FileSystem',
        method,
        pathOrDescriptor: path,
        onSftp: (code) =>
            code === sftpStatuses.invalidParameter.code
                ? PlatformError.badArgument({ module: 'FileSystem', method, description: error.message, cause: error })
                : PlatformError.systemError({ _tag: sftpTags.get(code) ?? 'Unknown', module: 'FileSystem', method, description: error.message, ...(path !== undefined && { pathOrDescriptor: path }), cause: error }),
    });

const mapFsError = (method: string, path?: string) => Effect.mapError((error: SshError) => toSftpPlatformError(error, method, path));

const truncateSize = (length = 0) => (Number.isInteger(length) && length >= 0 ? Effect.succeed(length) : Effect.fail(PlatformError.badArgument({ module: 'FileSystem', method: 'truncate', description: `invalid truncate length: ${length}` }))).pipe(Effect.map(BigInt));

const sftpTransferEndpoint = <E>(sftp: Sftp, gate: Semaphore.Semaphore, follow: boolean, adapt: <A>(operation: Effect.Effect<A, SshError>, path: string) => Effect.Effect<A, E>) => ({
    stat: (path: string) => adapt(follow ? sftp.stat(path) : sftp.lstat(path), path),
    lstatOpt: (path: string) => adapt(absentWhen(isMissingCode)(sftp.lstat(path)), path),
    readLink: (path: string) => adapt(sftp.readLink(path), path),
    remove: (path: string) => adapt(sftp.remove(path, { force: true }), path),
    symlink: (target: string, linkPath: string) => adapt(sftp.symlink(target, linkPath), linkPath),
    mkdir: (path: string, mode: number) => adapt(sftp.makeDirectory(path, { recursive: true, mode }), path),
    readdir: (path: string) => adapt(gate.withPermit(sftp.readDirectory(path)).pipe(Effect.map(Array.map(Struct.get('name')))), path),
    join: sftp.path.join,
    setMode: (path: string, mode: number) => adapt(sftp.setStat(path, { mode }), path),
    directoryKey: follow ? (path: string) => adapt(Effect.asSome(sftp.realPath(path)), path) : undefined,
});

// --- [TRANSFERS] -----------------------------------------------------------------------

const permissions = ({ mode }: FileSystem.File.Info) => (mode === 0 ? Option.none() : Option.some(mode & 0o777));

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
    const { source, dest, onExists, onCycle, copyFile, onUnsupported } = ops;
    const info = node.info ?? (yield* source.stat(from));
    const existing = yield* dest.lstatOpt(to);
    yield* Option.isSome(existing) ? (onExists?.(to) ?? Effect.void) : Effect.void;
    const after = () => ops.afterNode?.(to, info) ?? Effect.void;
    yield* Match.value(info.type).pipe(
        Match.when('SymbolicLink', () =>
            source.readLink(from).pipe(
                Effect.tap(() => (Option.isSome(existing) ? dest.remove(to) : Effect.void)),
                Effect.flatMap((target) => dest.symlink(target, to)),
            ),
        ),
        Match.when('Directory', () =>
            Effect.gen(function* () {
                const mode = Option.getOrElse(permissions(info), () => 0o755);
                const key = yield* source.directoryKey?.(from, info) ?? Effect.succeedNone;
                yield* Option.exists(key, (value) => HashSet.has(ancestors, value)) ? (onCycle?.(from) ?? Effect.void) : Effect.void;
                const parents = Option.match(key, { onNone: () => ancestors, onSome: (value) => HashSet.add(ancestors, value) });
                yield* dest.mkdir(to, mode | 0o700);
                const entries = yield* source.readdir(from);
                yield* Effect.forEach(entries, (entry) => transferTree(ops, { from: source.join(from, entry), to: dest.join(to, entry) }, parents), { concurrency: 'unbounded', discard: true });
                yield* (mode & 0o700) === 0o700 ? Effect.void : dest.setMode(to, mode);
                yield* after();
            }),
        ),
        Match.when('File', () =>
            (Option.exists(existing, ({ type }) => type === 'SymbolicLink') ? dest.remove(to) : Effect.void).pipe(
                Effect.andThen(
                    copyFile(
                        from,
                        to,
                        Option.getOrElse(permissions(info), () => 0o644),
                    ),
                ),
                Effect.andThen(after),
            ),
        ),
        Match.orElse((type) => onUnsupported(from, type)),
    );
});

// --- [EXPORTS] -------------------------------------------------------------------------

export { Sftp };
