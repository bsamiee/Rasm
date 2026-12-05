import type { Child, ChildSignal, EngineInterface, FsBytes, FsStat, FsStatOptions, HttpStreamChunk, ProcessSpawnResult } from 'claude-code';
import { Array, Boolean, Bytes, ByteSize, Cause, Clock, ConfigProvider, DateTime, Deferred, Effect, Exit, type Fiber, FileSystem, Function, Layer, Logger, Match, Option, Path, PlatformError, Predicate, Queue, Record, Redacted, Result, Scheduler, Sink, Stream, Struct } from 'effect';
import { Headers, HttpClient, HttpClientError, type HttpClientRequest, HttpClientResponse } from 'effect/http';
import { KeyValueStore } from 'effect/persistence';
import { ChildProcess, ChildProcessSpawner, type CommandLine } from 'effect/process';
import { call } from '#/host/call';

// --- [TYPES] ---------------------------------------------------------------------------

type OutputQueues = Record.ReadonlyRecord<'stdout' | 'stderr', Option.Option<Queue.Queue<Uint8Array, PlatformError.PlatformError | Cause.Done>>>;
interface EncodedBody {
    readonly body?: string | FsBytes | undefined;
    readonly contentType?: string | undefined;
}
type StdinMode = { readonly _tag: 'Pipe'; readonly endOnDone: boolean } | { readonly _tag: 'Ignore' } | { readonly _tag: 'Stream'; readonly stream: Stream.Stream<Uint8Array, PlatformError.PlatformError>; readonly endOnDone: boolean };

// --- [CONSTANTS] -----------------------------------------------------------------------

const CHUNK_LIMIT = Number(ByteSize.mebibytes(4));
const ENCODER = new TextEncoder();
const KINDS = { file: 'File', dir: 'Directory', other: 'Unknown' } as const satisfies Record<FsStat['kind'], FileSystem.File.Type>;
const NULL_BODY_STATUSES: ReadonlySet<number> = new Set([204, 205, 304]);
const SENDABLE_SIGNALS: ReadonlySet<string> = new Set<ChildSignal['signal']>(['SIGTERM', 'SIGKILL', 'SIGINT', 'SIGHUP', 'SIGQUIT', 'SIGUSR1', 'SIGUSR2', 'SIGSTOP', 'SIGCONT', 'SIGWINCH']);
const EXIT_SIGNALS: ReadonlySet<string> = new Set<ChildProcess.Signal>([
    'SIGABRT',
    'SIGALRM',
    'SIGBUS',
    'SIGCHLD',
    'SIGCONT',
    'SIGEMT',
    'SIGFPE',
    'SIGHUP',
    'SIGILL',
    'SIGINT',
    'SIGIO',
    'SIGIOT',
    'SIGKILL',
    'SIGPIPE',
    'SIGPOLL',
    'SIGPROF',
    'SIGPWR',
    'SIGQUIT',
    'SIGSEGV',
    'SIGSTKFLT',
    'SIGSTOP',
    'SIGSYS',
    'SIGTERM',
    'SIGTRAP',
    'SIGTSTP',
    'SIGTTIN',
    'SIGTTOU',
    'SIGUNUSED',
    'SIGURG',
    'SIGUSR1',
    'SIGUSR2',
    'SIGVTALRM',
    'SIGWINCH',
    'SIGXCPU',
    'SIGXFSZ',
    'SIGBREAK',
    'SIGLOST',
    'SIGINFO',
]);

// --- [SERVICES] ------------------------------------------------------------------------

class TimeSlicedScheduler extends Scheduler.MixedScheduler {
    static readonly #sliceNanos = 8_000_000n;
    #fiber: WeakRef<Fiber.Fiber<unknown, unknown>> | undefined = undefined;
    #ops = 0;
    #start = 0n;

    override shouldYield(fiber: Fiber.Fiber<unknown, unknown>) {
        const continuing = this.#fiber?.deref() === fiber && fiber.currentOpCount > this.#ops;
        const sampled = !continuing || (fiber.currentOpCount & 15) === 0;
        const now = sampled ? fiber.getRef(Clock.Clock).monotonicTimeNanosUnsafe() : this.#start;
        if (!continuing) {
            this.#start = now;
        }
        const due = super.shouldYield(fiber) || (continuing && sampled && now - this.#start >= TimeSlicedScheduler.#sliceNanos);
        this.#fiber = due ? undefined : new WeakRef(fiber);
        this.#ops = fiber.currentOpCount;
        return due;
    }
}

// --- [OPERATIONS] ----------------------------------------------------------------------

const unsupportedOption = (module: string, method: string, option: string) => PlatformError.badArgument({ module, method, description: `unsupported option: ${option}` });
const revealWord = (word: CommandLine.Word) => (Redacted.isRedacted(word) ? Redacted.value(word) : word);
const isNotFound = (error: PlatformError.PlatformError) => error.reason._tag === 'NotFound';
const isSendableSignal = (signal: string): signal is ChildSignal['signal'] => SENDABLE_SIGNALS.has(signal);
const isExitSignal = (signal: string): signal is ChildProcess.Signal => EXIT_SIGNALS.has(signal);
const toExitSignal = (signal: string | null): ChildProcess.Signal => (signal !== null && isExitSignal(signal) ? signal : 'SIGTERM');
const stripTrailingSlashes = (path: string) => {
    const trimmed = path.replace(/\/+$/u, '');
    return trimmed === '' && path !== '' ? '/' : trimmed;
};
const joinPath = (folder: string, name: string) => {
    if (folder === '') {
        return name;
    }
    return folder.endsWith('/') ? `${folder}${name}` : `${folder}/${name}`;
};
const isUtf8 = (encoding: string | undefined) => encoding === undefined || /^utf-?8$/iu.test(encoding);
const decodeBytesPiece = (piece: HttpStreamChunk | { readonly base64?: string; readonly text?: string }) => (piece.base64 === undefined ? ENCODER.encode(piece.text ?? '') : Uint8Array.fromBase64(piece.base64));
const toFileInfo = ({ kind, mtimeMs, size, isLink }: FsStat, follow: boolean): FileSystem.File.Info => ({
    type: !follow && isLink ? 'SymbolicLink' : KINDS[kind],
    mtime: DateTime.make(mtimeMs).pipe(Option.map(DateTime.toDateUtc)),
    atime: Option.none(),
    birthtime: Option.none(),
    dev: 0n,
    ino: Option.none(),
    mode: 0,
    nlink: Option.none(),
    uid: Option.none(),
    gid: Option.none(),
    rdev: Option.none(),
    size: ByteSize.bytes(size),
    blksize: Option.none(),
    blocks: Option.none(),
});
const encodeRequestBody = (request: HttpClientRequest.HttpClientRequest): Effect.Effect<EncodedBody, HttpClientError.HttpClientError> => {
    const encodeError = (cause: unknown) => new HttpClientError.HttpClientError({ reason: new HttpClientError.EncodeError({ request, cause }) });
    return Match.value(request.body).pipe(
        Match.tag('Empty', () => Effect.succeed<EncodedBody>({})),
        Match.tag('Uint8Array', (part) => {
            if (part.text !== undefined) {
                return Effect.succeed<EncodedBody>({ body: part.text });
            }
            const bytes = part.body;
            return Effect.succeed<EncodedBody>(bytes.byteLength === 0 ? {} : { body: { base64: bytes.toBase64() } });
        }),
        Match.tag('Stream', ({ stream }) =>
            Stream.mapError(stream, encodeError).pipe(
                Stream.mkArrayBuffer,
                Effect.map((buffer): EncodedBody => (buffer.byteLength === 0 ? {} : { body: { base64: new Uint8Array(buffer).toBase64() } })),
            ),
        ),
        Match.tag('FormData', ({ formData }) => {
            const serialized = new Response(formData);
            const contentType = serialized.headers.get('content-type') ?? undefined;
            return Effect.tryPromise({ try: () => serialized.arrayBuffer(), catch: encodeError }).pipe(Effect.map((buffer): EncodedBody => ({ ...(buffer.byteLength === 0 ? {} : { body: { base64: new Uint8Array(buffer).toBase64() } }), contentType })));
        }),
        Match.orElse(() => Effect.fail(new HttpClientError.HttpClientError({ reason: new HttpClientError.EncodeError({ request, description: 'unsupported option: raw body' }) }))),
    );
};
const resolveStdin = (stdin: ChildProcess.CommandOptions['stdin']): Effect.Effect<StdinMode, PlatformError.PlatformError> => {
    const isDirect = stdin === undefined || Predicate.isString(stdin) || Predicate.isNumber(stdin) || Stream.isStream(stdin);
    const stream = (isDirect ? stdin : stdin.stream) ?? 'pipe';
    const endOnDone = isDirect ? true : (stdin.endOnDone ?? true);
    if (Stream.isStream(stream)) {
        return Effect.succeed({ _tag: 'Stream', stream, endOnDone });
    }
    if (stream === 'pipe') {
        return Effect.succeed({ _tag: 'Pipe', endOnDone });
    }
    if (stream === 'ignore') {
        return Effect.succeed({ _tag: 'Ignore' });
    }
    return unsupportedOption('ChildProcess', 'spawn', 'input inherit, overlapped, or descriptor');
};
const resolveOutput = (output: ChildProcess.CommandOptions['stdout']): Effect.Effect<Option.Option<Queue.Queue<Uint8Array, PlatformError.PlatformError | Cause.Done>>, PlatformError.PlatformError> => {
    const isDirect = output === undefined || Predicate.isString(output) || Predicate.isNumber(output) || Sink.isSink(output);
    const target = (isDirect ? output : output.stream) ?? 'pipe';
    if (target === 'pipe') {
        return Effect.asSome(Queue.unbounded<Uint8Array, PlatformError.PlatformError | Cause.Done>());
    }
    if (target === 'ignore') {
        return Effect.succeedNone;
    }
    return unsupportedOption('ChildProcess', 'spawn', 'output inherit, overlapped, descriptor, or sink');
};
const finishQueues = (exit: Deferred.Deferred<ProcessSpawnResult, PlatformError.PlatformError>, queues: OutputQueues, done: Exit.Exit<unknown, PlatformError.PlatformError>) => {
    const failed = Exit.isFailure(done);
    const failQueues = failed && !Cause.hasInterruptsOnly(done.cause);
    const closeQueue = (queue: Queue.Queue<Uint8Array, PlatformError.PlatformError | Cause.Done>) => (failQueues ? Queue.failCause(queue, done.cause) : Queue.end(queue));
    return Effect.andThen(failed ? Deferred.failCause(exit, done.cause) : Effect.void, Effect.forEach(Array.getSomes(Record.values(queues)), closeQueue, { discard: true }));
};
const buildOpenRequest = (program: string, args: readonly CommandLine.Word[], options: ChildProcess.CommandOptions) => {
    const [set, unset] = Record.partition(options.env ?? {}, (value) => (value === undefined ? Result.failVoid : Result.succeed(revealWord(value))));
    const clearEnv = options.env !== undefined && options.extendEnv !== true;
    const unsetFlags = Record.keys(unset).flatMap((name) => ['-u', name]);
    const words = [program, ...args.map(revealWord)];
    const cwd = options.cwd === undefined ? {} : { cwd: options.cwd };
    if (clearEnv) {
        return { argv: ['env', '-i', '--', ...Record.collect(set, (name, value) => `${name}=${value}`), ...words], ...cwd };
    }
    return Array.isArrayNonEmpty(unsetFlags) ? { argv: ['env', ...unsetFlags, '--', ...words], env: set, ...cwd } : { argv: words, env: set, ...cwd };
};

// --- [COMPOSITION] ---------------------------------------------------------------------

function makePlatform($: EngineInterface) {
    const stat = (path: string, options?: FsStatOptions) => call('fs.stat', path, () => $.fs.stat(path, options));
    const list = (path: string) => call('fs.list', path, () => $.fs.list(path));
    const readChunk = (path: string, range: { readonly offset?: number; readonly length?: number }) => call('fs.read', path, () => $.fs.read(path, { as: 'bytes', ...range }));
    const sendChunk = (token: Child, program: string) => (slice: Uint8Array) => call('process.send', program, () => $.process.send({ token, base64: slice.toBase64() }));
    const closeChild =
        (program: string) =>
        ({ token }: { readonly token: Child }) =>
            Effect.ignore(call('process.close', program, () => $.process.close({ token })));
    const signalChild = (token: Child, program: string, signal: ChildSignal['signal'], exit: Deferred.Deferred<ProcessSpawnResult, PlatformError.PlatformError>) =>
        call('process.signal', program, () => $.process.signal({ token, signal, to: 'group' })).pipe(Effect.catch((error) => Effect.flatMap(Deferred.isDone(exit), (done) => (done ? Effect.void : Effect.fail(error)))));
    const storeCall = <A>(method: keyof EngineInterface['store'], kvMethod: string, key: string | undefined, run: () => PromiseLike<A>) =>
        call(`store.${method}`, key ?? $.plugin.name, run).pipe(Effect.mapError((cause) => new KeyValueStore.KeyValueStoreError({ method: kvMethod, ...(key === undefined ? {} : { key }), message: cause.message, cause })));
    const keys = storeCall('keys', 'keys', undefined, () => $.store.keys());
    const removeKey = (key: string) => storeCall('delete', 'remove', key, () => $.store.delete(key));
    const walkDirectory = (folder: string, prefix: string): Effect.Effect<string[], PlatformError.PlatformError> =>
        Effect.gen(function* () {
            const entries = yield* list(folder);
            const nested = yield* Effect.forEach(entries, ({ name, kind, isLink }) => {
                const relative = prefix === '' ? name : `${prefix}/${name}`;
                return !isLink && kind === 'dir' ? Effect.map(walkDirectory(joinPath(folder, name), relative), Array.prepend(relative)) : Effect.succeed([relative]);
            });
            return nested.flat();
        });
    const writeData = Effect.fnUntraced(function* (path: string, payload: string | FsBytes, options?: Parameters<FileSystem.FileSystem['writeFile']>[2]) {
        const flag = options?.flag ?? 'w';
        if ((flag !== 'w' && flag !== 'wx') || options?.mode !== undefined) {
            return yield* unsupportedOption('FileSystem', 'writeFile', 'flag or mode');
        }
        if (flag === 'w') {
            return yield* call('fs.write', path, () => $.fs.write(path, payload));
        }
        const { isSet } = yield* call('fs.write', path, () => $.fs.write(path, payload, { ifVersion: 0 }));
        if (!isSet) {
            return yield* PlatformError.systemError({ _tag: 'AlreadyExists', module: 'FileSystem', method: 'writeFile', pathOrDescriptor: path });
        }
    });
    const removeOne = (target: string, force: boolean) => {
        const deleted = call('fs.remove', target, () => $.fs.remove(target));
        return force ? Effect.catchIf(deleted, isNotFound, () => Effect.void) : deleted;
    };
    const removeDirectory = (folder: string, force: boolean): Effect.Effect<void, PlatformError.PlatformError> =>
        Effect.gen(function* () {
            const listed = yield* list(folder).pipe(Effect.asSome, force ? Effect.catchIf(isNotFound, () => Effect.succeedNone) : Function.identity);
            if (Option.isNone(listed)) {
                return;
            }
            yield* Effect.forEach(
                listed.value,
                ({ name, kind, isLink }) => {
                    const child = joinPath(folder, name);
                    return !isLink && kind === 'dir' ? removeDirectory(child, force) : removeOne(child, force);
                },
                { discard: true },
            );
            yield* removeOne(folder, force);
        });
    const removeTree = Effect.fnUntraced(function* (rawPath: string, force: boolean) {
        const target = stripTrailingSlashes(rawPath);
        const inspected = yield* stat(target).pipe(Effect.asSome, force ? Effect.catchIf(isNotFound, () => Effect.succeedNone) : Function.identity);
        if (Option.isNone(inspected)) {
            return;
        }
        return !inspected.value.isLink && inspected.value.kind === 'dir' ? yield* removeDirectory(target, force) : yield* removeOne(target, force);
    });
    const readFileBytes = Effect.fnUntraced(function* (path: string, kind: FsStat['kind']) {
        if (kind !== 'file') {
            const { base64 } = yield* readChunk(path, {});
            return Uint8Array.fromBase64(base64);
        }
        const chunks = yield* Stream.paginate(0, (offset) =>
            Effect.map(readChunk(path, { offset, length: CHUNK_LIMIT }), ({ base64 }) => {
                const piece = Uint8Array.fromBase64(base64);
                return [[piece], piece.byteLength < CHUNK_LIMIT ? Option.none<number>() : Option.some(offset + piece.byteLength)] as const;
            }),
        ).pipe(Stream.runCollect);
        return Bytes.concat(chunks);
    });
    const readFile = (path: string) => Effect.flatMap(stat(path), ({ kind }) => readFileBytes(path, kind));
    const statFollowed = Effect.fnUntraced(function* (path: string) {
        const info = yield* stat(path);
        if (info.isLink && info.kind === 'other') {
            const resolved = yield* stat(path, { resolve: true });
            if (resolved.realPath === undefined) {
                return yield* PlatformError.systemError({ _tag: 'NotFound', module: 'FileSystem', method: 'stat', pathOrDescriptor: path });
            }
            return toFileInfo(resolved, true);
        }
        return toFileInfo(info, true);
    });
    const baseFs = FileSystem.make({
        access: (path, options) =>
            options?.readable === true || options?.writable === true
                ? unsupportedOption('FileSystem', 'access', 'readable or writable check')
                : call('fs.exists', path, () => $.fs.exists(path)).pipe(
                      Effect.filterOrFail(Predicate.isTruthy, () => PlatformError.systemError({ _tag: 'NotFound', module: 'FileSystem', method: 'access', pathOrDescriptor: path })),
                      Effect.asVoid,
                  ),
        chmod: () => unsupportedOption('FileSystem', 'chmod', 'chmod'),
        chown: () => unsupportedOption('FileSystem', 'chown', 'chown'),
        copy: () => unsupportedOption('FileSystem', 'copy', 'recursive copy'),
        copyFile: (fromPath, toPath) => call('fs.copy', fromPath, () => $.fs.copy(fromPath, toPath)),
        link: () => unsupportedOption('FileSystem', 'link', 'hard link'),
        lstat: (path) => Effect.map(stat(path), (info) => toFileInfo(info, false)),
        makeDirectory: () => unsupportedOption('FileSystem', 'makeDirectory', 'makeDirectory'),
        makeTempDirectory: () => unsupportedOption('FileSystem', 'makeTempDirectory', 'makeTempDirectory'),
        makeTempDirectoryScoped: () => unsupportedOption('FileSystem', 'makeTempDirectoryScoped', 'makeTempDirectoryScoped'),
        makeTempFile: () => unsupportedOption('FileSystem', 'makeTempFile', 'makeTempFile'),
        makeTempFileScoped: () => unsupportedOption('FileSystem', 'makeTempFileScoped', 'makeTempFileScoped'),
        open: () => unsupportedOption('FileSystem', 'open', 'file descriptor'),
        readDirectory: (path, options) => (options?.recursive === true ? walkDirectory(path, '') : Effect.map(list(path), Array.map(Struct.get('name')))),
        readDirectoryEntries: (path) => Effect.map(list(path), (entries) => entries.map(({ name, kind, isLink }) => ({ name, type: isLink ? ('SymbolicLink' as const) : KINDS[kind] }))),
        readFile,
        readLink: () => unsupportedOption('FileSystem', 'readLink', 'readLink'),
        realPath: (path) => Effect.flatMap(stat(path, { resolve: true }), ({ realPath }) => (realPath === undefined ? PlatformError.systemError({ _tag: 'NotFound', module: 'FileSystem', method: 'realPath', pathOrDescriptor: path }) : Effect.succeed(realPath))),
        remove: (path, options) => (options?.recursive === true ? removeTree(path, options.force === true) : removeOne(stripTrailingSlashes(path), options?.force === true)),
        rename: (oldPath, newPath) => call('fs.rename', oldPath, () => $.fs.rename(oldPath, newPath)),
        stat: statFollowed,
        symlink: () => unsupportedOption('FileSystem', 'symlink', 'symlink'),
        truncate: () => unsupportedOption('FileSystem', 'truncate', 'truncate'),
        utimes: () => unsupportedOption('FileSystem', 'utimes', 'utimes'),
        watch: () => Stream.fail(unsupportedOption('FileSystem', 'watch', 'watch')),
        writeFile: (path, data, options) => writeData(path, { base64: data.toBase64() }, options),
    });
    const readFileString = Effect.fnUntraced(function* (path: string, encoding?: string) {
        if (!isUtf8(encoding)) {
            return yield* baseFs.readFileString(path, encoding);
        }
        const { kind, size } = yield* stat(path);
        if (kind !== 'file' || size <= CHUNK_LIMIT) {
            return yield* call('fs.read', path, () => $.fs.read(path));
        }
        const bytes = yield* readFileBytes(path, kind);
        return new TextDecoder('utf-8').decode(bytes);
    });
    const sendBytes = (token: Child, program: string) => {
        const writeSlice = sendChunk(token, program);
        return Effect.fnUntraced(function* (bytes: Uint8Array) {
            if (bytes.byteLength === 0) {
                return;
            }
            const slices = Array.makeBy(Math.ceil(bytes.byteLength / CHUNK_LIMIT), (index) => bytes.subarray(index * CHUNK_LIMIT, (index + 1) * CHUNK_LIMIT));
            yield* Effect.forEach(slices, writeSlice, { discard: true });
        });
    };
    const httpClient = HttpClient.make(
        Effect.fnUntraced(function* (request, url, signal) {
            const transportError = (cause: unknown) => new HttpClientError.HttpClientError({ reason: new HttpClientError.TransportError({ request, cause }) });
            const { body, contentType } = yield* encodeRequestBody(request);
            const stripped = Headers.remove(request.headers, 'content-length');
            const headers = { ...(contentType === undefined ? stripped : Headers.set(stripped, 'content-type', contentType)) };
            const feed = yield* Effect.acquireRelease(
                Effect.try({
                    try: () => {
                        const opened = $.http.stream(url.href, { method: request.method, headers, ...(body === undefined ? {} : { body }) }, { as: 'bytes', signal });
                        opened.result.catch(Function.constVoid);
                        return opened;
                    },
                    catch: transportError,
                }),
                (opened) => Effect.tryPromise({ try: () => opened[Symbol.asyncDispose](), catch: transportError }).pipe(Effect.ignore),
            );
            const pieces = yield* Effect.tryPromise({ try: () => globalThis.Array.fromAsync(feed, decodeBytesPiece), catch: transportError });
            const { status, headers: responseHeaders } = yield* Effect.tryPromise({ try: () => feed.result, catch: transportError });
            const bodyBytes = Array.isReadonlyArrayEmpty(pieces) ? new Uint8Array(0) : Bytes.concat(pieces);
            const payload = NULL_BODY_STATUSES.has(status) ? null : bodyBytes;
            const response = yield* Effect.try({ try: () => new Response(payload, { status, headers: responseHeaders }), catch: transportError });
            return HttpClientResponse.fromWeb(request, response);
        }, Effect.scoped),
    );
    const spawner = ChildProcessSpawner.make(
        Effect.fnUntraced(function* (command: ChildProcess.Command) {
            const { command: program, args, options } = ChildProcess.isStandardCommand(command) ? command : yield* unsupportedOption('ChildProcess', 'spawn', 'pipeline');
            if ((options.shell ?? false) !== false) {
                return yield* unsupportedOption('ChildProcess', 'spawn', 'shell');
            }
            if (options.additionalFds !== undefined) {
                return yield* unsupportedOption('ChildProcess', 'spawn', 'descriptors past stderr');
            }
            const [stdinMode, stdout, stderr] = yield* Effect.all([resolveStdin(options.stdin), resolveOutput(options.stdout), resolveOutput(options.stderr)]);
            const queues: OutputQueues = { stdout, stderr };
            const openRequest = buildOpenRequest(program, args, options);
            const opened = yield* Effect.acquireRelease(
                call('process.open', program, () => $.process.open(openRequest)),
                closeChild(program),
            );
            const { token } = opened;
            const send = sendBytes(token, program);
            const endInput = call('process.end', program, () => $.process.end({ token }));
            const readNext = call('process.read', program, () => $.process.read({ token, as: 'bytes' }));
            const exit = yield* Deferred.make<ProcessSpawnResult, PlatformError.PlatformError>();
            if (stdinMode._tag === 'Ignore') {
                yield* Effect.ignore(endInput);
            }
            const readPiece = Effect.fnUntraced(function* () {
                const piece = yield* readNext;
                if ('exit' in piece) {
                    yield* Deferred.succeed(exit, piece.exit);
                    return true;
                }
                const target = queues[piece.stream];
                if (Option.isSome(target)) {
                    yield* Queue.offer(target.value, decodeBytesPiece(piece));
                }
                return false;
            });
            yield* readPiece().pipe(
                Effect.repeat({ until: (ended) => ended }),
                Effect.onExit((done) => finishQueues(exit, queues, done)),
                Effect.forkScoped({ startImmediately: true }),
            );
            if (stdinMode._tag === 'Stream') {
                yield* Stream.runForEach(stdinMode.stream, send).pipe(
                    Effect.ensuring(stdinMode.endOnDone ? Effect.ignore(endInput) : Effect.void),
                    Effect.catchCause((cause) => (Cause.hasInterruptsOnly(cause) ? Effect.void : Deferred.failCause(exit, cause))),
                    Effect.forkScoped({ startImmediately: true }),
                );
            }
            const streams = Record.map(queues, Option.match({ onNone: () => Stream.empty, onSome: Stream.fromQueue }));
            const exitCode = Effect.flatMap(Deferred.await(exit), (ended) =>
                ended.code === null ? PlatformError.systemError({ _tag: 'Unknown', module: 'ChildProcess', method: 'exitCode', pathOrDescriptor: program, description: `ended by ${ended.signal}`, cause: ended }) : Effect.succeed(ChildProcessSpawner.ExitCode(ended.code)),
            );
            const exitStatus = Effect.map(Deferred.await(exit), ({ code, signal }): ChildProcessSpawner.ExitStatus => (code === null ? { _tag: 'Signaled', signal: toExitSignal(signal) } : { _tag: 'Exited', code: ChildProcessSpawner.ExitCode(code) }));
            const awaitExit = Deferred.await(exit).pipe(Effect.ignore);
            const kill = Effect.fnUntraced(function* (killOptions?: ChildProcess.KillOptions) {
                const requested = killOptions?.killSignal ?? 'SIGTERM';
                if (!isSendableSignal(requested)) {
                    return yield* unsupportedOption('ChildProcess', 'kill', `signal ${requested}`);
                }
                if (yield* Deferred.isDone(exit)) {
                    return;
                }
                yield* signalChild(token, program, requested, exit);
                if (killOptions?.forceKillAfter === undefined) {
                    yield* awaitExit;
                    return;
                }
                const settled = yield* Effect.timeoutOption(awaitExit, killOptions.forceKillAfter);
                if (Option.isNone(settled)) {
                    yield* signalChild(token, program, 'SIGKILL', exit);
                    yield* awaitExit;
                }
            });
            const pipeSink = stdinMode._tag === 'Pipe' && stdinMode.endOnDone ? Sink.ensuring(Sink.forEach(send), Effect.ignore(endInput)) : Sink.forEach(send);
            const stdinSink = stdinMode._tag === 'Pipe' ? pipeSink : Sink.drain;
            return ChildProcessSpawner.makeHandle({
                pid: ChildProcessSpawner.ProcessId(opened.pid ?? 0),
                exitCode,
                exitStatus,
                isRunning: Effect.map(Deferred.isDone(exit), Boolean.not),
                kill,
                stdin: stdinSink,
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

// --- [EXPORTS] -------------------------------------------------------------------------

export { makePlatform };
