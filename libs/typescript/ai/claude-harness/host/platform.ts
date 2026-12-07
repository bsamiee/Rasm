import { Signal } from '@rasm/process/signal';
import type { Child, ChildSignal, EngineInterface, FsBytes, FsStat, FsStatOptions, HttpStreamChunk, ProcessSpawnResult } from 'claude-code';
import { Array, Boolean, Bytes, ByteSize, Cause, Clock, ConfigProvider, DateTime, Deferred, Effect, Exit, type Fiber, FileSystem, Function, Layer, Logger, Match, Option, Path, PlatformError, Predicate, Queue, Record, Redacted, Result, Scheduler, Sink, Stream, Struct } from 'effect';
import { Headers, HttpClient, HttpClientError, type HttpClientRequest, HttpClientResponse } from 'effect/http';
import { KeyValueStore } from 'effect/persistence';
import { ChildProcess, ChildProcessSpawner, type CommandLine } from 'effect/process';
import { call } from '#/host/call';

// --- [TYPES] ---------------------------------------------------------------------------

type PlatformHost = HttpClient.HttpClient | FileSystem.FileSystem | ChildProcessSpawner.ChildProcessSpawner | KeyValueStore.KeyValueStore | Path.Path;
type OutputQueues = Record.ReadonlyRecord<'stdout' | 'stderr', Option.Option<Queue.Queue<Uint8Array, PlatformError.PlatformError | Cause.Done>>>;
type EncodedBody = { readonly body?: string | FsBytes | undefined; readonly contentType?: string | undefined };
type StdinMode = { readonly _tag: 'Pipe'; readonly endOnDone: boolean } | { readonly _tag: 'Ignore' } | { readonly _tag: 'Stream'; readonly stream: Stream.Stream<Uint8Array, PlatformError.PlatformError>; readonly endOnDone: boolean };

// --- [CONSTANTS] -----------------------------------------------------------------------

const CHUNK_LIMIT = Number(ByteSize.mebibytes(4));
const ENCODER = new TextEncoder();
const KINDS = { file: 'File', dir: 'Directory', other: 'Unknown' } as const satisfies Record<FsStat['kind'], FileSystem.File.Type>;
const NULL_BODY_STATUSES: ReadonlySet<number> = new Set([204, 205, 304]);
const SENDABLE_SIGNALS: ReadonlySet<string> = new Set<ChildSignal['signal']>(['SIGTERM', 'SIGKILL', 'SIGINT', 'SIGHUP', 'SIGQUIT', 'SIGUSR1', 'SIGUSR2', 'SIGSTOP', 'SIGCONT', 'SIGWINCH']);
const EMPTY_FILE_INFO = { atime: Option.none(), birthtime: Option.none(), dev: 0n, ino: Option.none(), mode: 0, nlink: Option.none(), uid: Option.none(), gid: Option.none(), rdev: Option.none(), blksize: Option.none(), blocks: Option.none() } as const;

// --- [SERVICES] ------------------------------------------------------------------------

class TimeSlicedScheduler extends Scheduler.MixedScheduler {
    static readonly #sliceNanos = 8_000_000n;
    #fiberId = -1;
    #ops = 0;
    #start = 0n;

    override shouldYield(fiber: Fiber.Fiber<unknown, unknown>) {
        const continuing = this.#fiberId === fiber.id && fiber.currentOpCount > this.#ops;
        const sampled = !continuing || (fiber.currentOpCount & 15) === 0;
        const now = sampled ? fiber.getRef(Clock.Clock).monotonicTimeNanosUnsafe() : this.#start;
        this.#start = continuing ? this.#start : now;
        const due = super.shouldYield(fiber) || (continuing && sampled && now - this.#start >= TimeSlicedScheduler.#sliceNanos);
        this.#fiberId = due ? -1 : fiber.id;
        this.#ops = fiber.currentOpCount;
        return due;
    }
}

// --- [OPERATIONS] ----------------------------------------------------------------------

const unsupportedOption = (module: string, method: string, option: string) => PlatformError.badArgument({ module, method, description: `unsupported option: ${option}` });
const unsupportedFs = (name: string) => () => unsupportedOption('FileSystem', name, name);
const revealWord = (word: CommandLine.Word) => (Redacted.isRedacted(word) ? Redacted.value(word) : word);
const isNotFound = (error: PlatformError.PlatformError) => error.reason._tag === 'NotFound';
const isSendableSignal = (signal: string): signal is ChildSignal['signal'] => SENDABLE_SIGNALS.has(signal);
const toExitSignal = (signal: string | null): ChildProcess.Signal =>
    Option.fromNullOr(signal).pipe(
        Option.flatMap(Signal.parse),
        Option.getOrElse(() => 'SIGTERM' as const),
    );
const stripTrailingSlashes = (path: string) => {
    const trimmed = path.replace(/\/+$/u, '');
    return trimmed === '' && path !== '' ? '/' : trimmed;
};
const joinPath = (folder: string, name: string) => (folder === '' ? name : `${folder.replace(/\/$/u, '')}/${name}`);
const isUtf8 = (encoding: string | undefined) => encoding === undefined || /^utf-?8$/iu.test(encoding);
const decodeBytesPiece = (piece: HttpStreamChunk | { readonly base64?: string; readonly text?: string }) => (piece.base64 === undefined ? ENCODER.encode(piece.text ?? '') : Uint8Array.fromBase64(piece.base64));
const encodeBytes = (bytes: Uint8Array): EncodedBody => (bytes.byteLength === 0 ? {} : { body: { base64: bytes.toBase64() } });
const decodePage =
    (offset: number) =>
    ({ base64 }: { readonly base64: string }) => {
        const piece = Uint8Array.fromBase64(base64);
        return [[piece], piece.byteLength < CHUNK_LIMIT ? Option.none<number>() : Option.some(offset + piece.byteLength)] as const;
    };
const notFound = (method: string, pathOrDescriptor: string) => PlatformError.systemError({ _tag: 'NotFound', module: 'FileSystem', method, pathOrDescriptor });
const maybeFound = <A>(effect: Effect.Effect<A, PlatformError.PlatformError>, force: boolean) => effect.pipe(Effect.asSome, force ? Effect.catchIf(isNotFound, () => Effect.succeedNone) : Function.identity);
const toFileInfo = ({ kind, mtimeMs, size, isLink }: FsStat, follow: boolean): FileSystem.File.Info => ({ ...EMPTY_FILE_INFO, type: !follow && isLink ? 'SymbolicLink' : KINDS[kind], mtime: DateTime.make(mtimeMs).pipe(Option.map(DateTime.toDateUtc)), size: ByteSize.bytes(size) });
const encodeRequestBody = (request: HttpClientRequest.HttpClientRequest): Effect.Effect<EncodedBody, HttpClientError.HttpClientError> => {
    const encodeError = (cause: unknown) => new HttpClientError.HttpClientError({ reason: new HttpClientError.EncodeError({ request, cause }) });
    return Match.value(request.body).pipe(
        Match.tag('Empty', () => Effect.succeed<EncodedBody>({})),
        Match.tag('Uint8Array', (part) => Effect.succeed<EncodedBody>(part.text === undefined ? encodeBytes(part.body) : { body: part.text })),
        Match.tag('Stream', ({ stream }) =>
            Stream.mapError(stream, encodeError).pipe(
                Stream.mkArrayBuffer,
                Effect.map((buffer) => encodeBytes(new Uint8Array(buffer))),
            ),
        ),
        Match.tag('FormData', ({ formData }) => {
            const serialized = new Response(formData);
            const contentType = serialized.headers.get('content-type') ?? undefined;
            return Effect.tryPromise({ try: () => serialized.arrayBuffer(), catch: encodeError }).pipe(Effect.map((buffer): EncodedBody => ({ ...encodeBytes(new Uint8Array(buffer)), contentType })));
        }),
        Match.orElse(() => Effect.fail(new HttpClientError.HttpClientError({ reason: new HttpClientError.EncodeError({ request, description: 'unsupported option: raw body' }) }))),
    );
};
const resolveStdin = (stdin: ChildProcess.CommandOptions['stdin']): Effect.Effect<StdinMode, PlatformError.PlatformError> => {
    const isDirect = stdin === undefined || Predicate.isString(stdin) || Predicate.isNumber(stdin) || Stream.isStream(stdin);
    const stream = (isDirect ? stdin : stdin.stream) ?? 'pipe';
    const endOnDone = isDirect ? true : (stdin.endOnDone ?? true);
    return Match.value(stream).pipe(
        Match.when(Stream.isStream, (source) => Effect.succeed<StdinMode>({ _tag: 'Stream', stream: source, endOnDone })),
        Match.when('pipe', () => Effect.succeed<StdinMode>({ _tag: 'Pipe', endOnDone })),
        Match.when('ignore', () => Effect.succeed<StdinMode>({ _tag: 'Ignore' })),
        Match.orElse(() => unsupportedOption('ChildProcess', 'spawn', 'input inherit, overlapped, or descriptor')),
    );
};
const resolveOutput = (output: ChildProcess.CommandOptions['stdout']): Effect.Effect<Option.Option<Queue.Queue<Uint8Array, PlatformError.PlatformError | Cause.Done>>, PlatformError.PlatformError> => {
    const isDirect = output === undefined || Predicate.isString(output) || Predicate.isNumber(output) || Sink.isSink(output);
    return Match.value((isDirect ? output : output.stream) ?? 'pipe').pipe(
        Match.when('pipe', () => Effect.asSome(Queue.unbounded<Uint8Array, PlatformError.PlatformError | Cause.Done>())),
        Match.when('ignore', () => Effect.succeedNone),
        Match.orElse(() => unsupportedOption('ChildProcess', 'spawn', 'output inherit, overlapped, descriptor, or sink')),
    );
};
const finishQueues = (exit: Deferred.Deferred<ProcessSpawnResult, PlatformError.PlatformError>, queues: OutputQueues, done: Exit.Exit<unknown, PlatformError.PlatformError>) => {
    const failed = Exit.isFailure(done);
    const closeQueue = (queue: Queue.Queue<Uint8Array, PlatformError.PlatformError | Cause.Done>) => (failed && !Cause.hasInterruptsOnly(done.cause) ? Queue.failCause(queue, done.cause) : Queue.end(queue));
    return Effect.andThen(failed ? Deferred.failCause(exit, done.cause) : Effect.void, Effect.forEach(Array.getSomes(Record.values(queues)), closeQueue, { discard: true }));
};
const buildOpenRequest = (program: string, args: readonly CommandLine.Word[], options: ChildProcess.CommandOptions) => {
    const [set, unset] = Record.partition(options.env ?? {}, (value) => (value === undefined ? Result.failVoid : Result.succeed(revealWord(value))));
    const unsetFlags = Record.keys(unset).flatMap((name) => ['-u', name]);
    const words = [program, ...args.map(revealWord)];
    const cwd = options.cwd === undefined ? {} : { cwd: options.cwd };
    return Match.value({ clear: options.env !== undefined && options.extendEnv !== true, hasUnset: Array.isArrayNonEmpty(unsetFlags) }).pipe(
        Match.when({ clear: true }, () => ({ argv: ['env', '-i', '--', ...Record.collect(set, (name, value) => `${name}=${value}`), ...words], ...cwd })),
        Match.when({ hasUnset: true }, () => ({ argv: ['env', ...unsetFlags, '--', ...words], env: set, ...cwd })),
        Match.orElse(() => ({ argv: words, env: set, ...cwd })),
    );
};

// --- [COMPOSITION] ---------------------------------------------------------------------

function make($: EngineInterface) {
    const stat = (path: string, options?: FsStatOptions) => call('fs.stat', path, () => $.fs.stat(path, options));
    const list = (path: string) => call('fs.list', path, () => $.fs.list(path));
    const readChunk = (path: string, range: { readonly offset?: number; readonly length?: number }) => call('fs.read', path, () => $.fs.read(path, { as: 'bytes', ...range }));
    const signalChild = (token: Child, program: string, signal: ChildSignal['signal'], exit: Deferred.Deferred<ProcessSpawnResult, PlatformError.PlatformError>) =>
        call('process.signal', program, () => $.process.signal({ token, signal, to: 'group' })).pipe(Effect.catch((error) => Effect.when(error, exit.pipe(Deferred.isDone, Effect.map(Boolean.not)))));
    const storeCall = <A>(method: keyof EngineInterface['store'], kvMethod: string, key: string | undefined, run: () => PromiseLike<A>) =>
        call(`store.${method}`, key ?? $.plugin.name, run).pipe(Effect.mapError((cause) => new KeyValueStore.KeyValueStoreError({ method: kvMethod, ...(key === undefined ? {} : { key }), message: cause.message, cause })));
    const keys = storeCall('keys', 'keys', undefined, () => $.store.keys());
    const removeKey = (key: string) => storeCall('delete', 'remove', key, () => $.store.delete(key));
    const walkDirectory = (folder: string, prefix: string): Effect.Effect<string[], PlatformError.PlatformError> =>
        Effect.flatMap(list(folder), (entries) =>
            Effect.forEach(entries, ({ name, kind, isLink }) => {
                const relative = prefix === '' ? name : `${prefix}/${name}`;
                return !isLink && kind === 'dir' ? Effect.map(walkDirectory(joinPath(folder, name), relative), Array.prepend(relative)) : Effect.succeed([relative]);
            }).pipe(Effect.map(Array.flatten)),
        );
    const writeData = (path: string, payload: string | FsBytes, options?: Parameters<FileSystem.FileSystem['writeFile']>[2]) =>
        Match.value({ flag: options?.flag ?? 'w', mode: options?.mode }).pipe(
            Match.when({ flag: 'w', mode: undefined }, () => call('fs.write', path, () => $.fs.write(path, payload))),
            Match.when({ flag: 'wx', mode: undefined }, () =>
                Effect.flatMap(
                    call('fs.write', path, () => $.fs.write(path, payload, { ifVersion: 0 })),
                    ({ isSet }) => (isSet ? Effect.void : PlatformError.systemError({ _tag: 'AlreadyExists', module: 'FileSystem', method: 'writeFile', pathOrDescriptor: path })),
                ),
            ),
            Match.orElse(() => unsupportedOption('FileSystem', 'writeFile', 'flag or mode')),
        );
    const removeOne = (target: string, force: boolean) => {
        const deleted = call('fs.remove', target, () => $.fs.remove(target));
        return force ? Effect.catchIf(deleted, isNotFound, () => Effect.void) : deleted;
    };
    const removeDirectory = (folder: string, force: boolean): Effect.Effect<void, PlatformError.PlatformError> =>
        maybeFound(list(folder), force).pipe(
            Effect.flatMap(
                Option.match({
                    onNone: () => Effect.void,
                    onSome: (entries) => Effect.forEach(entries, ({ name, kind, isLink }) => (!isLink && kind === 'dir' ? removeDirectory(joinPath(folder, name), force) : removeOne(joinPath(folder, name), force)), { discard: true }).pipe(Effect.andThen(removeOne(folder, force))),
                }),
            ),
        );
    const removeTree = (rawPath: string, force: boolean) => {
        const target = stripTrailingSlashes(rawPath);
        return maybeFound(stat(target), force).pipe(Effect.flatMap(Option.match({ onNone: () => Effect.void, onSome: ({ isLink, kind }) => (!isLink && kind === 'dir' ? removeDirectory(target, force) : removeOne(target, force)) })));
    };
    const readFileBytes = (path: string, kind: FsStat['kind']) =>
        kind === 'file' ? Stream.paginate(0, (offset) => Effect.map(readChunk(path, { offset, length: CHUNK_LIMIT }), decodePage(offset))).pipe(Stream.runCollect, Effect.map(Bytes.concat)) : Effect.map(readChunk(path, {}), ({ base64 }) => Uint8Array.fromBase64(base64));
    const statFollowed = (path: string) =>
        Effect.flatMap(stat(path), (info) => (!info.isLink || info.kind !== 'other' ? Effect.succeed(toFileInfo(info, true)) : Effect.flatMap(stat(path, { resolve: true }), (resolved) => (resolved.realPath === undefined ? notFound('stat', path) : Effect.succeed(toFileInfo(resolved, true))))));
    const baseFs = FileSystem.make({
        chmod: unsupportedFs('chmod'),
        chown: unsupportedFs('chown'),
        link: unsupportedFs('link'),
        makeDirectory: unsupportedFs('makeDirectory'),
        makeTempDirectory: unsupportedFs('makeTempDirectory'),
        makeTempDirectoryScoped: unsupportedFs('makeTempDirectoryScoped'),
        makeTempFile: unsupportedFs('makeTempFile'),
        makeTempFileScoped: unsupportedFs('makeTempFileScoped'),
        readLink: unsupportedFs('readLink'),
        symlink: unsupportedFs('symlink'),
        truncate: unsupportedFs('truncate'),
        utimes: unsupportedFs('utimes'),
        access: (path, options) =>
            options?.readable === true || options?.writable === true
                ? unsupportedOption('FileSystem', 'access', 'readable or writable check')
                : call('fs.exists', path, () => $.fs.exists(path)).pipe(
                      Effect.filterOrFail(Predicate.isTruthy, () => notFound('access', path)),
                      Effect.asVoid,
                  ),
        copy: () => unsupportedOption('FileSystem', 'copy', 'recursive copy'),
        copyFile: (fromPath, toPath) => call('fs.copy', fromPath, () => $.fs.copy(fromPath, toPath)),
        lstat: (path) => Effect.map(stat(path), (info) => toFileInfo(info, false)),
        open: () => unsupportedOption('FileSystem', 'open', 'file descriptor'),
        readDirectory: (path, options) => (options?.recursive === true ? walkDirectory(path, '') : Effect.map(list(path), Array.map(Struct.get('name')))),
        readDirectoryEntries: (path) => Effect.map(list(path), (entries) => entries.map(({ name, kind, isLink }) => ({ name, type: isLink ? ('SymbolicLink' as const) : KINDS[kind] }))),
        readFile: (path) => Effect.flatMap(stat(path), ({ kind }) => readFileBytes(path, kind)),
        realPath: (path) => Effect.flatMap(stat(path, { resolve: true }), ({ realPath }) => (realPath === undefined ? notFound('realPath', path) : Effect.succeed(realPath))),
        remove: (path, options) => (options?.recursive === true ? removeTree(path, options.force === true) : removeOne(stripTrailingSlashes(path), options?.force === true)),
        rename: (oldPath, newPath) => call('fs.rename', oldPath, () => $.fs.rename(oldPath, newPath)),
        stat: statFollowed,
        watch: () => Stream.fail(unsupportedOption('FileSystem', 'watch', 'watch')),
        writeFile: (path, data, options) => writeData(path, { base64: data.toBase64() }, options),
    });
    const readFileString = (path: string, encoding?: string) =>
        isUtf8(encoding) ? Effect.flatMap(stat(path), ({ kind, size }) => (kind !== 'file' || size <= CHUNK_LIMIT ? call('fs.read', path, () => $.fs.read(path)) : Effect.map(readFileBytes(path, kind), (bytes) => new TextDecoder('utf-8').decode(bytes)))) : baseFs.readFileString(path, encoding);
    const sendBytes = (token: Child, program: string) => (bytes: Uint8Array) =>
        bytes.byteLength === 0
            ? Effect.void
            : Effect.forEach(
                  Array.makeBy(Math.ceil(bytes.byteLength / CHUNK_LIMIT), (index) => bytes.subarray(index * CHUNK_LIMIT, (index + 1) * CHUNK_LIMIT)),
                  (slice) => call('process.send', program, () => $.process.send({ token, base64: slice.toBase64() })),
                  { discard: true },
              );
    const httpClient = HttpClient.make(
        Effect.fnUntraced(function* (request, url, signal) {
            const transportError = (cause: unknown) => new HttpClientError.HttpClientError({ reason: new HttpClientError.TransportError({ request, cause }) });
            const { body, contentType } = yield* encodeRequestBody(request);
            const stripped = Headers.remove(request.headers, 'content-length');
            const headers = { ...(contentType === undefined ? stripped : Headers.set(stripped, 'content-type', contentType)) };
            const feed = yield* Effect.acquireDisposable(
                Effect.try({
                    try: () => {
                        const opened = $.http.stream(url.href, { method: request.method, headers, ...(body === undefined ? {} : { body }) }, { as: 'bytes', signal });
                        opened.result.catch(Function.constVoid);
                        return opened;
                    },
                    catch: transportError,
                }),
            );
            const pieces = yield* Effect.tryPromise({ try: () => globalThis.Array.fromAsync(feed, decodeBytesPiece), catch: transportError });
            const { status, headers: responseHeaders } = yield* Effect.tryPromise({ try: () => feed.result, catch: transportError });
            const payload = NULL_BODY_STATUSES.has(status) ? null : Bytes.concat(pieces);
            return HttpClientResponse.fromWeb(request, yield* Effect.try({ try: () => new Response(payload, { status, headers: responseHeaders }), catch: transportError }));
        }, Effect.scoped),
    );
    const spawner = ChildProcessSpawner.make(
        Effect.fnUntraced(function* (command: ChildProcess.Command) {
            const { command: program, args, options } = ChildProcess.isStandardCommand(command) ? command : yield* unsupportedOption('ChildProcess', 'spawn', 'pipeline');
            yield* (options.shell ?? false) === false ? Effect.void : unsupportedOption('ChildProcess', 'spawn', 'shell');
            yield* options.additionalFds === undefined ? Effect.void : unsupportedOption('ChildProcess', 'spawn', 'descriptors past stderr');
            const [stdinMode, stdout, stderr] = yield* Effect.all([resolveStdin(options.stdin), resolveOutput(options.stdout), resolveOutput(options.stderr)]);
            const queues: OutputQueues = { stdout, stderr };
            const opened = yield* Effect.acquireRelease(
                call('process.open', program, () => $.process.open(buildOpenRequest(program, args, options))),
                ({ token }) => Effect.ignore(call('process.close', program, () => $.process.close({ token }))),
            );
            const { token } = opened;
            const send = sendBytes(token, program);
            const endInput = call('process.end', program, () => $.process.end({ token }));
            const readNext = call('process.read', program, () => $.process.read({ token, as: 'bytes' }));
            const exit = yield* Deferred.make<ProcessSpawnResult, PlatformError.PlatformError>();
            const readPiece = Effect.flatMap(readNext, (piece) => ('exit' in piece ? exit.pipe(Deferred.succeed(piece.exit), Effect.as(true)) : Option.match(queues[piece.stream], { onNone: () => Effect.succeed(false), onSome: (queue) => Effect.as(Queue.offer(queue, decodeBytesPiece(piece)), false) })));
            yield* readPiece.pipe(
                Effect.repeat({ until: (ended) => ended }),
                Effect.onExit((done) => finishQueues(exit, queues, done)),
                Effect.forkScoped({ startImmediately: true }),
            );
            yield* Match.valueTags(stdinMode, {
                Pipe: () => Effect.void,
                Ignore: () => Effect.ignore(endInput),
                Stream: ({ stream, endOnDone }) =>
                    Stream.runForEach(stream, send).pipe(
                        Effect.ensuring(endOnDone ? Effect.ignore(endInput) : Effect.void),
                        Effect.catchCause((cause) => (Cause.hasInterruptsOnly(cause) ? Effect.void : Deferred.failCause(exit, cause))),
                        Effect.forkScoped({ startImmediately: true }),
                        Effect.asVoid,
                    ),
            });
            const streams = Record.map(queues, Option.match({ onNone: () => Stream.empty, onSome: Stream.fromQueue }));
            const ended = Deferred.await(exit);
            const awaitExit = Effect.ignore(ended);
            const kill = (killOptions?: ChildProcess.KillOptions) => {
                const requested = killOptions?.killSignal ?? 'SIGTERM';
                const forceKillAfter = killOptions?.forceKillAfter;
                const waitStop = forceKillAfter === undefined ? awaitExit : awaitExit.pipe(Effect.timeoutOption(forceKillAfter), Effect.flatMap(Option.match({ onSome: () => Effect.void, onNone: () => Effect.andThen(signalChild(token, program, 'SIGKILL', exit), awaitExit) })));
                return isSendableSignal(requested)
                    ? exit.pipe(
                          Deferred.isDone,
                          Effect.flatMap((done) => (done ? Effect.void : Effect.andThen(signalChild(token, program, requested, exit), waitStop))),
                      )
                    : unsupportedOption('ChildProcess', 'kill', `signal ${requested}`);
            };
            const pipeSink = stdinMode._tag === 'Pipe' && stdinMode.endOnDone ? Sink.ensuring(Sink.forEach(send), Effect.ignore(endInput)) : Sink.forEach(send);
            return ChildProcessSpawner.makeHandle({
                pid: ChildProcessSpawner.ProcessId(opened.pid ?? 0),
                exitCode: Effect.flatMap(ended, (result) =>
                    result.code === null ? PlatformError.systemError({ _tag: 'Unknown', module: 'ChildProcess', method: 'exitCode', pathOrDescriptor: program, description: `ended by ${result.signal}`, cause: result }) : Effect.succeed(ChildProcessSpawner.ExitCode(result.code)),
                ),
                exitStatus: Effect.map(ended, ({ code, signal }): ChildProcessSpawner.ExitStatus => (code === null ? { _tag: 'Signaled', signal: toExitSignal(signal) } : { _tag: 'Exited', code: ChildProcessSpawner.ExitCode(code) })),
                isRunning: exit.pipe(Deferred.isDone, Effect.map(Boolean.not)),
                kill,
                stdin: stdinMode._tag === 'Pipe' ? pipeSink : Sink.drain,
                ...streams,
                all: Stream.merge(streams.stdout, streams.stderr),
                getInputFd: () => Sink.drain,
                getOutputFd: () => Stream.empty,
                unref: Effect.succeed(Effect.void),
            });
        }),
    );
    return Layer.mergeAll(
        Effect.succeed(httpClient).pipe(HttpClient.layerMergedContext),
        Layer.succeed(FileSystem.FileSystem)(FileSystem.FileSystem.of({ ...baseFs, readFileString, writeFileString: (path, data, options) => writeData(path, data, options) })),
        Layer.succeed(ChildProcessSpawner.ChildProcessSpawner)(spawner),
        Layer.succeed(KeyValueStore.KeyValueStore)(
            KeyValueStore.makeStringOnly({
                get: (key) =>
                    Effect.map(
                        storeCall('get', 'get', key, () => $.store.get(key)),
                        (value) => (Predicate.isString(value) ? value : undefined),
                    ),
                set: (key, value) => storeCall('set', 'set', key, () => $.store.set(key, value)),
                remove: removeKey,
                clear: Effect.flatMap(keys, Effect.forEach(removeKey, { discard: true })),
                size: Effect.map(keys, Array.length),
                keys,
            }),
        ),
        ConfigProvider.layer(call('process.hookEnv', $.plugin.name, () => $.process.hookEnv()).pipe(Effect.map(ConfigProvider.fromEnvRecord))),
        Path.layer,
        Layer.succeed(Scheduler.Scheduler)(new TimeSlicedScheduler()),
        Logger.layer([Logger.map(Logger.formatSimple, (line) => $.ui.log(line, { to: 'debug' }))]),
    );
}

const PlatformHost = { make } as const;

// --- [EXPORTS] -------------------------------------------------------------------------

export { PlatformHost };
