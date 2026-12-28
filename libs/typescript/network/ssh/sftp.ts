import { constants } from 'node:fs';
import { posix } from 'node:path';
import type { SshReader } from '@peculiar/ssh';
import { Array, ByteSize, Bytes, Cause, Chunk, Context, DateTime, Deferred, type Duration, Effect, FileSystem, Function, Iterable, Option, Order, PlatformError, Predicate, Record, Ref, type Scope, Semaphore, Sink, Stream, Struct, SynchronizedRef } from 'effect';
import { SecureRandom } from 'effect/crypto';
import { SshError } from '#/errors';
import type { openChannel } from '#/open-channel';
import { transfer } from '#/transfer';
import { Wire } from '#/wire';

// --- [VALUES] --------------------------------------------------------------------------

const PROTOCOL_VERSION = 3;
const MAX_PACKET_LENGTH = 4 * 1024 * 1024;
const PACKET = { init: 1, open: 3, close: 4, read: 5, write: 6, lstat: 7, fstat: 8, setstat: 9, fsetstat: 10, opendir: 11, readdir: 12, remove: 13, mkdir: 14, rmdir: 15, realpath: 16, stat: 17, rename: 18, readlink: 19, symlink: 20, extended: 200 } as const;
const ANSWER = { version: 2, status: 101, handle: 102, data: 103, name: 104, attrs: 105, extended: 201 } as const;
const STATUS = { ok: 0, eof: 1, unsupported: 8 } as const;
const ATTRIBUTE = { size: 0x01, owner: 0x02, permissions: 0x04, times: 0x08, extended: 0x80_00_00_00 } as const;
const PFLAG = { read: 0x01, write: 0x02, append: 0x04, create: 0x08, truncate: 0x10, exclusive: 0x20 } as const;
const openFlags = {
    r: PFLAG.read,
    'r+': PFLAG.read | PFLAG.write,
    w: PFLAG.write | PFLAG.create | PFLAG.truncate,
    wx: PFLAG.write | PFLAG.create | PFLAG.truncate | PFLAG.exclusive,
    'w+': PFLAG.read | PFLAG.write | PFLAG.create | PFLAG.truncate,
    'wx+': PFLAG.read | PFLAG.write | PFLAG.create | PFLAG.truncate | PFLAG.exclusive,
    a: PFLAG.write | PFLAG.create | PFLAG.append,
    ax: PFLAG.write | PFLAG.create | PFLAG.append | PFLAG.exclusive,
    'a+': PFLAG.read | PFLAG.write | PFLAG.create | PFLAG.append,
    'ax+': PFLAG.read | PFLAG.write | PFLAG.create | PFLAG.append | PFLAG.exclusive,
} satisfies Record.ReadonlyRecord<FileSystem.OpenFlag, number>;
const fileTypes = new Map<number, FileSystem.File.Type>([
    [constants.S_IFREG, 'File'],
    [constants.S_IFDIR, 'Directory'],
    [constants.S_IFLNK, 'SymbolicLink'],
    [constants.S_IFBLK, 'BlockDevice'],
    [constants.S_IFCHR, 'CharacterDevice'],
    [constants.S_IFIFO, 'FIFO'],
    [constants.S_IFSOCK, 'Socket'],
]);

// --- [TYPES] ---------------------------------------------------------------------------

type Fields = Parameters<typeof Wire.pack>[0];
type Answer<A> = readonly [type: number, read: (reader: SshReader) => A];

class Sftp extends Context.Service<Sftp>()('@rasm/ssh/sftp', {
    make: Effect.fnUntraced(function* (channel: Pick<Effect.Success<ReturnType<typeof openChannel>>, 'stdout' | 'stderr' | 'send' | 'window'>, { name, timeout }: { readonly name: string; readonly timeout: Duration.Input }) {
        yield* Stream.runDrain(channel.stderr).pipe(Effect.ignore, Effect.forkScoped);
        const toDisconnected = SshError.from({ _tag: 'Disconnected', detail: 'sftp session closed' }, name);
        const wire = new Wire({ subject: name, maximum: MAX_PACKET_LENGTH, pull: Effect.mapError(yield* Stream.toPull(channel.stdout), (error) => (Cause.isDone(error) ? toDisconnected() : error)) });

        // --- [REQUESTS]

        const sends = yield* Effect.scope;
        const pending = new Map<number, Deferred.Deferred<Uint8Array, SshError>>();
        const closeFailure = Deferred.makeUnsafe<never, SshError>();
        const ids = Ref.makeUnsafe(0);
        const requests = channel.window.size / channel.window.packet;
        const requestPermits = Semaphore.makeUnsafe(requests);
        const end = (error: SshError) => Effect.andThen(Deferred.fail(closeFailure, error), () => Effect.forEach(pending.values(), Deferred.fail(error), { discard: true }));
        const request = Effect.fnUntraced(
            function* <A>(kind: number, fields: Fields, [expected, read]: Answer<A>, data?: Uint8Array): Effect.fn.Return<A, SshError, Scope.Scope> {
                const id = yield* Ref.getAndUpdate(ids, (lastId) => (lastId + 1) >>> 0);
                const reply = Deferred.makeUnsafe<Uint8Array, SshError>();
                yield* Effect.acquireRelease(
                    Effect.sync(() => pending.set(id, reply)),
                    () => Effect.sync(() => pending.delete(id)),
                );
                yield* Deferred.isDoneUnsafe(closeFailure) ? Deferred.await(closeFailure) : Effect.void;
                const body = Wire.pack([{ raw: Uint8Array.of(kind) }, id, ...fields, ...(data === undefined ? [] : [data.length])]);
                yield* channel.send(data === undefined ? [Wire.pack([body])] : [Wire.pack([body.length + data.length, { raw: body }]), data]).pipe(Effect.catch(end), Effect.forkIn(sends, { startImmediately: true }));
                const frame = yield* Deferred.await(reply);
                return yield* wire
                    .read(frame, (reader) => {
                        const received = reader.readUint8();
                        reader.readUint32();
                        const code = received === ANSWER.status ? reader.readUint32() : STATUS.ok;
                        const failure = () => (received === ANSWER.status ? SshError.of({ _tag: 'Sftp', code, detail: reader.remaining() > 0 ? reader.readString() : '' }, name) : SshError.of({ _tag: 'Protocol', detail: `expected sftp message ${expected}, got ${received}` }, name));
                        return received === expected && code === STATUS.ok ? Effect.succeed(read(reader)) : failure();
                    })
                    .pipe(Effect.flatten);
            },
            Effect.scoped,
            requestPermits.withPermit,
        );

        yield* channel.send([Wire.pack([[{ raw: Uint8Array.of(PACKET.init) }, PROTOCOL_VERSION]])]);
        const [greeting, rest] = yield* wire.next(new Uint8Array()).pipe(Effect.timeout(timeout), Effect.catchTag('TimeoutError', SshError.from({ _tag: 'Disconnected', detail: 'timed out during sftp handshake' }, name)));
        const { type, version, extensions } = yield* wire.read(greeting, (reader) => ({
            type: reader.readUint8(),
            version: reader.readUint32(),
            extensions: Record.fromEntries(Array.unfold(reader, (entryReader) => (entryReader.remaining() > 0 ? Option.some([[entryReader.readString(), entryReader.readString()] as const, entryReader] as const) : Option.none()))),
        }));
        yield* type === ANSWER.version && version === PROTOCOL_VERSION ? Effect.void : SshError.of({ _tag: 'Protocol', detail: `sftp message ${type} version ${version}` }, name);
        yield* Stream.unfold(rest, wire.next).pipe(
            Stream.runForEach((frame) =>
                Effect.flatMap(
                    wire.read(frame, (reader) => {
                        reader.readUint8();
                        return reader.readUint32();
                    }),
                    (id) => {
                        const reply = pending.get(id);
                        return reply === undefined ? Effect.void : Deferred.succeed(reply, frame);
                    },
                ),
            ),
            Effect.catch(end),
            Effect.ensuring(end(toDisconnected())),
            Effect.forkScoped,
        );

        const bindOperation = (method: string, pathOrDescriptor?: string) => {
            const toSystemError = (tag: PlatformError.SystemErrorTag, description?: string) => PlatformError.systemError({ _tag: tag, module: 'FileSystem', method, pathOrDescriptor, description });
            const mapPlatformError = Effect.mapError((error: SshError) => error.toPlatformError({ module: 'FileSystem', method, pathOrDescriptor }));
            const ask = <A>(kind: number, fields: Fields, answer: Answer<A>, data?: Uint8Array) => mapPlatformError(request(kind, fields, answer, data));
            return {
                failed: toSystemError,
                refuse: (description: string) => PlatformError.badArgument({ module: 'FileSystem', method, description }),
                ask,
                askUntilEof: <A>(kind: number, fields: Fields, answer: Answer<A>) =>
                    request(kind, fields, answer).pipe(
                        Effect.asSome,
                        Effect.catchReason('SshError', 'Sftp', ({ code }, error) => (code === STATUS.eof ? Effect.succeed(Option.none<A>()) : error)),
                        mapPlatformError,
                    ),
                extended: <A>(extension: string, fields: Fields, answer: Answer<A>, supported = '1') => (extensions[extension] === supported ? ask(PACKET.extended, [extension, ...fields], answer) : mapPlatformError(SshError.of({ _tag: 'Sftp', code: STATUS.unsupported, detail: `${extension} unsupported` }, name))),
                explainFailure:
                    (tag: PlatformError.SystemErrorTag, condition: Effect.Effect<boolean>) =>
                    <A, R>(effect: Effect.Effect<A, PlatformError.PlatformError, R>) =>
                        Effect.catchReason(effect, 'PlatformError', 'Unknown', (_reason, error) => Effect.flatMap(condition, (isConditionMet) => (isConditionMet ? toSystemError(tag, error.message) : error))),
            };
        };

        const defaults = { maxPacketLength: 256 * 1024, maxReadLength: channel.window.packet, maxWriteLength: channel.window.packet, maxOpenHandles: requests };
        const serverLimits = extensions['limits@openssh.com'] === '1' ? yield* request(PACKET.extended, ['limits@openssh.com'], [ANSWER.extended, (reader) => Record.map(defaults, () => Number(reader.readUint64()))]) : defaults;
        const payloadLimit = (value: number) => Math.min(value, MAX_PACKET_LENGTH - 1024);
        const limits = Struct.evolve(
            Record.map(serverLimits, (value, key) => value || defaults[key]),
            { maxReadLength: payloadLimit, maxWriteLength: payloadLimit },
        );
        const handlePermits = Semaphore.makeUnsafe(limits.maxOpenHandles);

        // --- [HANDLES]

        const acquire = (method: string, path: string, flags?: number, mode?: number) => {
            const { ask, explainFailure } = bindOperation(method, path);
            const openHandle = flags === undefined ? ask(PACKET.opendir, [path], answers.handle) : ask(PACKET.open, [path, flags, ...attributes({ mode })], answers.handle);
            const opened = flags !== undefined && (flags & PFLAG.exclusive) !== 0 ? openHandle.pipe(explainFailure('AlreadyExists', isPresent(path))) : openHandle;
            return Effect.acquireRelease(
                Effect.flatMap(opened, (handle) => Effect.map(Effect.cached(ask(PACKET.close, [handle], answers.status)), (close) => ({ handle, close }))),
                ({ close }) => Effect.ignore(close),
            );
        };
        const open = (method: string, path: string, flag: FileSystem.OpenFlag, mode?: number) => Effect.andThen(Semaphore.takeScoped(handlePermits, 1), acquire(method, path, openFlags[flag], mode));
        const readAt = (path: string, handle: Uint8Array, position: bigint, length: number) => {
            const { askUntilEof, failed } = bindOperation('read', path);
            const size = Math.min(length, limits.maxReadLength);
            return askUntilEof(PACKET.read, [handle, position, size], answers.data).pipe(
                Effect.filterOrFail(
                    (chunk) => !Option.exists(chunk, (bytes) => bytes.length === 0 || bytes.length > size),
                    () => failed('InvalidData'),
                ),
            );
        };
        const readFully = (path: string, handle: Uint8Array, position: bigint, length: number, parts = Chunk.empty<Uint8Array>()): Effect.Effect<Uint8Array, PlatformError.PlatformError> =>
            Effect.flatMap(readAt(path, handle, position, length), (part) => {
                const bytes = Option.getOrElse(part, () => new Uint8Array());
                return bytes.length > 0 && bytes.length < length ? readFully(path, handle, position + BigInt(bytes.length), length - bytes.length, Chunk.append(parts, bytes)) : Effect.succeed(Chunk.isEmpty(parts) ? bytes : Bytes.concat([...parts, bytes]));
            });
        const inFlight = (size: number) => Math.min(requests, Math.ceil(channel.window.size / size));
        const isAppend = (flag: FileSystem.OpenFlag) => (openFlags[flag] & PFLAG.append) !== 0;
        const truncate = (path: string, handle: Uint8Array, size: bigint) => bindOperation('truncate', path).ask(PACKET.fsetstat, [handle, ...attributes({ size })], answers.status);
        const write = (path: string, handle: Uint8Array, start = 0n, append = false) => {
            const { ask } = bindOperation('write', path);
            return Sink.make<Uint8Array>()(
                Stream.mapAccum(
                    () => start,
                    (position, bytes: Uint8Array) => {
                        const size = BigInt(bytes.length);
                        const parts = Iterable.map(spans(0n, limits.maxWriteLength, size), ([offset, length]) => [position + offset, bytes.subarray(Number(offset), Number(offset) + length)] as const);
                        return [position + size, [parts]];
                    },
                ),
                Stream.flattenIterable,
                Stream.mapEffect(([position, bytes]) => Effect.as(ask(PACKET.write, [handle, position], answers.status, bytes), BigInt(bytes.length)), { concurrency: append ? 1 : inFlight(limits.maxWriteLength), unordered: true }),
                Stream.runFold(
                    () => start,
                    (position, length) => position + length,
                ),
            );
        };

        const readChunks = (path: string, handle: Uint8Array, start: bigint, size: number, total?: bigint) =>
            Stream.fromIterable(spans(start, size, total)).pipe(
                Stream.mapEffect(([position, length]) => readFully(path, handle, position, length), { concurrency: inFlight(size) }),
                Stream.takeUntil((bytes) => bytes.length < size),
                Stream.filter((bytes) => bytes.length > 0),
            );
        const stream: FileSystem.FileSystem['stream'] = (path, options) =>
            Stream.unwrap(
                Effect.gen(function* () {
                    const size = Math.min(options?.chunkSize ?? limits.maxReadLength, limits.maxReadLength);
                    const start = options?.offset === undefined ? 0n : ByteSize.fromInputUnsafe(options.offset);
                    const total = options?.bytesToRead === undefined ? undefined : ByteSize.fromInputUnsafe(options.bytesToRead);
                    yield* Number.isInteger(size) && size > 0 ? Effect.void : bindOperation('stream', path).refuse(`invalid chunk size: ${size}`);
                    const { handle } = yield* open('stream', path, 'r');
                    return readChunks(path, handle, start, size, total);
                }),
            );

        const sink: FileSystem.FileSystem['sink'] = Effect.fnUntraced(function* (path, { flag = 'w', mode } = {}) {
            const { handle, close } = yield* open('sink', path, flag, mode);
            return Sink.mapEffect(write(path, handle, 0n, isAppend(flag)), () => close);
        }, Sink.unwrap);

        const openFile = Effect.fnUntraced(function* (path: string, { flag = 'r', mode, noFollow = false }: NonNullable<Parameters<FileSystem.FileSystem['open']>[1]> = {}): Effect.fn.Return<FileSystem.File, PlatformError.PlatformError, Scope.Scope> {
            yield* noFollow ? bindOperation('open', path).refuse('SFTP does not support noFollow') : Effect.void;
            const { handle } = yield* open('open', path, flag, mode);
            const append = isAppend(flag);
            const cursor = SynchronizedRef.makeUnsafe(0n);
            const readAlloc: FileSystem.File['readAlloc'] = (size, { position } = {}) => {
                const from = (start: bigint) => (size === 0 ? Effect.succeedNone : readAt(path, handle, start, size));
                const isValid = Number.isInteger(size) && size >= 0 && (position === undefined || position >= 0n);
                const read = position === undefined ? SynchronizedRef.modifyEffect(cursor, (start) => Effect.map(from(start), (bytes) => [bytes, start + BigInt(Option.match(bytes, { onNone: () => 0, onSome: Struct.get('length') }))] as const)) : from(position);
                return isValid ? read : bindOperation('readAlloc', path).refuse(`invalid read of ${size} bytes at ${position ?? 'the cursor'}`);
            };
            const writeAll: FileSystem.File['writeAll'] = (bytes) => SynchronizedRef.updateEffect(cursor, (start) => Effect.map(Stream.run(Stream.succeed(bytes), write(path, handle, start, append)), (position) => (append ? start : position)));
            return {
                [FileSystem.FileTypeId]: FileSystem.FileTypeId,
                stat: bindOperation('stat', path).ask(PACKET.fstat, [handle], answers.attributes),
                sync: bindOperation('sync', path).extended('fsync@openssh.com', [handle], answers.status),
                seek: (offset, from) => SynchronizedRef.updateAndGetEffect(cursor, (current) => Effect.filterOrFail(Effect.succeed({ start: 0n, current }[from] + offset), Order.isGreaterThanOrEqualTo(Order.BigInt)(0n), () => bindOperation('seek', path).refuse('cannot seek before the start of the file'))),
                truncate: (length = 0) => Effect.flatMap(toLength('truncate', path, length), (size) => SynchronizedRef.updateEffect(cursor, (current) => Effect.as(truncate(path, handle, size), append ? current : Order.min(Order.BigInt)(current, size)))),
                readAlloc,
                read: (buffer, options) =>
                    Effect.map(
                        readAlloc(buffer.length, options),
                        Option.match({
                            onNone: () => 0,
                            onSome: (bytes) => {
                                buffer.set(bytes);
                                return bytes.length;
                            },
                        }),
                    ),
                writeAll,
                write: (bytes) => Effect.as(writeAll(bytes), bytes.length),
            };
        });

        // --- [PATHS]

        const stat = (path: string) => bindOperation('stat', path).ask(PACKET.stat, [path], answers.attributes);
        const lstat = (path: string) => bindOperation('lstat', path).ask(PACKET.lstat, [path], answers.attributes);
        const isPresent = (path: string) => Effect.isSuccess(lstat(path));
        const realPath = (path: string) => bindOperation('realPath', path).ask(PACKET.realpath, [path], answers.name);
        const setAttributes = (method: string, path: string, fields: Parameters<typeof attributes>[0]) => bindOperation(method, path).ask(PACKET.setstat, [path, ...attributes(fields)], answers.status);
        const toLength = (method: string, path: string, length: number) => (Number.isInteger(length) && length >= 0 ? Effect.succeed(BigInt(length)) : bindOperation(method, path).refuse(`invalid length: ${length}`));
        const toEpochSeconds = (path: string, time: Date | number) =>
            (Predicate.isNumber(time) ? Option.some(Math.floor(time)) : Option.map(DateTime.make(time), DateTime.toEpochSeconds)).pipe(
                Option.filter(Order.isBetween(Order.Number)({ minimum: 0, maximum: 0xff_ff_ff_ff })),
                Effect.fromOption,
                Effect.mapError(() => bindOperation('utimes', path).refuse('SFTP holds times from 1970 to 2106')),
            );

        const readEntries = Effect.fnUntraced(function* (method: string, path: string) {
            const { askUntilEof } = bindOperation(method, path);
            yield* Semaphore.takeScoped(handlePermits, 1);
            const { handle } = yield* acquire(method, path);
            const next = askUntilEof(PACKET.readdir, [handle], answers.entries);
            return yield* Stream.paginate(handle, () => Effect.map(next, (batch) => [Option.getOrElse(batch, () => []), Option.as(batch, handle)] as const)).pipe(
                Stream.filter(({ name: entry }) => entry !== '.' && entry !== '..'),
                Stream.runCollect,
            );
        }, Effect.scoped);
        const listNames = (path: string, recursive: boolean): Effect.Effect<string[], PlatformError.PlatformError> =>
            readEntries('readDirectory', path).pipe(
                Effect.flatMap(
                    Effect.forEach(
                        Effect.fnUntraced(function* ({ name: entry, info }) {
                            const entryPath = posix.join(path, entry);
                            const entryInfo = recursive && info.type === 'Unknown' ? yield* lstat(entryPath) : info;
                            const children = recursive && isDirectory(entryInfo) ? yield* listNames(entryPath, true) : [];
                            return [entry, ...children.map((child) => posix.join(entry, child))];
                        }),
                        { concurrency: requests },
                    ),
                ),
                Effect.map(Array.flatten),
            );

        const makeDirectory: FileSystem.FileSystem['makeDirectory'] = (path, { recursive = false, mode } = {}) => {
            const { ask, explainFailure } = bindOperation('makeDirectory', path);
            const createFolder = ask(PACKET.mkdir, [path, ...attributes({ mode })], answers.status).pipe(explainFailure('AlreadyExists', isPresent(path)));
            return recursive
                ? Effect.catchReasons(createFolder, 'PlatformError', { NotFound: () => Effect.andThen(makeDirectory(posix.dirname(path), { recursive, mode }), makeDirectory(path, { recursive, mode })), AlreadyExists: (_reason, error) => Effect.flatMap(stat(path), (info) => (isDirectory(info) ? Effect.void : error)) })
                : createFolder;
        };
        const remove: FileSystem.FileSystem['remove'] = (path, { recursive = false, force = false } = {}) => {
            const { ask, explainFailure } = bindOperation('remove', path);
            const children = Effect.flatMap(
                readEntries('remove', path),
                Effect.forEach(({ name: entry }) => remove(posix.join(path, entry), { recursive, force: true }), { concurrency: requests, discard: true }),
            );
            const folder = Effect.andThen(recursive ? children : Effect.void, ask(PACKET.rmdir, [path], answers.status).pipe(explainFailure('DirectoryNotEmpty', readEntries('remove', path).pipe(Effect.map(Array.isReadonlyArrayNonEmpty), Effect.orElseSucceed(Function.constFalse)))));
            const removeEntry = Effect.flatMap(lstat(path), (info) => (isDirectory(info) ? folder : ask(PACKET.remove, [path], answers.status)));
            return force ? Effect.catchReason(removeEntry, 'PlatformError', 'NotFound', () => Effect.void) : removeEntry;
        };
        const access: FileSystem.FileSystem['access'] = Effect.fnUntraced(function* (path, { readable = false, writable = false } = {}) {
            const info = yield* stat(path);
            const isReadOnly = writable && info.mode !== 0 && (info.mode & 0o222) === 0;
            const folder = Effect.andThen(readable ? readEntries('access', path) : Effect.void, isReadOnly ? bindOperation('access', path).failed('PermissionDenied') : Effect.void);
            const file = Effect.andThen(Semaphore.takeScoped(handlePermits, 1), acquire('access', path, (readable ? PFLAG.read : 0) | (writable ? PFLAG.write : 0)));
            yield* readable || writable ? (isDirectory(info) ? folder : file).pipe(Effect.asVoid, Effect.scoped) : Effect.void;
        });
        const copyFile = Effect.fnUntraced(function* (from: string, to: string) {
            const { ask, extended, failed, refuse } = bindOperation('copyFile', from);
            const target = Effect.catchReason(Effect.all({ path: realPath(to), info: stat(to) }, { concurrency: 'unbounded' }), 'PlatformError', 'NotFound', () => Effect.undefined);
            const [{ info, size }, source, destination] = yield* Effect.all([ask(PACKET.stat, [from], answers.details), realPath(from), target], { concurrency: 'unbounded' });
            yield* info.type === 'File' ? Effect.void : refuse(`cannot copy ${info.type}: ${from}`);
            const copyContents = Effect.gen(function* () {
                yield* limits.maxOpenHandles < 2 ? failed('Busy') : Semaphore.takeScoped(handlePermits, 2);
                const input = yield* acquire('copyFile', from, PFLAG.read);
                const output = yield* acquire('copyFile', to, PFLAG.write | PFLAG.create, info.mode & 0o777);
                const copyChunks = () => Stream.run(readChunks(from, input.handle, 0n, limits.maxReadLength, size), write(to, output.handle));
                const copied = yield* size === undefined || size === 0n || extensions['copy-data'] !== '1' ? copyChunks() : extended('copy-data', [input.handle, 0n, size, output.handle, 0n], answers.status).pipe(Effect.as(size), Effect.catchReasons('PlatformError', { Unknown: copyChunks, BadArgument: copyChunks }));
                const written = yield* bindOperation('stat', to).ask(PACKET.fstat, [output.handle], answers.details);
                yield* (size !== undefined && copied < size) || (written.size !== undefined && written.size < copied) ? failed('UnexpectedEof') : Effect.void;
                yield* written.size === copied ? Effect.void : truncate(to, output.handle, copied);
                yield* output.close;
            });
            yield* destination !== undefined && destination.info.type !== 'File' ? refuse(`cannot write a file to ${destination.info.type}: ${to}`) : Effect.void;
            yield* destination?.path === source ? Effect.void : copyContents;
        }, Effect.scoped);

        const temporaryPath = ({ directory = '/tmp', prefix = '', suffix = '' }: { readonly directory?: string | undefined; readonly prefix?: string | undefined; readonly suffix?: string | undefined } = {}) =>
            Effect.serviceOption(SecureRandom.SecureRandom).pipe(
                Effect.flatMap(Option.match({ onNone: () => Effect.sync(() => SecureRandom.uuidV7Unsafe()), onSome: (random) => random.uuidV7() })),
                Effect.map((unique) => posix.join(directory, `${prefix}${unique}${suffix}`)),
            );
        const makeTempDirectory: FileSystem.FileSystem['makeTempDirectory'] = (options) => Effect.tap(temporaryPath(options), (path) => makeDirectory(path, { mode: 0o700 }));
        const makeTempFile: FileSystem.FileSystem['makeTempFile'] = (options) => Effect.tap(temporaryPath(options), (path) => Effect.scoped(open('makeTempFile', path, 'wx', 0o600)));
        const removeOnClose = (makeTemporary: Effect.Effect<string, PlatformError.PlatformError>) => Effect.acquireRelease(makeTemporary, (path) => Effect.ignore(remove(path, { recursive: true, force: true })));

        const files: FileSystem.FileSystem = {
            ...FileSystem.make({
                access,
                chmod: (path, mode) => setAttributes('chmod', path, { mode }),
                chown: (path, uid, gid) => setAttributes('chown', path, { uid, gid }),
                copy: (from, to, { overwrite = false, preserveTimestamps } = {}) => transfer({ fs: files, path: from }, { fs: files, path: to }, { followSymlinks: false, preserveTimestamps, existing: overwrite ? 'replace' : 'keep' }),
                copyFile,
                link: (from, to) =>
                    bindOperation('link', from)
                        .extended('hardlink@openssh.com', [from, to], answers.status)
                        .pipe(bindOperation('link', to).explainFailure('AlreadyExists', isPresent(to))),
                lstat,
                makeDirectory,
                makeTempDirectory,
                makeTempDirectoryScoped: (options) => removeOnClose(makeTempDirectory(options)),
                makeTempFile,
                makeTempFileScoped: (options) => removeOnClose(makeTempFile(options)),
                open: openFile,
                readDirectory: (path, { recursive = false } = {}) => listNames(path, recursive),
                readDirectoryEntries: (path) =>
                    Effect.map(
                        readEntries('readDirectoryEntries', path),
                        Array.map(({ name: entry, info }) => ({ name: entry, type: info.type })),
                    ),
                readFile: (path) => Stream.mkUint8Array(stream(path)),
                readLink: (path) =>
                    Effect.catchReason(bindOperation('readLink', path).ask(PACKET.readlink, [path], answers.name), 'PlatformError', 'InvalidData', (_reason, error) =>
                        PlatformError.systemError({ _tag: 'Unknown', module: 'FileSystem', method: 'readLink', pathOrDescriptor: path, description: error.message, cause: error.cause }),
                    ),
                realPath,
                remove,
                rename: (from, to) => (extensions['posix-rename@openssh.com'] === '1' ? bindOperation('rename', from).ask(PACKET.extended, ['posix-rename@openssh.com', from, to], answers.status) : bindOperation('rename', from).ask(PACKET.rename, [from, to], answers.status)),
                stat,
                symlink: (target, path) =>
                    bindOperation('symlink', path)
                        .ask(PACKET.symlink, [target, path], answers.status)
                        .pipe(bindOperation('symlink', path).explainFailure('AlreadyExists', isPresent(path))),
                truncate: (path, length = 0) => Effect.flatMap(toLength('truncate', path, length), (size) => setAttributes('truncate', path, { size })),
                utimes: (path, atime, mtime) => Effect.flatMap(Effect.all([toEpochSeconds(path, atime), toEpochSeconds(path, mtime)]), (times) => setAttributes('utimes', path, { times })),
                watch: (path) => Stream.fail(bindOperation('watch', path).refuse('SFTP does not support file watching')),
                writeFile: (path, data, options) => Stream.run(Stream.succeed(data), sink(path, options)),
            }),
            stream,
            sink,
        };
        return Object.assign(files, {
            extensions,
            limits,
            list: (path: string) => readEntries('list', path),
            expandPath: (path: string) => bindOperation('expandPath', path).extended('expand-path@openssh.com', [path], answers.name),
            statvfs: (path: string) => bindOperation('statvfs', path).extended('statvfs@openssh.com', [path], answers.volume, '2'),
        });
    }),
}) {}

// --- [OPERATIONS] ----------------------------------------------------------------------

const isDirectory = ({ type }: FileSystem.File.Info) => type === 'Directory';

const attributes = ({ size, uid, gid, mode, times }: { readonly size?: bigint | undefined; readonly uid?: number | undefined; readonly gid?: number | undefined; readonly mode?: number | undefined; readonly times?: readonly [number, number] | undefined }): Fields => {
    const groups = [
        [ATTRIBUTE.size, size === undefined ? [] : [size]],
        [ATTRIBUTE.owner, uid === undefined || gid === undefined ? [] : [uid, gid]],
        [ATTRIBUTE.permissions, mode === undefined ? [] : [mode]],
        [ATTRIBUTE.times, times ?? []],
    ] as const;
    return [groups.reduce((mask, [flag, fields]) => (fields.length === 0 ? mask : mask | flag), 0), ...groups.flatMap(([, fields]) => [...fields])];
};

const readCounted = <A>(reader: SshReader, read: () => A) => globalThis.Array.from({ length: reader.readUint32() }, read);

const readAttributes = (reader: SshReader) => {
    const mask = reader.readUint32();
    const group = <A>(flag: number, read: () => A) => ((mask & flag) === 0 ? Option.none<A>() : Option.some(read()));
    const pair = <A>(read: () => A) => [read(), read()] as const;
    const size = Option.getOrUndefined(group(ATTRIBUTE.size, () => reader.readUint64()));
    const owner = group(ATTRIBUTE.owner, () => pair(() => reader.readUint32()));
    const mode = Option.getOrElse(
        group(ATTRIBUTE.permissions, () => reader.readUint32()),
        () => 0,
    );
    const stamps = group(ATTRIBUTE.times, () => pair(() => DateTime.toDateUtc(DateTime.fromEpochSeconds(reader.readUint32()))));
    group(ATTRIBUTE.extended, () => readCounted(reader, () => pair(() => reader.readMpInt())));
    const info: FileSystem.File.Info = {
        type: fileTypes.get(mode & constants.S_IFMT) ?? 'Unknown',
        mode,
        size: ByteSize.bytes(size ?? 0n),
        uid: Option.map(owner, Struct.get(0)),
        gid: Option.map(owner, Struct.get(1)),
        atime: Option.map(stamps, Struct.get(0)),
        mtime: Option.map(stamps, Struct.get(1)),
        dev: 0n,
        ino: Option.none(),
        nlink: Option.none(),
        rdev: Option.none(),
        blksize: Option.none(),
        blocks: Option.none(),
        birthtime: Option.none(),
    };
    return { info, size };
};

const answers = {
    status: [ANSWER.status, Function.constVoid],
    handle: [ANSWER.handle, (reader) => reader.readMpInt()],
    data: [ANSWER.data, (reader) => reader.readMpInt()],
    attributes: [ANSWER.attrs, (reader) => readAttributes(reader).info],
    details: [ANSWER.attrs, readAttributes],
    name: [
        ANSWER.name,
        (reader) => {
            reader.readUint32();
            return reader.readString();
        },
    ],
    entries: [ANSWER.name, (reader) => readCounted(reader, () => ({ name: reader.readString(), longname: reader.readString(), info: readAttributes(reader).info }))],
    volume: [ANSWER.extended, (reader) => Record.map(Struct.Record(['bsize', 'frsize', 'blocks', 'bfree', 'bavail', 'files', 'ffree', 'favail', 'fsid', 'flag', 'namemax'], 0), () => reader.readUint64())],
} as const satisfies Record.ReadonlyRecord<string, Answer<unknown>>;

const spans = (start: bigint, size: number, total?: bigint) =>
    Iterable.unfold(start, (position) => {
        const length = total === undefined ? size : Math.min(size, Number(total - (position - start)));
        return length > 0 ? Option.some([[position, length] as const, position + BigInt(length)] as const) : Option.none();
    });

// --- [EXPORTS] -------------------------------------------------------------------------

export { Sftp };
