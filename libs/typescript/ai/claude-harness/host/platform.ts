import { Signal } from '@rasm/process/posix/signal';
import type { ChildSignal, EngineInterface, FsBytes, FsReadBytesOptions, FsStat, FsStatOptions, HttpInit, HttpStreamChunk, PluginOptions, ProcessSpawnChunk, ProcessSpawnResult } from 'claude-code';
import { Array, Boolean, Bytes, ByteSize, Cause, Clock, ConfigProvider, DateTime, Deferred, Duration, Effect, Exit, type Fiber, FileSystem, Function, Layer, Logger, Match, Number, Option, Path, PlatformError, Predicate, Queue, Record, Redacted, Result, Scheduler, Sink, Stream, Struct, UndefinedOr } from 'effect';
import { SecureRandom } from 'effect/crypto';
import { Headers, HttpClient, HttpClientError, HttpClientResponse } from 'effect/http';
import { KeyValueStore } from 'effect/persistence';
import { ChildProcess, ChildProcessSpawner, type CommandLine } from 'effect/process';
import { HostCall } from '#/host/call';
import { Mod } from '#/plugin/mod';

// --- [TYPES] ---------------------------------------------------------------------------

type EncodedBody = Pick<HttpInit, 'body' | 'headers'>;

// --- [CONSTANTS] -----------------------------------------------------------------------

const CHUNK_LIMIT = ByteSize.toNumberUnsafe(Mod.limits.transfer);
const ENCODER = new TextEncoder();
const KINDS = { file: 'File', dir: 'Directory', other: 'Unknown' } as const satisfies Record<FsStat['kind'], FileSystem.File.Type>;
const NULL_BODY_STATUSES: ReadonlySet<number> = new Set([204, 205, 304]);
const EMPTY_FILE_INFO = { ...Struct.Record(['atime', 'birthtime', 'ino', 'nlink', 'uid', 'gid', 'rdev', 'blksize', 'blocks'], Option.none()), dev: 0n, mode: 0 };

// --- [SERVICES] ------------------------------------------------------------------------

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
const unsupportedFs = (name: string) => () => unsupportedOption('FileSystem', name, name);
const revealWord = (word: CommandLine.Word) => (Redacted.isRedacted(word) ? Redacted.value(word) : word);
const joinPath = (folder: string, name: string) => (folder === '' ? name : `${folder.replace(/\/$/u, '')}/${name}`);
const decodeBytesPiece = (piece: HttpStreamChunk | Partial<FsBytes & ProcessSpawnChunk>) => UndefinedOr.match(piece.base64, { onUndefined: () => ENCODER.encode(piece.text ?? ''), onDefined: Uint8Array.fromBase64 });
const encodeBytes = (bytes: Uint8Array): EncodedBody => (bytes.byteLength === 0 ? {} : { body: { base64: bytes.toBase64() } });
const notFound = (method: string, pathOrDescriptor: string) => PlatformError.systemError({ _tag: 'NotFound', module: 'FileSystem', method, pathOrDescriptor });
const tolerate = (effect: Effect.Effect<void, PlatformError.PlatformError>, force: boolean) => Boolean.match(force, { onFalse: () => effect, onTrue: () => Effect.catchReason(effect, 'PlatformError', 'NotFound', () => Effect.void) });
const toFileInfo = ({ kind, mtimeMs, size, isLink }: FsStat, follow: boolean): FileSystem.File.Info => ({ ...EMPTY_FILE_INFO, type: !follow && isLink ? 'SymbolicLink' : KINDS[kind], mtime: DateTime.make(mtimeMs).pipe(Option.map(DateTime.toDateUtc)), size: ByteSize.bytes(size) });
const resolveOutput = (output: ChildProcess.CommandOptions['stdout']): Effect.Effect<Option.Option<Queue.Queue<Uint8Array, PlatformError.PlatformError | Cause.Done>>, PlatformError.PlatformError> => {
    const isDirect = output === undefined || Predicate.isString(output) || Predicate.isNumber(output) || Sink.isSink(output);
    return Match.value((isDirect ? output : output.stream) ?? 'pipe').pipe(
        Match.when('pipe', () => Effect.asSome(Queue.unbounded<Uint8Array, PlatformError.PlatformError | Cause.Done>())),
        Match.when('ignore', () => Effect.succeedNone),
        Match.orElse(() => unsupportedOption('ChildProcess', 'spawn', 'output inherit, overlapped, descriptor, or sink')),
    );
};

// --- [COMPOSITION] ---------------------------------------------------------------------

function makePlatform($: EngineInterface, pluginOptions?: PluginOptions) {
    const stat = (path: string, options?: FsStatOptions) => HostCall.platform('fs.stat', path, () => $.fs.stat(path, options));
    const list = (path: string) => HostCall.platform('fs.list', path, () => $.fs.list(path));
    const readChunk = (path: string, range: Omit<FsReadBytesOptions, 'as'>) => HostCall.platform('fs.read', path, () => $.fs.read(path, { as: 'bytes', ...range })).pipe(Effect.map(decodeBytesPiece));
    const storeCall = <A>({ method, operation = method, key, run }: { readonly method: keyof EngineInterface['store']; readonly operation?: string; readonly key?: string; readonly run: () => PromiseLike<A> }) =>
        HostCall.platform(`store.${method}`, key ?? $.plugin.name, run).pipe(Effect.mapError((cause) => new KeyValueStore.KeyValueStoreError({ method: operation, ...UndefinedOr.map(key, (present) => ({ key: present })), message: cause.message, cause })));
    const keys = storeCall({ method: 'keys', run: () => $.store.keys() });
    const removeKey = (key: string) => storeCall({ method: 'delete', operation: 'remove', key, run: () => $.store.delete(key) });
    const walkDirectory = (folder: string, prefix: string): Effect.Effect<string[], PlatformError.PlatformError> =>
        Effect.flatMap(list(folder), (entries) =>
            Effect.forEach(entries, ({ name, kind, isLink }) => {
                const relative = prefix === '' ? name : `${prefix}/${name}`;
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
    const readFileBytes = (path: string) => Stream.paginate(0, (offset) => Effect.map(readChunk(path, { offset, length: CHUNK_LIMIT }), (piece) => [[piece], Option.liftPredicate(offset + piece.byteLength, Number.isGreaterThanOrEqualTo(offset + CHUNK_LIMIT))] as const)).pipe(Stream.mkUint8Array);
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
                : HostCall.platform('fs.exists', path, () => $.fs.exists(path)).pipe(
                      Effect.filterOrFail(Predicate.isTruthy, () => notFound('access', path)),
                      Effect.asVoid,
                  ),
        copy: () => unsupportedOption('FileSystem', 'copy', 'recursive copy'),
        copyFile: (fromPath, toPath) => HostCall.platform('fs.copy', fromPath, () => $.fs.copy(fromPath, toPath)),
        lstat: (path) => Effect.map(stat(path), (info) => toFileInfo(info, false)),
        open: () => unsupportedOption('FileSystem', 'open', 'file descriptor'),
        readDirectory: (path, options) => Boolean.match(options?.recursive === true, { onFalse: () => Effect.map(list(path), Array.map(Struct.get('name'))), onTrue: () => walkDirectory(path, '') }),
        readDirectoryEntries: (path) => Effect.map(list(path), (entries) => entries.map(({ name, kind, isLink }) => ({ name, type: isLink ? ('SymbolicLink' as const) : KINDS[kind] }))),
        readFile: (path) => Effect.flatMap(stat(path), ({ kind }) => (kind === 'file' ? readFileBytes(path) : readChunk(path, {}))),
        realPath: (path) => Effect.flatMap(stat(path, { resolve: true }), ({ realPath }) => UndefinedOr.match(realPath, { onUndefined: () => notFound('realPath', path), onDefined: Effect.succeed })),
        remove: (path, options) => {
            const target = path.replace(/(?<=.)\/+$/su, '');
            const force = options?.force === true;
            return Boolean.match(options?.recursive === true, { onFalse: () => removeOne(target, force), onTrue: () => tolerate(stat(target).pipe(Effect.flatMap((info) => removeTree(target, info, force))), force) });
        },
        rename: (oldPath, newPath) => HostCall.platform('fs.rename', oldPath, () => $.fs.rename(oldPath, newPath)),
        stat: (path) =>
            Effect.filterOrElse(
                stat(path),
                (info) => !info.isLink || info.kind !== 'other',
                () =>
                    Effect.filterOrFail(
                        stat(path, { resolve: true }),
                        (resolved) => resolved.realPath !== undefined,
                        () => notFound('stat', path),
                    ),
            ).pipe(Effect.map((info) => toFileInfo(info, true))),
        watch: () => Stream.fail(unsupportedOption('FileSystem', 'watch', 'watch')),
        writeFile: (path, data, options) => writeData(path, { base64: data.toBase64() }, options),
    });
    const httpClient = HttpClient.make(
        Effect.fnUntraced(function* (request, url, signal) {
            const transportError = (cause: unknown) => new HttpClientError.HttpClientError({ reason: new HttpClientError.TransportError({ request, cause }) });
            const encodeError = (cause: unknown) => new HttpClientError.HttpClientError({ reason: new HttpClientError.EncodeError({ request, cause }) });
            const stripped = Headers.remove(request.headers, 'content-length');
            const encoded = yield* Match.value(request.body).pipe(
                Match.tag('Empty', () => Effect.succeed<EncodedBody>({})),
                Match.tag('Uint8Array', (part) => Effect.succeed<EncodedBody>(UndefinedOr.match(part.text, { onUndefined: () => encodeBytes(part.body), onDefined: (body) => ({ body }) }))),
                Match.tag('Stream', ({ stream }) => Stream.mapError(stream, encodeError).pipe(Stream.mkUint8Array, Effect.map(encodeBytes))),
                Match.tag('FormData', ({ formData }) => {
                    const serialized = new Response(formData);
                    return Effect.tryPromise({ try: () => serialized.bytes(), catch: encodeError }).pipe(Effect.map((bytes): EncodedBody => ({ ...encodeBytes(bytes), headers: { ...Headers.setAll(stripped, serialized.headers) } })));
                }),
                Match.orElse(() => Effect.fail(new HttpClientError.HttpClientError({ reason: new HttpClientError.EncodeError({ request, description: 'unsupported option: raw body' }) }))),
            );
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
            const payload = NULL_BODY_STATUSES.has(status) ? null : Bytes.concat(pieces);
            return HttpClientResponse.fromWeb(request, yield* Effect.try({ try: () => new Response(payload, { status, headers }), catch: transportError }));
        }, Effect.scoped),
    );
    const spawner = ChildProcessSpawner.make(
        Effect.fnUntraced(function* (command: ChildProcess.Command) {
            const { command: program, args, options } = ChildProcess.isStandardCommand(command) ? command : yield* unsupportedOption('ChildProcess', 'spawn', 'pipeline');
            yield* Effect.when(unsupportedOption('ChildProcess', 'spawn', 'shell'), Effect.succeed((options.shell ?? false) !== false));
            yield* Effect.when(unsupportedOption('ChildProcess', 'spawn', 'descriptors past stderr'), Effect.succeed(options.additionalFds !== undefined));
            const direct = options.stdin === undefined || Predicate.isString(options.stdin) || Predicate.isNumber(options.stdin) || Stream.isStream(options.stdin);
            const [input, stdout, stderr] = yield* Effect.all([
                Match.value((direct ? options.stdin : options.stdin.stream) ?? 'pipe').pipe(
                    Match.whenOr('inherit', 'overlapped', Match.number, () => unsupportedOption('ChildProcess', 'spawn', 'input inherit, overlapped, or descriptor')),
                    Match.orElse((accepted) => Effect.succeed(accepted)),
                ),
                resolveOutput(options.stdout),
                resolveOutput(options.stderr),
            ]);
            const queues = { stdout, stderr };
            const [set, unset] = Record.partition(options.env ?? {}, (value) => Result.map(Result.fromNullishOr(value, Function.constVoid), revealWord));
            const unsetFlags = Record.keys(unset).flatMap((name) => ['-u', name]);
            const words = [program, ...args.map(revealWord)];
            const request = Boolean.match(options.env !== undefined && options.extendEnv !== true, {
                onTrue: () => ({ argv: ['env', '-i', '--', ...Record.collect(set, (name, value) => `${name}=${value}`), ...words] }),
                onFalse: () => Array.match(unsetFlags, { onEmpty: () => ({ argv: words, env: set }), onNonEmpty: (flags) => ({ argv: ['env', ...flags, '--', ...words], env: set }) }),
            });
            const opened = yield* Effect.acquireRelease(
                HostCall.platform('process.open', program, () => $.process.open({ ...request, ...UndefinedOr.map(options.cwd, (cwd) => ({ cwd })) })),
                ({ token }) => Effect.ignore(HostCall.platform('process.close', program, () => $.process.close({ token }))),
            );
            const { token } = opened;
            const send = (bytes: Uint8Array) =>
                Effect.forEach(
                    Array.makeBy(Math.ceil(bytes.byteLength / CHUNK_LIMIT), (index) => bytes.subarray(index * CHUNK_LIMIT, (index + 1) * CHUNK_LIMIT)),
                    (slice) => HostCall.platform('process.send', program, () => $.process.send({ token, base64: slice.toBase64() })),
                    { discard: true },
                ).pipe(Effect.when(Effect.succeed(bytes.byteLength > 0)));
            const endInput = Effect.ignore(HostCall.platform('process.end', program, () => $.process.end({ token })));
            const endOnDone = Effect.when(endInput, Effect.succeed(direct || (options.stdin.endOnDone ?? true)));
            const exit = yield* Deferred.make<ProcessSpawnResult, PlatformError.PlatformError>();
            const running = exit.pipe(Deferred.isDone, Effect.map(Boolean.not));
            const signalChild = (signal: ChildSignal['signal']) => HostCall.platform('process.signal', program, () => $.process.signal({ token, signal, to: 'group' })).pipe(Effect.catch((error) => Effect.when(error, running)));
            yield* HostCall.platform('process.read', program, () => $.process.read({ token, as: 'bytes' })).pipe(
                Effect.tap((piece): Effect.Effect<unknown> =>
                    'exit' in piece
                        ? Deferred.succeed(exit, piece.exit)
                        : queues[piece.stream].pipe(
                              Option.map((queue) => Queue.offer(queue, decodeBytesPiece(piece))),
                              Effect.transposeOption,
                          ),
                ),
                Effect.repeat({ until: Predicate.hasProperty('exit') }),
                Effect.onError((cause) => Deferred.failCause(exit, cause)),
                Effect.onExit((done) =>
                    Exit.getCause(done).pipe(Option.filter(Predicate.not(Cause.hasInterruptsOnly)), (failure) => Effect.forEach(Array.getSomes(Record.values(queues)), (queue) => Option.match(failure, { onNone: () => Queue.end(queue), onSome: (cause) => Queue.failCause(queue, cause) }), { discard: true })),
                ),
                Effect.forkScoped({ startImmediately: true }),
            );
            yield* Match.value(input).pipe(
                Match.when('ignore', () => endInput),
                Match.when(Stream.isStream, (stream) =>
                    Stream.runForEach(stream, send).pipe(
                        Effect.ensuring(endOnDone),
                        Effect.catchCause((cause) => exit.pipe(Deferred.failCause(cause), Effect.when(Effect.succeed(!Cause.hasInterruptsOnly(cause))))),
                        Effect.forkScoped({ startImmediately: true }),
                    ),
                ),
                Match.option,
                Effect.transposeOption,
            );
            const streams = Record.map(queues, Option.match({ onNone: () => Stream.empty, onSome: Stream.fromQueue }));
            const ended = Deferred.await(exit);
            const awaitExit = Effect.ignore(ended);
            return ChildProcessSpawner.makeHandle({
                pid: ChildProcessSpawner.ProcessId(opened.pid ?? 0),
                exitCode: Effect.flatMap(ended, (result) =>
                    Effect.fromOption(Option.fromNullOr(result.code), () => PlatformError.systemError({ _tag: 'Unknown', module: 'ChildProcess', method: 'exitCode', pathOrDescriptor: program, description: `ended by ${result.signal}`, cause: result })).pipe(Effect.map(ChildProcessSpawner.ExitCode)),
                ),
                exitStatus: Effect.map(ended, ({ code, signal }): ChildProcessSpawner.ExitStatus =>
                    Option.match(Option.fromNullOr(code), { onNone: () => ({ _tag: 'Signaled', signal: Option.fromNullOr(signal).pipe(Option.flatMap(Signal.parse), Option.getOrElse(Function.constant('SIGTERM' as const))) }), onSome: (exited) => ({ _tag: 'Exited', code: ChildProcessSpawner.ExitCode(exited) }) }),
                ),
                isRunning: running,
                kill: (killOptions) =>
                    Match.value(killOptions?.killSignal ?? 'SIGTERM').pipe(
                        Match.when(Match.is('SIGTERM', 'SIGKILL', 'SIGINT', 'SIGHUP', 'SIGQUIT', 'SIGUSR1', 'SIGUSR2', 'SIGSTOP', 'SIGCONT', 'SIGWINCH'), (requested) =>
                            signalChild(requested).pipe(Effect.andThen(awaitExit.pipe(Effect.timeoutOrElse({ duration: killOptions?.forceKillAfter ?? Duration.infinity, orElse: () => Effect.andThen(signalChild('SIGKILL'), awaitExit) }))), Effect.when(running), Effect.asVoid),
                        ),
                        Match.orElse((requested) => unsupportedOption('ChildProcess', 'kill', `signal ${requested}`)),
                    ),
                stdin: input === 'pipe' ? Sink.forEach(send).pipe(Sink.ensuring(endOnDone)) : Sink.drain,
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
                    encoding === undefined || /^utf-?8$/iu.test(encoding)
                        ? Effect.flatMap(stat(path), ({ kind, size }) => (kind !== 'file' || size <= CHUNK_LIMIT ? HostCall.platform('fs.read', path, () => $.fs.read(path)) : Effect.map(readFileBytes(path), (bytes) => new TextDecoder('utf-8').decode(bytes))))
                        : baseFs.readFileString(path, encoding),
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
            Effect.catch((error) => Effect.logDebug('process.hookEnv unavailable', error).pipe(Effect.as(ConfigProvider.fromEnvRecord({})))),
            Effect.cached,
            Effect.map((getHookEnv) =>
                ConfigProvider.make((path) => Effect.flatMap(getHookEnv, (provider) => provider.load(path))).pipe((lazyHookEnv) => UndefinedOr.match(pluginOptions, { onUndefined: () => lazyHookEnv, onDefined: (options) => ConfigProvider.orElse(lazyHookEnv, ConfigProvider.fromUnknown(options)) })),
            ),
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
