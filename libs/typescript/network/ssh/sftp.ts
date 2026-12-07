import * as NodePath from '@effect/platform-node/NodePath';
import { ATTR_SERVER_ADDRESS } from '@opentelemetry/semantic-conventions';
import { SshReader } from '@peculiar/ssh';
import { Array, ByteSize, Bytes, Context, Deferred, Duration, Effect, FileSystem, Function, HashMap, Layer, Match, Option, Order, Path, type PlatformError, type Record, Result, type Scope, Semaphore, Sink, Stream, Struct, TxRef } from 'effect';
import { SshError } from '#/error';
import { Mux } from '#/mux';
import { SftpFileSystem } from '#/sftp-filesystem';
import { SftpWire } from '#/sftp-wire';
import { TreeTransfer } from '#/tree-transfer';

// --- [TYPES] ---------------------------------------------------------------------------

type SubsystemChannel = Effect.Success<ReturnType<typeof Mux.subsystem>>;
type SendArg = Parameters<SubsystemChannel['send']>[1];
type Attrs = Parameters<typeof SftpWire.encodeAttrs>[0];
type Limits = typeof SftpWire.protocol.defaultLimits;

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

// --- [CONSTANTS] -----------------------------------------------------------------------

const { packet, flags, ext, defaultLimits, maxFrameHardCap, pipelineConcurrency } = SftpWire.protocol;

// --- [SERVICES] ------------------------------------------------------------------------

class Sftp {
    // --- [STATE]

    readonly extensions: Record.ReadonlyRecord<string, string>;
    readonly subject: string;
    readonly path: Path.Path;
    private negotiatedLimits: Limits = defaultLimits;
    private readonly channel: SubsystemChannel;
    private readonly writeLock = Semaphore.makeUnsafe(1);
    private readonly sessionState = TxRef.makeUnsafe<SessionState>({ nextId: 1, closed: Option.none(), pending: HashMap.empty() });

    get limits(): Limits {
        return this.negotiatedLimits;
    }

    // --- [CONSTRUCTORS]

    static readonly open = Effect.fn('Sftp.open')(function* (control: string, subject: string, options?: { readonly timeout?: Duration.Input | undefined }) {
        const timeout = options?.timeout ?? Duration.infinity;
        const [channel, posixContext] = yield* Effect.all([Mux.subsystem(control, subject, 'sftp', { maxFrame: maxFrameHardCap, timeout }), Layer.build(NodePath.layerPosix)]);
        const path = Context.get(posixContext, Path.Path);
        const handshake = Effect.gen(function* () {
            yield* channel.send(packet.init, SftpWire.protocol.version);
            const extensions = yield* Effect.fromResult(SftpWire.parseVersionFrame(yield* channel.nextFrame, subject, (bytes) => new SshReader(bytes)));
            const session = new Sftp(channel, subject, path, extensions);
            const close = () => session.failAll(session.sessionClosed());
            yield* Effect.addFinalizer(close);
            yield* Effect.forever(session.dispatchOnce).pipe(Effect.catch(session.failAll), Effect.tapCause(Effect.logError), Effect.ensuring(Effect.suspend(close)), Effect.forkScoped);
            session.negotiatedLimits = session.hasExt(ext.limits) ? yield* session.rpcDecode(packet.extended, packet.extendedReply, 'malformed limits reply', SftpWire.readLimits, ext.limits).pipe(Effect.catchReason('SshError', 'Sftp', Function.constant(Effect.succeed(defaultLimits)))) : defaultLimits;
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

    readonly stat = (remotePath: string) => this.rpcDecode(packet.stat, packet.attrs, 'malformed attrs', SftpWire.readAttrs, remotePath);
    readonly lstat = (remotePath: string) => this.rpcDecode(packet.lstat, packet.attrs, 'malformed attrs', SftpWire.readAttrs, remotePath);
    readonly setStat = (remotePath: string, attrs: Attrs) => this.withAttrs(attrs, (encoded) => this.rpcOk(packet.setstat, remotePath, encoded));
    readonly realPath = (remotePath: string) => this.rpcDecode(packet.realpath, packet.name, 'malformed name reply', SftpWire.readFirstName, remotePath);
    readonly readLink = (remotePath: string) => this.rpcDecode(packet.readlink, packet.name, 'malformed name reply', SftpWire.readFirstName, remotePath);

    readonly open = (remotePath: string, flag: FileSystem.OpenFlag = 'r', attrs?: Attrs) =>
        Effect.map(this.openRaw(remotePath, SftpWire.openFlagTable[flag], attrs), (handle) => ({
            read: (offset: bigint, length: number) => this.readHandleChunk(handle, offset, length),
            write: (offset: bigint, data: Uint8Array) => this.writeHandleChunk(handle, offset, data),
            stat: this.rpcDecode(packet.fstat, packet.attrs, 'malformed attrs', SftpWire.readAttrs, handle),
            setStat: (nextAttrs: Attrs) => this.withAttrs(nextAttrs, (encoded) => this.rpcOk(packet.fsetstat, handle, encoded)),
            sync: this.requireExt(ext.fsync, () => this.rpcOk(packet.extended, ext.fsync, handle)),
        }));

    readonly openRaw = (remotePath: string, openFlags: number, attrs?: Attrs) => {
        const refine = (openFlags & flags.excl) === 0 ? Function.identity : this.refineExistsFailure(remotePath);
        return Effect.acquireRelease(
            this.withAttrs(attrs, (encoded) => this.rpcDecode(packet.open, packet.handle, 'malformed handle', SftpWire.readHandle, remotePath, openFlags, encoded).pipe(refine)),
            (handle) => Effect.ignore(this.rpcOk(packet.close, handle)),
        );
    };

    readonly openDirRaw = (remotePath: string) => Effect.acquireRelease(this.rpcDecode(packet.opendir, packet.handle, 'malformed handle', SftpWire.readHandle, remotePath), (handle) => Effect.ignore(this.rpcOk(packet.close, handle)));

    readonly readFile = Effect.fnUntraced(
        { self: this },
        function* (this: Sftp, remotePath: string) {
            const handle = yield* this.open(remotePath, 'r');
            const { size } = yield* handle.stat;
            yield* ByteSize.isGreaterThan(size, ByteSize.gibibytes(2)) ? SshError.of({ _tag: 'Protocol', detail: `file size ${ByteSize.format(size)} exceeds readFile limit` }, this.subject)() : Effect.void;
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
            const handle = yield* this.openRaw(remotePath, SftpWire.openFlagTable[flag], { mode: options?.mode });
            const isAppend = (SftpWire.openFlagTable[flag] & flags.append) !== 0;
            const baseOffset = data.length > 0 && isAppend ? ByteSize.toBigInt((yield* this.rpcDecode(packet.fstat, packet.attrs, 'malformed attrs', SftpWire.readAttrs, handle)).size) : 0n;
            yield* data.length > 0 ? this.writeHandleChunk(handle, baseOffset, data, isAppend ? 1 : pipelineConcurrency) : Effect.void;
        },
        Effect.scoped,
    );

    readonly readStream = Effect.fnUntraced(
        { self: this },
        function* (this: Sftp, remotePath: string, options?: { readonly offset?: bigint | undefined; readonly bytesToRead?: bigint | undefined; readonly chunkSize?: number | undefined }) {
            const startOffset = options?.offset ?? 0n;
            const remaining = options?.bytesToRead;
            const requestedChunk = options?.chunkSize ?? this.limits.maxReadLength;
            yield* startOffset >= 0n && (remaining === undefined || remaining >= 0n) && Number.isInteger(requestedChunk) && requestedChunk > 0 ? Effect.void : SshError.of({ _tag: 'Protocol', detail: 'invalid readStream bounds' }, this.subject)();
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
            const start = (SftpWire.openFlagTable[flag] & flags.append) === 0 ? 0n : ByteSize.toBigInt((yield* handle.stat).size);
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
                    const batch = Option.flatten(yield* this.rpcOrEof(packet.readdir, packet.name, 'malformed readdir reply', SftpWire.readDirBatch, handle));
                    return Option.match(batch, { onNone: () => [[], Option.none()] as const, onSome: (entries) => [entries, Option.some(undefined)] as const });
                }),
            ).pipe(Stream.runCollect);
        },
        Effect.scoped,
    );

    readonly makeDirectory = Effect.fnUntraced({ self: this }, function* (this: Sftp, remotePath: string, options?: Parameters<FileSystem.FileSystem['makeDirectory']>[1]): Effect.fn.Return<void, SshError> {
        const makeSingle = (target: string) => this.withAttrs({ mode: options?.mode }, (encoded) => this.rpcOk(packet.mkdir, target, encoded).pipe(this.refineExistsFailure(target)));
        const verifyCreatedDir = Effect.fnUntraced({ self: this }, function* (this: Sftp, _reason: unknown, error: SshError) {
            return yield* Option.exists(yield* SftpWire.probeSftp(this.stat(remotePath)), ({ type }) => type === 'Directory') ? Effect.void : error;
        });
        const createMissingDir = Effect.fnUntraced({ self: this }, function* (this: Sftp) {
            const parent = this.path.dirname(remotePath);
            yield* this.makeDirectory(parent, options).pipe(Effect.when(Effect.succeed(parent !== remotePath && parent !== '.')));
            yield* makeSingle(remotePath).pipe(Effect.catchReason('SshError', 'Sftp', verifyCreatedDir));
        });
        const makeRecursive = Effect.gen({ self: this }, function* () {
            yield* Option.match(yield* SftpWire.catchMissing(this.stat(remotePath)), {
                onSome: ({ type }) => (type === 'Directory' ? Effect.void : SshError.of({ _tag: 'Sftp', code: SshError.sftpStatus.alreadyExists, detail: `already exists: ${remotePath}` }, this.subject)()),
                onNone: createMissingDir,
            });
        });
        yield* options?.recursive === true ? makeRecursive : makeSingle(remotePath);
    });

    readonly remove = (remotePath: string, options?: Parameters<FileSystem.FileSystem['remove']>[1]) => {
        const force = options?.force === true;
        const recursive = options?.recursive === true;
        const gate = Semaphore.makeUnsafe(SftpWire.gateLimit(this.limits.maxOpenHandles, 8));
        const ignoreMissing = (effect: Effect.Effect<void, SshError>) => (force ? Effect.catchReason(effect, 'SshError', 'Sftp', (reason, error) => (SftpWire.isMissingCode(reason.code) ? Effect.void : error)) : effect);
        const removeDir = Effect.fnUntraced({ self: this }, function* (this: Sftp, target: string): Effect.fn.Return<void, SshError> {
            const removeChildren = Effect.gen({ self: this }, function* () {
                const children = yield* gate.withPermit(this.readDirectory(target)).pipe(Effect.catchReason('SshError', 'Sftp', (reason, error) => (force && SftpWire.isMissingCode(reason.code) ? Effect.succeed([]) : error)));
                yield* Effect.forEach(children, ({ name }) => walk(this.path.join(target, name)), { concurrency: 'unbounded', discard: true });
            });
            yield* removeChildren.pipe(Effect.when(Effect.succeed(recursive)));
            const refineNonEmpty = Effect.fnUntraced({ self: this }, function* (this: Sftp, error: SshError) {
                return yield* Option.exists(yield* SftpWire.probeSftp(this.readDirectory(target)), Array.isReadonlyArrayNonEmpty) ? SshError.of({ _tag: 'Sftp', code: SshError.sftpStatus.dirNotEmpty, detail: `directory not empty: ${target}` }, this.subject)() : error;
            });
            yield* this.rpcOk(packet.rmdir, target).pipe(
                ignoreMissing,
                Effect.catchReason('SshError', 'Sftp', (reason, error) => (!recursive && reason.code === SshError.sftpStatus.failure ? refineNonEmpty(error) : error)),
            );
        });
        const walk = Effect.fnUntraced({ self: this }, function* (this: Sftp, target: string): Effect.fn.Return<void, SshError> {
            return yield* Effect.result(this.lstat(target)).pipe(
                Effect.flatMap(
                    Result.match({
                        onFailure: (failure) => (force && SshError.fields.reason.guards.Sftp(failure.reason) && SftpWire.isMissingCode(failure.reason.code) ? Effect.void : failure),
                        onSuccess: ({ type }) => (type === 'Directory' ? removeDir(target) : this.rpcOk(packet.remove, target).pipe(ignoreMissing)),
                    }),
                ),
            );
        });
        return walk(remotePath);
    };

    readonly rename = (oldPath: string, newPath: string) => (this.hasExt(ext.posixRename) ? this.rpcOk(packet.extended, ext.posixRename, oldPath, newPath) : this.rpcOk(packet.rename, oldPath, newPath));
    readonly symlink = (target: string, linkPath: string) => this.rpcOk(packet.symlink, target, linkPath).pipe(this.refineExistsFailure(linkPath));
    readonly hardlink = (oldPath: string, newPath: string) => this.requireExt(ext.hardlink, () => this.rpcOk(packet.extended, ext.hardlink, oldPath, newPath).pipe(this.refineExistsFailure(newPath)));

    readonly copyRemote = Effect.fnUntraced(
        { self: this },
        function* (this: Sftp, fromPath: string, toPath: string): Effect.fn.Return<void, SshError, Scope.Scope> {
            const info = yield* this.stat(fromPath);
            yield* info.type === 'File' ? Effect.void : SshError.of({ _tag: 'Sftp', code: info.type === 'Directory' ? SshError.sftpStatus.fileIsDirectory : SshError.sftpStatus.opUnsupported, detail: `cannot copy ${info.type}: ${fromPath}` }, this.subject)();
            const [canonicalFrom, canonicalTo] = yield* Effect.all([this.realPath(fromPath), SftpWire.catchMissing(this.realPath(toPath))], { concurrency: 'unbounded' });
            const mode = info.mode === 0 ? undefined : info.mode & 0o777;
            const copyViaExt = Effect.gen({ self: this }, function* () {
                const [srcHandle, dstHandle] = yield* Effect.all([this.openRaw(fromPath, flags.read), this.openRaw(toPath, SftpWire.openFlagTable.w, { mode })]);
                return yield* this.rpcOk(packet.extended, ext.copyData, srcHandle, 0n, 0n, dstHandle, 0n);
            });
            const performCopy = this.hasExt(ext.copyData) ? copyViaExt : Stream.run(this.readStream(fromPath), this.writeSink(toPath, { mode }));
            yield* performCopy.pipe(Effect.when(Effect.succeed(!Option.contains(canonicalTo, canonicalFrom))));
        },
        Effect.scoped,
    );

    readonly statvfs = (remotePath: string) => this.requireExt(ext.statvfs, () => this.rpcDecode(packet.extended, packet.extendedReply, 'malformed statvfs reply', SftpWire.readStatVfs, ext.statvfs, remotePath), '2');
    readonly upload = Effect.fn('Sftp.upload')((localPath: string, remotePath: string, options?: TransferOptions) => this.transfer(true, localPath, remotePath, options));
    readonly download = Effect.fn('Sftp.download')((remotePath: string, localPath: string, options?: TransferOptions) => this.transfer(false, remotePath, localPath, options));
    readonly toFileSystem = (): FileSystem.FileSystem => SftpFileSystem.create(this);

    // --- [PROTOCOL]

    private sessionClosed() {
        return SshError.of({ _tag: 'Unreachable', output: 'sftp session closed' }, this.subject)();
    }

    private deletePending(id: number, deferred: Deferred.Deferred<Packet, SshError>) {
        return this.sessionState.pipe(
            TxRef.update((state) => (state.pending.pipe(HashMap.get(id), Option.contains(deferred)) ? { ...state, pending: HashMap.remove(state.pending, id) } : state)),
            Effect.tx,
        );
    }

    private readonly failAll = Effect.fnUntraced({ self: this }, function* (this: Sftp, error: SshError) {
        const waiters = yield* this.sessionState.pipe(
            TxRef.modify((state): [readonly Deferred.Deferred<Packet, SshError>[], SessionState] => [state.pending.pipe(HashMap.values, Array.fromIterable), { ...state, closed: Option.orElseSome(state.closed, Function.constant(error)), pending: HashMap.empty() }]),
            Effect.tx,
        );
        yield* Effect.forEach(waiters, (waiter) => Deferred.fail(waiter, error), { discard: true });
    });

    private readonly allocateRequest = Effect.fnUntraced({ self: this }, function* (this: Sftp, deferred: Deferred.Deferred<Packet, SshError>) {
        return yield* Effect.tx(
            Effect.gen({ self: this }, function* () {
                const state = yield* TxRef.get(this.sessionState);
                yield* Option.match(state.closed, { onNone: Function.constant(Effect.void), onSome: Effect.fail });
                yield* HashMap.size(state.pending) < SftpWire.maxUint32 ? Effect.void : SshError.of({ _tag: 'Protocol', detail: 'sftp request id space exhausted' }, this.subject)();
                const id = nextFreeRequestId(state.pending, state.nextId);
                yield* TxRef.set(this.sessionState, { ...state, nextId: (id + 1) >>> 0 || 1, pending: HashMap.set(state.pending, id, deferred) });
                return id;
            }),
        );
    });

    private readonly sendRequest = Effect.fnUntraced({ self: this }, function* (this: Sftp, type: number, deferred: Deferred.Deferred<Packet, SshError>, args: readonly SendArg[]) {
        const id = yield* this.allocateRequest(deferred);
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
        const [type, payload] = [frame[0] ?? 0, frame.subarray(1)];
        yield* payload.length >= 4 ? Effect.void : SshError.of({ _tag: 'Protocol', detail: `sftp packet ${type} missing id` }, this.subject)();
        const id = new SshReader(payload).readUint32();
        const waiter = yield* Effect.tx(
            TxRef.modify(this.sessionState, (state): [Option.Option<Deferred.Deferred<Packet, SshError>>, SessionState] => {
                const found = HashMap.get(state.pending, id);
                return [found, Option.isSome(found) ? { ...state, pending: HashMap.remove(state.pending, id) } : state];
            }),
        );
        yield* waiter.pipe(
            Option.map((deferred) => Deferred.succeed(deferred, { type, payload: payload.subarray(4) })),
            Effect.transposeOption,
        );
    });

    private hasExt(name: string, version = '1') {
        return this.extensions[name] === version;
    }

    private requireExt<A>(name: string, effect: () => Effect.Effect<A, SshError>, version = '1'): Effect.Effect<A, SshError> {
        return this.hasExt(name, version) ? effect() : SshError.of({ _tag: 'Sftp', code: SshError.sftpStatus.opUnsupported, detail: `${name} unsupported` }, this.subject)();
    }

    private rpcDecode<A>(type: number, expected: number, detail: string, decode: (reader: SshReader) => Result.Result<A, unknown>, ...args: readonly SendArg[]): Effect.Effect<A, SshError> {
        return Effect.gen({ self: this }, function* () {
            const response = yield* this.rpc(type, ...args);
            return yield* Match.value(response.type).pipe(
                Match.when(expected, () => decode(new SshReader(response.payload)).pipe(Result.mapError(SshError.of({ _tag: 'Protocol', detail }, this.subject)), Effect.fromResult)),
                Match.when(
                    packet.status,
                    Effect.fnUntraced({ self: this }, function* (this: Sftp) {
                        const { code, detail: message } = yield* SftpWire.readStatus(new SshReader(response.payload)).pipe(Result.mapError(SshError.of({ _tag: 'Protocol', detail: 'malformed sftp status' }, this.subject)), Effect.fromResult);
                        return yield* SshError.of({ _tag: 'Sftp', code, detail: message }, this.subject)();
                    }),
                ),
                Match.orElse((actual) => SshError.of({ _tag: 'Protocol', detail: `expected ${expected}, got ${actual}` }, this.subject)()),
            );
        });
    }

    private rpcOk(type: number, ...args: readonly SendArg[]): Effect.Effect<void, SshError> {
        return this.rpcDecode(type, packet.status, 'malformed sftp status', SftpWire.readStatus, ...args).pipe(
            Effect.filterOrFail(
                ({ code }) => code === SshError.sftpStatus.ok,
                ({ code, detail }) => SshError.of({ _tag: 'Sftp', code, detail }, this.subject)(),
            ),
            Effect.asVoid,
        );
    }

    private rpcOrEof<A>(type: number, expected: number, detail: string, decode: (reader: SshReader) => Result.Result<A, unknown>, ...args: readonly SendArg[]): Effect.Effect<Option.Option<A>, SshError> {
        return this.rpcDecode(type, expected, detail, decode, ...args).pipe(
            Effect.asSome,
            Effect.catchReason('SshError', 'Sftp', (reason, error) => (reason.code === SshError.sftpStatus.eof ? Effect.succeedNone : error)),
        );
    }

    private withAttrs<A, R = never>(attrs: Attrs | undefined, send: (encoded: { readonly raw: Uint8Array }) => Effect.Effect<A, SshError, R>): Effect.Effect<A, SshError, R> {
        return SftpWire.encodeAttrs(attrs, this.subject).pipe(Effect.fromResult, Effect.flatMap(send));
    }

    private refineExistsFailure(remotePath: string) {
        const probeExists = Effect.fnUntraced({ self: this }, function* (this: Sftp, error: SshError) {
            return yield* Option.isSome(yield* SftpWire.probeSftp(this.lstat(remotePath))) ? SshError.of({ _tag: 'Sftp', code: SshError.sftpStatus.alreadyExists, detail: `already exists: ${remotePath}` }, this.subject)() : error;
        });
        return <A, R>(effect: Effect.Effect<A, SshError, R>): Effect.Effect<A, SshError, R> => Effect.catchReason(effect, 'SshError', 'Sftp', (reason, error) => (reason.code === SshError.sftpStatus.failure ? probeExists(error) : error));
    }

    private readHandleChunk(handle: Uint8Array, offset: bigint, length: number): Effect.Effect<Option.Option<Uint8Array>, SshError> {
        const requested = Math.min(length, this.limits.maxReadLength);
        const readChunk =
            length === 0
                ? Effect.succeedNone
                : this.rpcOrEof(packet.read, packet.data, 'malformed data reply', SftpWire.readHandle, handle, offset, requested).pipe(Effect.map(Option.flatMap((bytes) => (bytes.length === 0 ? Option.none() : Option.some(bytes.length > requested ? bytes.subarray(0, requested) : bytes)))));
        return offset < 0n || !Number.isInteger(length) || length < 0 ? SshError.of({ _tag: 'Protocol', detail: `invalid read offset/length (${offset}, ${length})` }, this.subject)() : readChunk;
    }

    private writeHandleChunk(handle: Uint8Array, offset: bigint, data: Uint8Array, concurrency = 1): Effect.Effect<void, SshError> {
        const maxChunk = this.limits.maxWriteLength;
        const writeMulti = () =>
            Effect.forEach(
                Array.makeBy(Math.ceil(data.length / maxChunk), (index) => index * maxChunk),
                (written) => this.rpcOk(packet.write, handle, offset + BigInt(written), data.subarray(written, written + maxChunk)),
                { concurrency, discard: true },
            );
        const writeNonEmpty = () => (data.length <= maxChunk ? this.rpcOk(packet.write, handle, offset, data) : writeMulti());
        const writeValid = () => (data.length === 0 ? Effect.void : writeNonEmpty());
        return offset < 0n ? SshError.of({ _tag: 'Protocol', detail: `invalid write offset ${offset}` }, this.subject)() : writeValid();
    }

    private readonly transfer = Effect.fnUntraced({ self: this }, function* (this: Sftp, isUpload: boolean, src: string, dst: string, options?: TransferOptions): Effect.fn.Return<void, SshError | PlatformError.PlatformError, FileSystem.FileSystem | Path.Path> {
        yield* Effect.annotateCurrentSpan(ATTR_SERVER_ADDRESS, this.subject);
        const [localFs, localPath] = yield* Effect.all([FileSystem.FileSystem, Path.Path]);
        const gate = Semaphore.makeUnsafe(SftpWire.gateLimit(this.limits.maxOpenHandles, options?.concurrency ?? 4));
        const follow = options?.followSymlinks ?? true;
        const remoteEnd = {
            stat: (path: string) => (follow ? this.stat(path) : this.lstat(path)),
            lstatOpt: (path: string) => SftpWire.catchMissing(this.lstat(path)),
            readLink: this.readLink,
            remove: (path: string) => this.remove(path, { force: true }),
            symlink: this.symlink,
            mkdir: (path: string, mode: number) => this.makeDirectory(path, { recursive: true, mode }),
            readdir: (path: string) => gate.withPermit(this.readDirectory(path)).pipe(Effect.map(Array.map(Struct.get('name')))),
            join: this.path.join,
            setMode: (path: string, mode: number) => this.setStat(path, { mode }),
            directoryKey: follow ? (from: string) => Effect.asSome(this.realPath(from)) : undefined,
        };
        const localEnd = {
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
        yield* TreeTransfer.transfer<SshError | PlatformError.PlatformError>(
            {
                source: isUpload ? localEnd : remoteEnd,
                dest: isUpload ? remoteEnd : localEnd,
                overwrite: true,
                onCycle: (from) => SshError.of({ _tag: 'Protocol', detail: `symlink cycle at ${from}` }, this.subject)(),
                copyFile: (from, to, mode) => gate.withPermit(isUpload ? Stream.run(localFs.stream(from), this.writeSink(to, { mode })) : Stream.run(this.readStream(from), localFs.sink(to, { mode }))),
                onUnsupported: (from, type) => SshError.of({ _tag: 'Sftp', code: SshError.sftpStatus.opUnsupported, detail: `cannot ${isUpload ? 'upload' : 'download'} ${type}: ${from}` }, this.subject)(),
            },
            isUpload ? localPath.resolve(src) : src,
            isUpload ? dst : localPath.resolve(dst),
        );
    });
}

// --- [OPERATIONS] ----------------------------------------------------------------------

const nextFreeRequestId = (pending: HashMap.HashMap<number, Deferred.Deferred<Packet, SshError>>, candidate: number): number => (HashMap.has(pending, candidate) ? nextFreeRequestId(pending, (candidate + 1) >>> 0 || 1) : candidate);

// --- [EXPORTS] -------------------------------------------------------------------------

export { Sftp };
