import { Signal } from '@rasm/process/signal';
import type { ChildSignal, FsBytes, FsReadBytesOptions, FsStat, HttpInit, HttpStreamChunk, PluginOptions, ProcessSpawnResult } from 'claude-code';
import {
    Array,
    Boolean,
    ByteSize,
    Cause,
    Channel,
    Chunk,
    Clock,
    ConfigProvider,
    DateTime,
    Deferred,
    Duration,
    Effect,
    Exit,
    type Fiber,
    FileSystem,
    Function,
    Layer,
    Logger,
    Match,
    Option,
    Path,
    PlatformError,
    Predicate,
    Queue,
    Record,
    Redacted,
    Ref,
    Result,
    Scheduler,
    Schema,
    Sink,
    Stream,
    Struct,
    UndefinedOr,
} from 'effect';
import { SecureRandom } from 'effect/crypto';
import { Cookies, Headers, HttpClient, HttpClientError, HttpServerResponse } from 'effect/http';
import { KeyValueStore } from 'effect/persistence';
import { ChildProcess, ChildProcessSpawner, type CommandLine } from 'effect/process';
import { FormDataEncoder, isFormData } from 'form-data-encoder';
import type { ModError } from '#/errors';
import type { makeCalls } from '#/host/make-calls';
import { Engine } from '#/session/engine';

// --- [VALUES] --------------------------------------------------------------------------

const CHUNK_LIMIT = ByteSize.toNumberUnsafe(ByteSize.mebibytes(4));
const EMPTY_FILE_INFO = { ...Struct.Record(['atime', 'birthtime', 'ino', 'nlink', 'uid', 'gid', 'rdev', 'blksize', 'blocks'], Option.none()), dev: 0n, mode: 0 };
const ENCODER = new TextEncoder();
const KINDS = { file: 'File', dir: 'Directory', other: 'Unknown' } as const satisfies Record<FsStat['kind'], FileSystem.File.Type>;

// --- [TYPES] ---------------------------------------------------------------------------

type EncodedBody = Pick<HttpInit, 'body' | 'headers'>;

class TimeSlicedScheduler extends Scheduler.MixedScheduler {
    #fiberId = -1;
    #ops = 0;
    #start = 0n;

    override shouldYield(fiber: Fiber.Fiber<unknown, unknown>) {
        const continuing = this.#fiberId === fiber.id && fiber.currentOpCount > this.#ops;
        const sampled = !continuing || (fiber.currentOpCount & 15) === 0;
        const now = sampled ? fiber.getRef(Clock.Clock).monotonicTimeNanosUnsafe() : this.#start;
        this.#start = continuing ? this.#start : now;
        const due = super.shouldYield(fiber) || (continuing && sampled && now - this.#start >= 8_000_000n);
        this.#fiberId = due ? -1 : fiber.id;
        this.#ops = fiber.currentOpCount;
        return due;
    }
}

// --- [OPERATIONS] ----------------------------------------------------------------------

const unsupportedOption = (module: string, method: string, option: string) => PlatformError.badArgument({ module, method, description: `unsupported option: ${option}` });
const joinPath = (folder: string, name: string) => (folder === '' || folder.endsWith('/') ? `${folder}${name}` : `${folder}/${name}`);
const decodeBytesPiece = (piece: Partial<HttpStreamChunk>) => UndefinedOr.match(piece.base64, { onUndefined: () => ENCODER.encode(piece.text), onDefined: Uint8Array.fromBase64 });

// --- [FILE_SYSTEM]

const fileError = (_tag: PlatformError.SystemErrorTag, method: string, pathOrDescriptor: string) => PlatformError.systemError({ _tag, module: 'FileSystem', method, pathOrDescriptor });
const toCount = Function.flow(ByteSize.fromInputUnsafe, ByteSize.toNumberUnsafe);
const isFolder = ({ isLink, kind }: Pick<FsStat, 'isLink' | 'kind'>) => !isLink && kind === 'dir';
const ignoreMissing = (effect: Effect.Effect<void, PlatformError.PlatformError>, force: boolean) => (force ? Effect.catchReason(effect, 'PlatformError', 'NotFound', () => Effect.void) : effect);
const toFileInfo = ({ kind, mtimeMs, size }: FsStat, link: boolean): FileSystem.File.Info => ({ ...EMPTY_FILE_INFO, type: link ? 'SymbolicLink' : KINDS[kind], mtime: Option.map(DateTime.make(mtimeMs), DateTime.toDateUtc), size: ByteSize.bytes(size) });

const makeFileSystem = Effect.fnUntraced(function* (calls: ReturnType<typeof makeCalls>) {
    const [{ dirname }, random] = yield* Effect.all([Path.Path, SecureRandom.SecureRandom]);
    const { exists, list, stat } = calls.fs;
    const readChunk = (path: string, range: Omit<FsReadBytesOptions, 'as'>) => Effect.map(calls.fs.read(path, { as: 'bytes', ...range }), decodeBytesPiece);
    const stream = (path: string, { bytesToRead, chunkSize = CHUNK_LIMIT, offset = 0 }: Parameters<FileSystem.FileSystem['stream']>[1] = {}) =>
        Stream.paginate({ position: toCount(offset), remaining: UndefinedOr.match(bytesToRead, { onUndefined: () => Number.POSITIVE_INFINITY, onDefined: toCount }) }, ({ position, remaining }) => {
            const length = Math.min(chunkSize, CHUNK_LIMIT, remaining);
            return Effect.map(readChunk(path, { offset: position, length }), (piece) => {
                const rest = { position: position + piece.byteLength, remaining: remaining - piece.byteLength };
                return [Array.liftPredicate((bytes: Uint8Array) => bytes.byteLength > 0)(piece), piece.byteLength < Math.max(length, 1) || rest.remaining === 0 ? Option.none() : Option.some(rest)];
            });
        });
    const writeData = (path: string, payload: string | FsBytes, options?: Parameters<FileSystem.FileSystem['writeFile']>[2]) =>
        Match.value({ flag: options?.flag ?? 'w', mode: options?.mode }).pipe(
            Match.when({ flag: 'w', mode: undefined }, () => calls.fs.write(path, payload)),
            Match.when({ flag: 'wx', mode: undefined }, () =>
                calls.fs.write(path, payload, { ifVersion: 0 }).pipe(
                    Effect.filterOrFail(Struct.get('isSet'), () => fileError('AlreadyExists', 'writeFile', path)),
                    Effect.asVoid,
                ),
            ),
            Match.orElse(() => unsupportedOption('FileSystem', 'writeFile', 'flag or mode')),
        );

    const walk = (folder: string, prefix: string): Effect.Effect<(Pick<FsStat, 'isLink' | 'kind'> & { readonly path: string })[], PlatformError.PlatformError> =>
        Effect.flatMap(list(folder), (entries) =>
            Effect.forEach(entries, ({ name, kind, isLink }) => {
                const entry = { path: joinPath(prefix, name), kind, isLink };
                return isFolder(entry) ? Effect.map(walk(joinPath(folder, name), entry.path), Array.prepend(entry)) : Effect.succeed([entry]);
            }).pipe(Effect.map(Array.flatten)),
        );
    const removeOne = (target: string, force: boolean) => ignoreMissing(calls.fs.remove(target), force);
    const removeTree = (target: string, info: Pick<FsStat, 'isLink' | 'kind'>, force: boolean): Effect.Effect<void, PlatformError.PlatformError> =>
        isFolder(info) ? ignoreMissing(list(target).pipe(Effect.flatMap(Effect.forEach((entry) => removeTree(joinPath(target, entry.name), entry, force), { discard: true })), Effect.andThen(removeOne(target, force))), force) : removeOne(target, force);
    const remove: FileSystem.FileSystem['remove'] = (path, { force = false, recursive = false } = {}) => {
        const target = path.replace(/(?<!\/)\/+$/v, '') || path.slice(0, 1);
        return recursive
            ? ignoreMissing(
                  Effect.flatMap(stat(target), (info) => removeTree(target, info, force)),
                  force,
              )
            : removeOne(target, force);
    };

    const kindAt = (path: string) =>
        stat(path).pipe(
            Effect.map(Struct.get('kind')),
            Effect.asSome,
            Effect.catchReason('PlatformError', 'NotFound', () => Effect.succeedNone),
        );
    const plant = (path: string) =>
        Effect.flatMap(random.uuidV7(), (id) => {
            const seed = joinPath(path, `.${id}`);
            return Effect.uninterruptible(Effect.andThen(calls.fs.write(seed, ''), calls.fs.remove(seed)));
        });
    const makeDirectory: FileSystem.FileSystem['makeDirectory'] = Effect.fnUntraced(function* (path, { mode, recursive = false } = {}) {
        yield* mode === undefined ? Effect.void : unsupportedOption('FileSystem', 'makeDirectory', 'mode');
        const [existing, parent] = yield* Effect.all([kindAt(path), recursive ? Effect.succeedSome('dir' as const) : kindAt(dirname(path))], { concurrency: 'unbounded' });
        yield* Option.contains(parent, 'dir') ? Effect.void : fileError('NotFound', 'makeDirectory', path);
        yield* Option.match(existing, { onNone: () => plant(path), onSome: (kind) => (recursive && kind === 'dir' ? Effect.void : fileError('AlreadyExists', 'makeDirectory', path)) });
    });
    const copy: FileSystem.FileSystem['copy'] = Effect.fnUntraced(function* (fromPath, toPath, { overwrite = false } = {}) {
        const root = yield* stat(fromPath);
        const entries = isFolder(root) ? yield* walk(fromPath, '') : [];
        yield* root.isLink || entries.some(Struct.get('isLink')) ? unsupportedOption('FileSystem', 'copy', 'symbolic link') : Effect.void;
        const copyOne = (from: string, to: string) => Effect.flatMap(overwrite ? Effect.succeed(false) : exists(to), (stands) => (stands ? Effect.void : calls.fs.copy(from, to)));
        yield* isFolder(root) ? makeDirectory(toPath, { recursive: true }) : copyOne(fromPath, toPath);
        yield* Effect.forEach(entries, (entry) => (isFolder(entry) ? makeDirectory(joinPath(toPath, entry.path), { recursive: true }) : copyOne(joinPath(fromPath, entry.path), joinPath(toPath, entry.path))), { discard: true });
    });
    const scratch = calls.session
        .info()
        .pipe(
            Effect.option,
            Effect.map(Option.flatMapNullishOr(Struct.get('scratchpadDir'))),
            Effect.flatMap(Option.match({ onNone: () => Effect.flatMap(calls.process.hookEnv(), ({ CLAUDE_PLUGIN_DATA }) => (CLAUDE_PLUGIN_DATA === undefined ? fileError('NotFound', 'makeTempDirectory', 'CLAUDE_PLUGIN_DATA') : Effect.succeed(CLAUDE_PLUGIN_DATA))), onSome: Effect.succeed })),
        );
    const makeTempDirectory: FileSystem.FileSystem['makeTempDirectory'] = Effect.fnUntraced(function* ({ directory, prefix = '' } = {}) {
        const folder = joinPath(directory ?? (yield* scratch), `${prefix}${yield* random.uuidV7()}`);
        yield* plant(folder);
        return folder;
    });
    const makeTempFile: FileSystem.FileSystem['makeTempFile'] = Effect.fnUntraced(function* ({ suffix = '', ...options } = {}) {
        const file = joinPath(yield* makeTempDirectory(options), `${yield* random.uuidV7()}${suffix}`);
        yield* calls.fs.write(file, '');
        return file;
    });

    const files = FileSystem.make({
        ...Record.map(Struct.Record(['chmod', 'chown', 'link', 'symlink', 'truncate', 'utimes'], 'FileSystem'), (module, method) => () => unsupportedOption(module, method, method)),
        access: (path, options) => (options?.readable === true || options?.writable === true ? unsupportedOption('FileSystem', 'access', 'readable or writable check') : exists(path).pipe(Effect.filterOrFail(Predicate.isTruthy, () => fileError('NotFound', 'access', path)))).pipe(Effect.asVoid),
        copy,
        copyFile: calls.fs.copy,
        lstat: (path) => Effect.map(stat(path), (info) => toFileInfo(info, info.isLink)),
        makeDirectory,
        makeTempDirectory,
        makeTempDirectoryScoped: (options) => Effect.acquireRelease(makeTempDirectory(options), (folder) => Effect.orDie(remove(folder, { recursive: true, force: true }))),
        makeTempFile,
        makeTempFileScoped: (options) => Effect.acquireRelease(makeTempFile(options), (file) => Effect.orDie(remove(dirname(file), { recursive: true, force: true }))),
        open: () => unsupportedOption('FileSystem', 'open', 'file descriptor'),
        readDirectory: (path, options) => (options?.recursive === true ? Effect.map(walk(path, ''), Array.map(Struct.get('path'))) : Effect.map(list(path), Array.map(Struct.get('name')))),
        readDirectoryEntries: (path) => Effect.map(list(path), (entries) => entries.map(({ name, kind, isLink }) => ({ name, type: isLink ? 'SymbolicLink' : KINDS[kind] }))),
        readFile: (path) => Effect.flatMap(stat(path), ({ kind }) => (kind === 'file' ? Stream.mkUint8Array(stream(path)) : readChunk(path, {}))),
        readLink: (path) => Effect.flatMap(stat(path, { resolve: true }), ({ isLink, realPath }) => (isLink && realPath !== undefined ? Effect.succeed(realPath) : fileError('NotFound', 'readLink', path))),
        realPath: (path) => Effect.flatMap(stat(path, { resolve: true }), ({ realPath }) => UndefinedOr.match(realPath, { onUndefined: () => fileError('NotFound', 'realPath', path), onDefined: Effect.succeed })),
        remove,
        rename: calls.fs.rename,
        stat: (path) =>
            Effect.filterOrElse(
                stat(path),
                (info) => !info.isLink || info.kind !== 'other',
                () => Effect.filterOrFail(stat(path, { resolve: true }), Function.flow(Struct.get('realPath'), Predicate.isNotUndefined), () => fileError('NotFound', 'stat', path)),
            ).pipe(Effect.map((info) => toFileInfo(info, false))),
        watch: () => Stream.fail(unsupportedOption('FileSystem', 'watch', 'watch')),
        writeFile: (path, data, options) => writeData(path, { base64: data.toBase64() }, options),
    });
    return FileSystem.FileSystem.of({
        ...files,
        readFileString: (path, encoding) =>
            UndefinedOr.match(encoding, { onUndefined: () => Effect.flatMap(stat(path), ({ kind, size }) => (kind !== 'file' || size <= CHUNK_LIMIT ? calls.fs.read(path) : Effect.map(files.readFile(path), (bytes) => new TextDecoder().decode(bytes)))), onDefined: (label) => files.readFileString(path, label) }),
        stream,
        writeFileString: (path, data, options) => writeData(path, data, options),
    });
});

// --- [HTTP]

const encodeBytes = (bytes: Uint8Array): EncodedBody => (bytes.byteLength === 0 ? {} : { body: { base64: bytes.toBase64() } });

const makeHttpClient = (calls: ReturnType<typeof makeCalls>) =>
    HttpClient.make(
        Effect.fnUntraced(function* (request, url, signal, fiber) {
            const unencoded = (description: string, cause?: unknown) => new HttpClientError.HttpClientError({ reason: new HttpClientError.EncodeError({ request, description, cause }) });
            const oversized = (size: string) => unencoded(`${size} are over the ${ByteSize.format(ByteSize.bytes(CHUNK_LIMIT))} a request holds`);
            const collect = (bytes: Stream.Stream<Uint8Array, unknown>, size = 0) =>
                size > CHUNK_LIMIT
                    ? Effect.fail(oversized(`${size} bytes`))
                    : bytes.pipe(
                          Stream.mapError((cause) => unencoded('body unread', cause)),
                          Stream.limitBytes(CHUNK_LIMIT, () => Stream.fail(oversized('bytes of a stream'))),
                          Stream.mkUint8Array,
                          Effect.map(encodeBytes),
                      );
            const headers = Headers.remove(request.headers, 'content-length');
            const encoded = yield* Match.valueTags(request.body, {
                Empty: () => Effect.succeed<EncodedBody>({}),
                Raw: () => Effect.fail(unencoded('unsupported option: raw body')),
                Uint8Array: (part) => (part.contentLength > CHUNK_LIMIT ? Effect.fail(oversized(`${part.contentLength} bytes`)) : Effect.succeed<EncodedBody>(part.text === undefined ? encodeBytes(part.body) : { body: part.text })),
                Stream: ({ contentLength, stream }) => collect(stream, contentLength),
                FormData: ({ formData }) =>
                    isFormData(formData)
                        ? Effect.flatMap(Effect.try({ try: () => new FormDataEncoder(formData), catch: (cause) => unencoded('form unread', cause) }), (encoder) =>
                              Effect.map(collect(Stream.fromAsyncIterable(encoder.encode(), Function.identity), Number(encoder.contentLength ?? 0)), (body): EncodedBody => ({ ...body, headers: { ...Headers.set(headers, 'content-type', encoder.contentType) } })),
                          )
                        : Effect.fail(unencoded('unsupported option: form data of another kind')),
            });
            const chunks = yield* Ref.make(Chunk.empty<Uint8Array>());
            const response = yield* calls.http.stream(url.href, { ...fiber.getRef(Engine.RequestInit), method: request.method, headers: { ...headers }, ...encoded }, { as: 'bytes', signal }).pipe(
                Channel.runForEach((piece) => Ref.update(chunks, Chunk.append(decodeBytesPiece(piece)))),
                Effect.mapError((cause) => new HttpClientError.HttpClientError({ reason: new HttpClientError.TransportError({ request, cause }) })),
            );
            const body = Stream.fromIterable(yield* Ref.get(chunks));
            return HttpServerResponse.toClientResponse(HttpServerResponse.stream(body, { status: response.status, headers: response.headers, cookies: Cookies.fromSetCookie(response.headers['set-cookie'] ?? []) }), { request });
        }),
    );

// --- [PROCESSES]

const revealWord = Match.type<CommandLine.Word>().pipe(Match.when(Redacted.isRedacted, Redacted.value<string>), Match.orElse(Function.identity<string>));
const decodeSignal = Schema.decodeUnknownOption(Signal);
const resolveOutput = (output: ChildProcess.CommandOptions['stdout']): Effect.Effect<Option.Option<Queue.Queue<Uint8Array, PlatformError.PlatformError | Cause.Done>>, PlatformError.PlatformError> =>
    Match.value(output).pipe(
        Match.whenOr(undefined, 'pipe', () => Effect.asSome(Queue.unbounded<Uint8Array, PlatformError.PlatformError | Cause.Done>())),
        Match.when('ignore', () => Effect.succeedNone),
        Match.whenOr('inherit', 'overlapped', Match.number, Sink.isSink, () => unsupportedOption('ChildProcess', 'spawn', 'output inherit, overlapped, descriptor, or sink')),
        Match.orElse((config) => resolveOutput(config.stream)),
    );

const launch = Effect.fnUntraced(function* (calls: ReturnType<typeof makeCalls>, { command, args, options: { cwd, env, extendEnv } }: ChildProcess.StandardCommand) {
    const [set, unset] = Record.partition(env ?? {}, (value) => UndefinedOr.match(value, { onUndefined: () => Result.failVoid, onDefined: (word) => Result.succeed(revealWord(word)) }));
    const replace = env !== undefined && extendEnv !== true;
    const variables = Record.filter(calls.env, (_, name) => !replace && Record.has(unset, name));
    const absent = yield* Effect.all(
        Record.map(variables, (read) => read().pipe(Effect.map(Predicate.isUndefined), Effect.orElseSucceed(Function.constFalse))),
        { concurrency: 'unbounded' },
    );
    const remove = Record.keys(unset).filter((name) => absent[name] !== true);
    const argv = [command, ...args.map(revealWord)];
    const location = UndefinedOr.map(cwd, (directory) => ({ cwd: directory }));
    const wrapped = Effect.gen(function* () {
        const search = Effect.gen(function* () {
            const path = set['PATH'] ?? (replace || Record.has(unset, 'PATH') ? undefined : yield* calls.env.PATH());
            const directories = path?.split(':') ?? (yield* Effect.map(calls.process.run(['/usr/bin/getconf', 'PATH']), ({ exitCode, stdout }) => (exitCode === 0 ? stdout.trimEnd().split(':') : [])));
            return directories.map((folder) => joinPath(folder, command));
        });
        const candidates = command.includes('/') ? [command] : yield* search.pipe(Effect.orElseSucceed(() => []));
        yield* Array.isReadonlyArrayEmpty(candidates)
            ? Effect.void
            : Effect.findFirst(candidates, (file) => calls.fs.exists(file.startsWith('/') ? file : joinPath(cwd ?? '', file))).pipe(Effect.filterOrFail(Option.isSome, () => PlatformError.systemError({ _tag: 'NotFound', module: 'process', method: 'open', pathOrDescriptor: command })));
        const prefix = replace ? ['-i', '--', ...Record.collect(set, (name, value) => `${name}=${value}`)] : [...remove.flatMap((name) => ['-u', name]), '--'];
        return { argv: ['/usr/bin/env', ...prefix, ...argv], ...(!replace && { env: set }) };
    });
    return { ...location, ...(replace || Array.isReadonlyArrayNonEmpty(remove) ? yield* wrapped : { argv, env: set }) };
});

const makeSpawner = (calls: ReturnType<typeof makeCalls>) =>
    ChildProcessSpawner.make(
        Effect.fnUntraced(function* (spawned: ChildProcess.Command) {
            const stage = yield* spawned.pipe(
                Result.liftPredicate(ChildProcess.isStandardCommand, () => unsupportedOption('ChildProcess', 'spawn', 'pipeline')),
                Result.filterOrFail(
                    ({ options: { additionalFds, shell = false } }) => shell === false && additionalFds === undefined,
                    ({ options: { additionalFds } }) => unsupportedOption('ChildProcess', 'spawn', additionalFds === undefined ? 'shell' : 'descriptors past stderr'),
                ),
                Effect.fromResult,
            );
            const { command, options } = stage;
            const ofCommand = <A>(call: Effect.Effect<A, PlatformError.PlatformError>) => Effect.mapError(call, (error) => (error.reason._tag === 'BadArgument' ? error : PlatformError.systemError({ ...error.reason, pathOrDescriptor: command })));
            const config = Match.value(options.stdin).pipe(
                Match.when(Predicate.hasProperty('stream'), (stdin) => stdin),
                Match.orElse((stream) => ({ stream, endOnDone: true })),
            );
            const { input, ...outputQueues } = yield* Effect.all({
                input: Match.value(config.stream ?? 'pipe').pipe(
                    Match.whenOr('inherit', 'overlapped', Match.number, () => unsupportedOption('ChildProcess', 'spawn', 'input inherit, overlapped, or descriptor')),
                    Match.orElse((accepted) => Effect.succeed(accepted)),
                ),
                stdout: resolveOutput(options.stdout),
                stderr: resolveOutput(options.stderr),
            });
            const request = yield* launch(calls, stage);
            const { token, pid } = yield* Effect.acquireRelease(ofCommand(calls.process.open(request)), (opened) => Effect.ignore(ofCommand(calls.process.close({ token: opened.token }))));
            const send = (bytes: Uint8Array) =>
                bytes.byteLength > 0
                    ? Effect.forEach(
                          Array.makeBy(Math.ceil(bytes.byteLength / CHUNK_LIMIT), (index) => bytes.subarray(index * CHUNK_LIMIT, (index + 1) * CHUNK_LIMIT)),
                          (slice) => ofCommand(calls.process.send({ token, base64: slice.toBase64() })),
                          { discard: true },
                      )
                    : Effect.void;
            const endInput = Effect.ignore(ofCommand(calls.process.end({ token })));
            const endOnDone = (config.endOnDone ?? true) ? endInput : Effect.void;
            const exit = yield* Deferred.make<ProcessSpawnResult, PlatformError.PlatformError>();
            const running = exit.pipe(Deferred.isDone, Effect.map(Boolean.not));
            const signalChild = (signal: ChildSignal['signal']) => ofCommand(calls.process.signal({ token, signal, to: 'group' })).pipe(Effect.catch((error) => Effect.when(error, running)));
            yield* ofCommand(calls.process.read({ token, as: 'bytes' })).pipe(
                Effect.flatMap((piece) =>
                    Match.value(piece).pipe(
                        Match.when({ exit: Match.defined }, (ended) => exit.pipe(Deferred.succeed(ended.exit), Effect.as(true))),
                        Match.orElse((chunk) => Option.match(outputQueues[chunk.stream], { onNone: () => Effect.succeed(false), onSome: (queue) => Queue.offer(queue, decodeBytesPiece(chunk)).pipe(Effect.as(false)) })),
                    ),
                ),
                Effect.repeat({ until: Function.identity<boolean> }),
                Effect.onError((cause) => Deferred.failCause(exit, cause)),
                Effect.onExit((done) => Effect.forEach(Array.getSomes(Record.values(outputQueues)), (queue) => Exit.getCause(done).pipe(Option.filter(Predicate.not(Cause.hasInterruptsOnly)), Option.match({ onNone: () => Queue.end(queue), onSome: (cause) => Queue.failCause(queue, cause) })), { discard: true })),
                Effect.forkScoped({ startImmediately: true }),
            );
            const streams = Record.map(outputQueues, Option.match({ onNone: () => Stream.empty, onSome: Stream.fromQueue }));
            const exitResult = Deferred.await(exit);
            const awaitExit = Effect.ignore(exitResult);
            return ChildProcessSpawner.makeHandle({
                pid: ChildProcessSpawner.ProcessId(pid ?? 0),
                exitCode: Effect.flatMap(exitResult, (result) =>
                    Effect.fromOption(Option.fromNullOr(result.code), () => PlatformError.systemError({ _tag: 'Unknown', module: 'ChildProcess', method: 'exitCode', pathOrDescriptor: command, description: `ended by ${result.signal}`, cause: result })).pipe(Effect.map(ChildProcessSpawner.ExitCode)),
                ),
                exitStatus: Effect.gen(function* (): Effect.fn.Return<ChildProcessSpawner.ExitStatus, PlatformError.PlatformError> {
                    const result = yield* exitResult;
                    return result.code === null
                        ? {
                              _tag: 'Signaled',
                              signal: yield* Effect.fromOption(decodeSignal(result.signal?.split('@', 1)[0]), () => PlatformError.systemError({ _tag: 'InvalidData', module: 'ChildProcess', method: 'exitStatus', pathOrDescriptor: command, description: `unsupported exit signal ${result.signal}`, cause: result })),
                          }
                        : { _tag: 'Exited', code: ChildProcessSpawner.ExitCode(result.code) };
                }),
                isRunning: running,
                kill: (killOptions) =>
                    Match.value(killOptions?.killSignal ?? 'SIGTERM').pipe(
                        Match.when(Match.is('SIGTERM', 'SIGKILL', 'SIGINT', 'SIGHUP', 'SIGQUIT', 'SIGUSR1', 'SIGUSR2', 'SIGSTOP', 'SIGCONT', 'SIGWINCH'), (requested) =>
                            signalChild(requested).pipe(Effect.andThen(awaitExit.pipe(Effect.timeoutOrElse({ duration: killOptions?.forceKillAfter ?? Duration.infinity, orElse: () => Effect.andThen(signalChild('SIGKILL'), awaitExit) }))), Effect.when(running), Effect.asVoid),
                        ),
                        Match.orElse((requested) => unsupportedOption('ChildProcess', 'kill', `signal ${requested}`)),
                    ),
                stdin: yield* Match.value(input).pipe(
                    Match.when('ignore', () => Effect.as(endInput, Sink.drain)),
                    Match.when(Stream.isStream, (stream) =>
                        Stream.runForEach(stream, send).pipe(
                            Effect.ensuring(endOnDone),
                            Effect.catchCause((cause) => (Cause.hasInterruptsOnly(cause) ? Effect.void : exit.pipe(Deferred.failCause(cause)))),
                            Effect.forkScoped({ startImmediately: true }),
                            Effect.as(Sink.drain),
                        ),
                    ),
                    Match.orElse(() => Effect.succeed(Sink.forEach(send).pipe(Sink.ensuring(endOnDone)))),
                ),
                ...streams,
                all: Stream.merge(streams.stdout, streams.stderr),
                getInputFd: () => Sink.drain,
                getOutputFd: () => Stream.empty,
                unref: Effect.succeed(Effect.void),
            });
        }),
    );

// --- [PERSISTENCE]

const makeKeyValueStore = ({ store }: ReturnType<typeof makeCalls>) => {
    const mapFailure = (method: string, key?: string) => Effect.mapError((cause: ModError) => new KeyValueStore.KeyValueStoreError({ method, message: cause.message, cause, ...(key !== undefined && { key }) }));
    const keys = store.keys().pipe(mapFailure('keys'));
    const remove = (key: string) => store.delete(key).pipe(mapFailure('delete', key));
    const values = KeyValueStore.makeStringOnly({
        get: (key) =>
            store.get(key).pipe(
                Effect.map((value) => (Predicate.isString(value) ? value : undefined)),
                mapFailure('get', key),
            ),
        set: (key, value) => store.set(key, value).pipe(mapFailure('set', key)),
        remove,
        clear: Effect.flatMap(keys, Effect.forEach(remove, { discard: true })),
        size: Effect.map(keys, Array.length),
        keys,
    });
    return KeyValueStore.prefix(values, 'key-value/');
};

// --- [CONFIGURATION]

const makeConfigProvider = (calls: ReturnType<typeof makeCalls>, pluginOptions: PluginOptions) =>
    Effect.map(
        Effect.cached(
            calls.process.hookEnv().pipe(
                Effect.tapError((error) => Effect.logDebug('process.hookEnv unavailable', Cause.fail(error))),
                Effect.orElseSucceed(Record.empty<string, string>),
                Effect.map((variables) => ConfigProvider.fromEnvRecord(variables)),
            ),
        ),
        (hookEnv) => ConfigProvider.make((path) => Effect.flatMap(hookEnv, (provider) => provider.load(path))).pipe(ConfigProvider.orElse(ConfigProvider.fromUnknown(pluginOptions))),
    );

// --- [COMPOSITION] ---------------------------------------------------------------------

const hostServices = (calls: ReturnType<typeof makeCalls>, pluginOptions: PluginOptions) =>
    Layer.mergeAll(
        Effect.succeed(makeHttpClient(calls)).pipe(HttpClient.layerMergedContext),
        Layer.effect(FileSystem.FileSystem, makeFileSystem(calls)),
        Layer.succeed(ChildProcessSpawner.ChildProcessSpawner)(makeSpawner(calls)),
        Layer.succeed(KeyValueStore.KeyValueStore)(makeKeyValueStore(calls)),
        ConfigProvider.layer(makeConfigProvider(calls, pluginOptions)),
        Layer.succeed(Scheduler.Scheduler)(new TimeSlicedScheduler()),
        Logger.layer([Logger.map(Logger.formatSimple, (line) => Effect.runSync(calls.ui.log(line, { to: 'debug' })))]),
    ).pipe(Layer.provideMerge(Layer.merge(Path.layer, SecureRandom.layerWebCrypto)));

// --- [EXPORTS] -------------------------------------------------------------------------

export { hostServices };
