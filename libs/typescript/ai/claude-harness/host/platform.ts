import { Signal } from '@rasm/process/posix/signal';
import type { ChildSignal, EngineInterface, FsBytes, FsReadBytesOptions, FsStat, FsStatOptions, HttpInit, HttpStreamChunk, PluginOptions, ProcessSpawnResult } from 'claude-code';
import { Array, Boolean, ByteSize, Cause, Clock, ConfigProvider, DateTime, Deferred, Duration, Effect, Exit, type Fiber, FileSystem, Function, Layer, Logger, Match, Number, Option, Path, PlatformError, Predicate, Queue, Record, Redacted, Result, Scheduler, Sink, Stream, Struct, UndefinedOr } from 'effect';
import { SecureRandom } from 'effect/crypto';
import { Cookies, Headers, HttpClient, HttpClientError, HttpServerResponse } from 'effect/http';
import { KeyValueStore } from 'effect/persistence';
import { ChildProcess, ChildProcessSpawner, type CommandLine } from 'effect/process';
import { FormDataEncoder, isFormData } from 'form-data-encoder';
import { HostCall } from '#/host/call';
import { Mod } from '#/plugin/mod';

// --- [VALUES] --------------------------------------------------------------------------

const CHUNK_LIMIT = ByteSize.toNumberUnsafe(Mod.limits.transfer);
const EMPTY_FILE_INFO = { ...Struct.Record(['atime', 'birthtime', 'ino', 'nlink', 'uid', 'gid', 'rdev', 'blksize', 'blocks'], Option.none()), dev: 0n, mode: 0 };
const ENCODER = new TextEncoder();
const KINDS = { file: 'File', dir: 'Directory', other: 'Unknown' } as const satisfies Record<FsStat['kind'], FileSystem.File.Type>;
const NULL_BODY_STATUSES: ReadonlySet<number> = new Set([204, 205, 304]);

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
const revealWord = Match.type<CommandLine.Word>().pipe(Match.when(Redacted.isRedacted, Redacted.value<string>), Match.orElse(Function.identity<string>));
const joinPath = (folder: string, name: string) => (folder === '' || folder.endsWith('/') ? `${folder}${name}` : `${folder}/${name}`);
const decodeBytesPiece = (piece: Partial<HttpStreamChunk>) => UndefinedOr.match(piece.base64, { onUndefined: () => ENCODER.encode(piece.text), onDefined: Uint8Array.fromBase64 });
const encodeBytes = (bytes: Uint8Array): EncodedBody => (bytes.byteLength === 0 ? {} : { body: { base64: bytes.toBase64() } });
const notFound = (method: string, pathOrDescriptor: string) => PlatformError.systemError({ _tag: 'NotFound', module: 'FileSystem', method, pathOrDescriptor });
const tolerate = (effect: Effect.Effect<void, PlatformError.PlatformError>, force: boolean) => (force ? Effect.catchReason(effect, 'PlatformError', 'NotFound', () => Effect.void) : effect);
const toFileInfo = ({ kind, mtimeMs, size }: FsStat, link: boolean): FileSystem.File.Info => ({ ...EMPTY_FILE_INFO, type: link ? 'SymbolicLink' : KINDS[kind], mtime: Option.map(DateTime.make(mtimeMs), DateTime.toDateUtc), size: ByteSize.bytes(size) });
const resolveOutput = (output: ChildProcess.CommandOptions['stdout']): Effect.Effect<Option.Option<Queue.Queue<Uint8Array, PlatformError.PlatformError | Cause.Done>>, PlatformError.PlatformError> =>
    Match.value(output).pipe(
        Match.whenOr(undefined, 'pipe', () => Effect.asSome(Queue.unbounded<Uint8Array, PlatformError.PlatformError | Cause.Done>())),
        Match.when('ignore', () => Effect.succeedNone),
        Match.whenOr('inherit', 'overlapped', Match.number, Sink.isSink, () => unsupportedOption('ChildProcess', 'spawn', 'output inherit, overlapped, descriptor, or sink')),
        Match.orElse((config) => resolveOutput(config.stream)),
    );

// --- [COMPOSITION] ---------------------------------------------------------------------

function makePlatform($: EngineInterface, pluginOptions?: PluginOptions) {
    const stat = (path: string, options?: FsStatOptions) => HostCall.platform('fs.stat', path, () => $.fs.stat(path, options));
    const list = (path: string) => HostCall.platform('fs.list', path, () => $.fs.list(path));
    const readChunk = (path: string, range: Omit<FsReadBytesOptions, 'as'>) => HostCall.platform('fs.read', path, () => $.fs.read(path, { as: 'bytes', ...range })).pipe(Effect.map(decodeBytesPiece));
    const storeCall = <A>({ method, operation = method, key, run }: { readonly method: keyof EngineInterface['store']; readonly operation?: string; readonly key?: string; readonly run: () => PromiseLike<A> }) =>
        HostCall.platform(`store.${method}`, key ?? $.plugin.name, run).pipe(Effect.mapError((cause) => new KeyValueStore.KeyValueStoreError({ method: operation, ...UndefinedOr.map(key, (storeKey) => ({ key: storeKey })), message: cause.message, cause })));
    const keys = storeCall({ method: 'keys', run: () => $.store.keys() });
    const removeKey = (key: string) => storeCall({ method: 'delete', operation: 'remove', key, run: () => $.store.delete(key) });
    const walkDirectory = (folder: string, prefix: string): Effect.Effect<string[], PlatformError.PlatformError> =>
        Effect.flatMap(list(folder), (entries) =>
            Effect.forEach(entries, ({ name, kind, isLink }) => {
                const relative = joinPath(prefix, name);
                return !isLink && kind === 'dir' ? Effect.map(walkDirectory(joinPath(folder, name), relative), Array.prepend(relative)) : Effect.succeed([relative]);
            }).pipe(Effect.map(Array.flatten)),
        );
    const writeData = (path: string, payload: string | FsBytes, options?: Parameters<FileSystem.FileSystem['writeFile']>[2]) =>
        Match.value({ flag: options?.flag ?? 'w', mode: options?.mode }).pipe(
            Match.when({ flag: 'w', mode: undefined }, () => HostCall.platform('fs.write', path, () => $.fs.write(path, payload))),
            Match.when({ flag: 'wx', mode: undefined }, () =>
                HostCall.platform('fs.write', path, () => $.fs.write(path, payload, { ifVersion: 0 })).pipe(Effect.filterOrFail(Struct.get('isSet'), () => PlatformError.systemError({ _tag: 'AlreadyExists', module: 'FileSystem', method: 'writeFile', pathOrDescriptor: path }))),
            ),
            Match.orElse(() => unsupportedOption('FileSystem', 'writeFile', 'flag or mode')),
        );
    const removeOne = (target: string, force: boolean) =>
        tolerate(
            HostCall.platform('fs.remove', target, () => $.fs.remove(target)),
            force,
        );
    const removeTree = (target: string, { isLink, kind }: Pick<FsStat, 'isLink' | 'kind'>, force: boolean): Effect.Effect<void, PlatformError.PlatformError> =>
        !isLink && kind === 'dir' ? tolerate(list(target).pipe(Effect.flatMap(Effect.forEach((entry) => removeTree(joinPath(target, entry.name), entry, force), { discard: true })), Effect.andThen(removeOne(target, force))), force) : removeOne(target, force);
    const readFileBytes = (path: string) => Stream.paginate(0, (offset) => Effect.map(readChunk(path, { offset, length: CHUNK_LIMIT }), (piece) => [[piece], Option.liftPredicate(piece.byteLength, Number.isGreaterThanOrEqualTo(CHUNK_LIMIT)).pipe(Option.map(Number.sum(offset)))] as const)).pipe(Stream.mkUint8Array);
    const baseFs = FileSystem.make({
        ...Record.map(Struct.Record(['chmod', 'chown', 'link', 'makeDirectory', 'makeTempDirectory', 'makeTempDirectoryScoped', 'makeTempFile', 'makeTempFileScoped', 'readLink', 'symlink', 'truncate', 'utimes'], 'FileSystem'), (module, method) => () => unsupportedOption(module, method, method)),
        access: (path, options) =>
            (options?.readable === true || options?.writable === true ? unsupportedOption('FileSystem', 'access', 'readable or writable check') : HostCall.platform('fs.exists', path, () => $.fs.exists(path)).pipe(Effect.filterOrFail(Predicate.isTruthy, () => notFound('access', path)))).pipe(Effect.asVoid),
        copy: () => unsupportedOption('FileSystem', 'copy', 'recursive copy'),
        copyFile: (fromPath, toPath) => HostCall.platform('fs.copy', fromPath, () => $.fs.copy(fromPath, toPath)),
        lstat: (path) => Effect.map(stat(path), (info) => toFileInfo(info, info.isLink)),
        open: () => unsupportedOption('FileSystem', 'open', 'file descriptor'),
        readDirectory: (path, options) => (options?.recursive === true ? walkDirectory(path, '') : Effect.map(list(path), Array.map(Struct.get('name')))),
        readDirectoryEntries: (path) => Effect.map(list(path), (entries) => entries.map(({ name, kind, isLink }) => ({ name, type: isLink ? 'SymbolicLink' : KINDS[kind] }))),
        readFile: (path) => Effect.flatMap(stat(path), ({ kind }) => (kind === 'file' ? readFileBytes(path) : readChunk(path, {}))),
        realPath: (path) => Effect.flatMap(stat(path, { resolve: true }), ({ realPath }) => UndefinedOr.match(realPath, { onUndefined: () => notFound('realPath', path), onDefined: Effect.succeed })),
        remove: (path, options) => {
            const target = path.replace(/(?<!\/)\/+$/v, '') || path.slice(0, 1);
            const force = options?.force === true;
            return options?.recursive === true ? tolerate(stat(target).pipe(Effect.flatMap((info) => removeTree(target, info, force))), force) : removeOne(target, force);
        },
        rename: (oldPath, newPath) => HostCall.platform('fs.rename', oldPath, () => $.fs.rename(oldPath, newPath)),
        stat: (path) =>
            Effect.filterOrElse(
                stat(path),
                (info) => !info.isLink || info.kind !== 'other',
                () => Effect.filterOrFail(stat(path, { resolve: true }), Function.flow(Struct.get('realPath'), Predicate.isNotUndefined), () => notFound('stat', path)),
            ).pipe(Effect.map((info) => toFileInfo(info, false))),
        watch: () => Stream.fail(unsupportedOption('FileSystem', 'watch', 'watch')),
        writeFile: (path, data, options) => writeData(path, { base64: data.toBase64() }, options),
    });
    const httpClient = HttpClient.make(
        Effect.fnUntraced(function* (request, url, signal) {
            const transportError = (cause: unknown) => new HttpClientError.HttpClientError({ reason: new HttpClientError.TransportError({ request, cause }) });
            const encodeError = (cause: unknown) => new HttpClientError.HttpClientError({ reason: new HttpClientError.EncodeError({ request, cause }) });
            const stripped = Headers.remove(request.headers, 'content-length');
            const encoded = yield* Match.valueTags(request.body, {
                Empty: () => Effect.succeed<EncodedBody>({}),
                Raw: () => Effect.fail(new HttpClientError.HttpClientError({ reason: new HttpClientError.EncodeError({ request, description: 'unsupported option: raw body' }) })),
                Uint8Array: (part) => Effect.succeed<EncodedBody>(UndefinedOr.match(part.text, { onUndefined: () => encodeBytes(part.body), onDefined: (body) => ({ body }) })),
                Stream: ({ stream }) => Stream.mapError(stream, encodeError).pipe(Stream.mkUint8Array, Effect.map(encodeBytes)),
                FormData: ({ formData }) =>
                    isFormData(formData)
                        ? Effect.try({ try: () => new FormDataEncoder(formData), catch: encodeError }).pipe(
                              Effect.flatMap((encoder) =>
                                  Stream.fromAsyncIterable(encoder.encode(), encodeError).pipe(
                                      Stream.mkUint8Array,
                                      Effect.map((bytes): EncodedBody => ({ ...encodeBytes(bytes), headers: { ...Headers.set(stripped, 'content-type', encoder.contentType) } })),
                                  ),
                              ),
                          )
                        : Effect.fail(encodeError(formData)),
            });
            const feed = yield* Effect.acquireDisposable(
                Effect.try({
                    try: () => {
                        const opened = $.http.stream(url.href, { method: request.method, headers: { ...stripped }, ...encoded }, { as: 'bytes', signal });
                        opened.result.catch(Function.constVoid);
                        return opened;
                    },
                    catch: transportError,
                }),
            );
            const pieces = yield* Effect.tryPromise({ try: () => globalThis.Array.fromAsync(feed, decodeBytesPiece), catch: transportError });
            const { status, headers } = yield* Effect.tryPromise({ try: () => feed.result, catch: transportError });
            const options = { status, headers, cookies: Cookies.fromSetCookie(headers['set-cookie'] ?? []) };
            return HttpServerResponse.toClientResponse(NULL_BODY_STATUSES.has(status) ? HttpServerResponse.empty(options) : HttpServerResponse.stream(Stream.fromIterable(pieces), options), { request });
        }, Effect.scoped),
    );
    const spawner = ChildProcessSpawner.make(
        Effect.fnUntraced(function* (spawned: ChildProcess.Command) {
            const { command, args, options } = yield* spawned.pipe(
                Result.liftPredicate(ChildProcess.isStandardCommand, () => unsupportedOption('ChildProcess', 'spawn', 'pipeline')),
                Result.filterOrFail(
                    ({ options: given }) => (given.shell ?? false) === false && given.additionalFds === undefined,
                    ({ options: given }) => unsupportedOption('ChildProcess', 'spawn', given.additionalFds === undefined ? 'shell' : 'descriptors past stderr'),
                ),
                Effect.fromResult,
            );
            const config = Match.value(options.stdin).pipe(
                Match.when(Predicate.hasProperty('stream'), (stdin) => stdin),
                Match.orElse((stream) => ({ stream, endOnDone: true })),
            );
            const { input, ...queues } = yield* Effect.all({
                input: Match.value(config.stream ?? 'pipe').pipe(
                    Match.whenOr('inherit', 'overlapped', Match.number, () => unsupportedOption('ChildProcess', 'spawn', 'input inherit, overlapped, or descriptor')),
                    Match.orElse((accepted) => Effect.succeed(accepted)),
                ),
                stdout: resolveOutput(options.stdout),
                stderr: resolveOutput(options.stderr),
            });
            const [set, unset] = Record.partition(options.env ?? {}, (value) => UndefinedOr.match(value, { onUndefined: () => Result.failVoid, onDefined: (word) => Result.succeed(revealWord(word)) }));
            const words = [command, ...args.map(revealWord)];
            const { token, pid } = yield* Effect.acquireRelease(
                HostCall.platform('process.open', command, () =>
                    $.process.open({
                        ...(options.env !== undefined && options.extendEnv !== true
                            ? { argv: ['env', '-i', '--', ...Record.collect(set, (name, value) => `${name}=${value}`), ...words] }
                            : { argv: Array.match(Record.keys(unset), { onEmpty: () => words, onNonEmpty: (names) => ['env', ...names.flatMap((name) => ['-u', name]), '--', ...words] }), env: set }),
                        ...UndefinedOr.map(options.cwd, (cwd) => ({ cwd })),
                    }),
                ),
                (opened) => Effect.ignore(HostCall.platform('process.close', command, () => $.process.close({ token: opened.token }))),
            );
            const send = (bytes: Uint8Array) =>
                bytes.byteLength > 0
                    ? Effect.forEach(
                          Array.makeBy(Math.ceil(bytes.byteLength / CHUNK_LIMIT), (index) => bytes.subarray(index * CHUNK_LIMIT, (index + 1) * CHUNK_LIMIT)),
                          (slice) => HostCall.platform('process.send', command, () => $.process.send({ token, base64: slice.toBase64() })),
                          { discard: true },
                      )
                    : Effect.void;
            const endInput = Effect.ignore(HostCall.platform('process.end', command, () => $.process.end({ token })));
            const endOnDone = (config.endOnDone ?? true) ? endInput : Effect.void;
            const exit = yield* Deferred.make<ProcessSpawnResult, PlatformError.PlatformError>();
            const running = exit.pipe(Deferred.isDone, Effect.map(Boolean.not));
            const signalChild = (signal: ChildSignal['signal']) => HostCall.platform('process.signal', command, () => $.process.signal({ token, signal, to: 'group' })).pipe(Effect.catch((error) => Effect.when(error, running)));
            yield* HostCall.platform('process.read', command, () => $.process.read({ token, as: 'bytes' })).pipe(
                Effect.flatMap((piece) =>
                    Match.value(piece).pipe(
                        Match.when({ exit: Match.defined }, (ended) => exit.pipe(Deferred.succeed(ended.exit), Effect.as(true))),
                        Match.orElse((chunk) => Option.match(queues[chunk.stream], { onNone: () => Effect.succeed(false), onSome: (queue) => Queue.offer(queue, decodeBytesPiece(chunk)).pipe(Effect.as(false)) })),
                    ),
                ),
                Effect.repeat({ until: Function.identity<boolean> }),
                Effect.onError((cause) => Deferred.failCause(exit, cause)),
                Effect.onExit((done) => Effect.forEach(Array.getSomes(Record.values(queues)), (queue) => Exit.getCause(done).pipe(Option.filter(Predicate.not(Cause.hasInterruptsOnly)), Option.match({ onNone: () => Queue.end(queue), onSome: (cause) => Queue.failCause(queue, cause) })), { discard: true })),
                Effect.forkScoped({ startImmediately: true }),
            );
            const streams = Record.map(queues, Option.match({ onNone: () => Stream.empty, onSome: Stream.fromQueue }));
            const ended = Deferred.await(exit);
            const awaitExit = Effect.ignore(ended);
            return ChildProcessSpawner.makeHandle({
                pid: ChildProcessSpawner.ProcessId(pid ?? 0),
                exitCode: Effect.flatMap(ended, (result) =>
                    Effect.fromOption(Option.fromNullOr(result.code), () => PlatformError.systemError({ _tag: 'Unknown', module: 'ChildProcess', method: 'exitCode', pathOrDescriptor: command, description: `ended by ${result.signal}`, cause: result })).pipe(Effect.map(ChildProcessSpawner.ExitCode)),
                ),
                exitStatus: Effect.map(ended, ({ code, signal }): ChildProcessSpawner.ExitStatus =>
                    Option.match(Option.fromNullOr(code), { onNone: () => ({ _tag: 'Signaled', signal: Option.fromNullOr(signal).pipe(Option.flatMap(Signal.parse), Option.getOrElse(Function.constant('SIGTERM' as const))) }), onSome: (status) => ({ _tag: 'Exited', code: ChildProcessSpawner.ExitCode(status) }) }),
                ),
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
    return Layer.mergeAll(
        Effect.succeed(httpClient).pipe(HttpClient.layerMergedContext),
        Layer.succeed(FileSystem.FileSystem)(
            FileSystem.FileSystem.of({
                ...baseFs,
                readFileString: (path, encoding) =>
                    UndefinedOr.match(encoding, {
                        onUndefined: () => Effect.flatMap(stat(path), ({ kind, size }) => (kind !== 'file' || size <= CHUNK_LIMIT ? HostCall.platform('fs.read', path, () => $.fs.read(path)) : Effect.map(readFileBytes(path), (bytes) => new TextDecoder().decode(bytes)))),
                        onDefined: (label) => baseFs.readFileString(path, label),
                    }),
                writeFileString: (path, data, options) => writeData(path, data, options),
            }),
        ),
        Layer.succeed(ChildProcessSpawner.ChildProcessSpawner)(spawner),
        Layer.succeed(KeyValueStore.KeyValueStore)(
            KeyValueStore.makeStringOnly({
                get: (key) => storeCall({ method: 'get', key, run: () => $.store.get(key) }).pipe(Effect.filterOrElse(Predicate.isString, () => Effect.undefined)),
                set: (key, value) => storeCall({ method: 'set', key, run: () => $.store.set(key, value) }),
                remove: removeKey,
                clear: Effect.flatMap(keys, Effect.forEach(removeKey, { discard: true })),
                size: Effect.map(keys, Array.length),
                keys,
            }),
        ),
        HostCall.platform('process.hookEnv', $.plugin.name, () => $.process.hookEnv()).pipe(
            Effect.map(ConfigProvider.fromEnvRecord),
            Effect.catch((error) => Effect.logDebug('process.hookEnv unavailable', Cause.fail(error)).pipe(Effect.as(ConfigProvider.fromEnvRecord({})))),
            Effect.cached,
            Effect.map((getHookEnv) => ConfigProvider.make((path) => Effect.flatMap(getHookEnv, (provider) => provider.load(path))).pipe(ConfigProvider.orElse(ConfigProvider.fromUnknown(pluginOptions)))),
            ConfigProvider.layer,
        ),
        Path.layer,
        SecureRandom.layerWebCrypto,
        Layer.succeed(Scheduler.Scheduler)(new TimeSlicedScheduler()),
        Logger.layer([Logger.map(Logger.formatSimple, (line) => $.ui.log(line, { to: 'debug' }))]),
    );
}

// --- [EXPORTS] -------------------------------------------------------------------------

export { makePlatform };
