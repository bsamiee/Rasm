import { flattenCommand } from '@effect/platform-node/NodeChildProcessSpawner';
import { make } from '@effect/platform-node/NodeSocketServer';
import { ATTR_SERVER_ADDRESS } from '@opentelemetry/semantic-conventions';
import { run } from '@rasm/process/child/run';
import { spawn } from '@rasm/process/child/spawn';
import { ExitError } from '@rasm/process/errors';
import { Array, Cause, Context, Deferred, Duration, Effect, Equal, Fiber, FileSystem, Function, Layer, Match, Option, PartitionedSemaphore, Path, PlatformError, Predicate, Record, Redacted, Result, Schema, type Scope, Sink, Stream, TxHashMap } from 'effect';
import { Host, NetAddress } from 'effect/net';
import { ChildProcess, ChildProcessSpawner, CommandLine } from 'effect/process';
import { Socket } from 'effect/socket';
import { Destination } from '#/destination';
import { SshError } from '#/errors';
import { Forward } from '#/forward';
import { Mux } from '#/protocol/mux';
import { Sftp } from '#/protocol/sftp';

// --- [CONSTANTS] -----------------------------------------------------------------------

const posixEnv = { SHELL: undefined };
const shutdownTimeout = Duration.seconds(5);
const dialects = {
    posix: { bin: 'sh', flag: '-c', enter: (place: string) => `cd -- ${place} || exit $?\n`, exec: 'exec ' },
    powershell: { bin: 'powershell', flag: '-Command', enter: (place: string) => `Set-Location -LiteralPath ${place} -ErrorAction Stop; `, exec: '' },
} as const;

// --- [SERVICES] ------------------------------------------------------------------------

class SshClient extends Context.Service<SshClient>()('@rasm/ssh/client/SshClient', {
    make: Effect.fnUntraced(function* (folder: string) {
        const [spawner, fs, path, hostLocks, configured, active] = yield* Effect.all([ChildProcessSpawner.ChildProcessSpawner, FileSystem.FileSystem, Path.Path, PartitionedSemaphore.make<string>({ permits: 1 }), TxHashMap.empty<string, Destination>(), TxHashMap.empty<string, Destination>()]);
        yield* Schema.decodeEffect(Destination.ConfigToken)(folder);
        const mux = (host: Destination, timeout?: Duration.Input) => new Mux({ control: host.controlPath(path, folder), subject: host.name, timeout: timeout ?? Option.getOrElse(host.timeout, () => Duration.infinity) });
        const withHostLock = (host: Destination) => hostLocks.withPermit(host.name);
        const writeConfigUnlocked = Effect.fnUntraced(function* (host: Destination) {
            const files = yield* TxHashMap.get(configured, host.name).pipe(Effect.map(Option.filter(Equal.equals(host))), Effect.flatMap(Option.match({ onSome: () => Effect.succeed({}), onNone: () => Effect.fromResult(host.configFiles(path, folder)) })));
            yield* Effect.forEach(Array.dedupe(Record.keys(files).map(path.dirname)), (directory) => fs.makeDirectory(directory, { recursive: true, mode: 0o700 }), { discard: true });
            yield* Effect.forEach(
                Record.toEntries(files),
                Effect.fnUntraced(function* ([file, text]) {
                    const temporary = path.join(yield* fs.makeTempDirectoryScoped({ directory: path.dirname(file) }), path.basename(file));
                    yield* fs.writeFileString(temporary, text, { mode: 0o600 });
                    yield* fs.rename(temporary, file);
                }, Effect.scoped),
                { concurrency: 'unbounded', discard: true },
            );
            yield* TxHashMap.set(configured, host.name, host);
        });
        const configure = Effect.fn('SshClient.configure')(function* (host: Destination) {
            yield* annotateHost(host);
            yield* withHostLock(host)(writeConfigUnlocked(host));
        });
        const ensureMaster = Effect.fnUntraced(
            function* (host: Destination) {
                yield* annotateHost(host);
                const config = host.configPath(path, folder);
                const changed = Option.exists(yield* TxHashMap.get(active, host.name), (running) => !Equal.equals(running, host));
                yield* mux(host, shutdownTimeout)
                    .terminate()
                    .pipe(Effect.ignore, Effect.andThen(TxHashMap.remove(active, host.name)), Effect.when(Effect.succeed(changed)));
                yield* writeConfigUnlocked(host);
                const dials = Array.append(
                    Array.map(host.route._tag === 'Direct' ? host.route.preferred : [], (candidate) => ({
                        words: Array.make('ssh', '-F', config, '-o', `HostName=${Host.formatHost(candidate.host)}`, ...Option.match(candidate.port, { onNone: () => [], onSome: (port) => ['-o', `Port=${port}`] }), '-o', `ConnectTimeout=${Duration.toSeconds(candidate.timeout)}`, '--', host.name, 'exit'),
                        within: candidate.timeout,
                    })),
                    { words: Array.make('ssh', '-F', config, '--', host.name, 'exit'), within: Option.getOrUndefined(host.timeout) },
                );
                const start = Effect.firstSuccessOf(dials.map(({ words, within }) => Effect.provideService(run(words, { within, env: posixEnv, detached: false }), ChildProcessSpawner.ChildProcessSpawner, spawner))).pipe(
                    Effect.catchTags({ ExitError: (exit) => SshError.of({ _tag: 'Unreachable', output: exit.stderr }, host.name, exit), TimeoutError: SshError.from({ _tag: 'Unreachable' }, host.name) }),
                    Effect.andThen(mux(host).check()),
                    Effect.flatMap(Effect.fromOption),
                    Effect.mapError((error) => (Cause.isNoSuchElementError(error) ? SshError.of({ _tag: 'Unreachable', output: 'control master did not stay alive' }, host.name) : error)),
                );
                const pid = yield* mux(host)
                    .check()
                    .pipe(Effect.flatMap(Option.match({ onSome: Effect.succeed, onNone: () => start })));
                yield* TxHashMap.set(active, host.name, host);
                return pid;
            },
            (effect, host) => withHostLock(host)(effect),
        );
        const control = (name: string, action: (master: Mux) => Effect.Effect<void, SshError>) =>
            Effect.fn(name)(
                function* (host: Destination) {
                    yield* annotateHost(host);
                    yield* TxHashMap.remove(active, host.name);
                    yield* action(mux(host));
                },
                (effect, host) => withHostLock(host)(effect),
            );
        const dial = Effect.fn('SshClient.dial')((host: Destination, target: Host.HostPort | NetAddress.UnixPathAddress) => Effect.andThen(ensureMaster(host), mux(host).dial(target)));
        const sftp = Effect.fn('SshClient.sftp')((host: Destination, options?: Partial<Pick<Mux, 'timeout'>>) => Effect.andThen(ensureMaster(host), Sftp.open(mux(host, options?.timeout))));
        const fileSystem = Effect.fn('SshClient.fileSystem')((host: Destination, options?: Partial<Pick<Mux, 'timeout'>>) => Effect.map(sftp(host, options), (session) => session.toFileSystem()));
        const remoteSpawner = (host: Destination): ChildProcessSpawner.ChildProcessSpawner['Service'] => {
            const standard = Effect.fn('SshClient.spawner.spawn')(function* (cmd: ChildProcess.StandardCommand): Effect.fn.Return<ChildProcessSpawner.ChildProcessHandle, PlatformError.PlatformError, Scope.Scope> {
                const { command, args, options } = cmd;
                const shell = options.shell !== undefined && options.shell !== false;
                const format = Match.value(options.shell).pipe(
                    Match.withReturnType<CommandLine.Format>(),
                    Match.when(
                        (value) => Predicate.isString(value) && /(?:^|[/\\])(?:pwsh|powershell)(?:\.exe)?$/iu.test(value),
                        () => 'powershell',
                    ),
                    Match.when(Predicate.isString, () => 'posix'),
                    Match.orElse(() => host.shell),
                );
                const stdin = isStdinConfig(options.stdin) ? options.stdin : { stream: options.stdin ?? 'pipe', endOnDone: true };
                const endOnDone = stdin.endOnDone !== false;
                const nul = Array.findFirst(Record.toEntries(options.env ?? {}), ([key, value]) => `${key}=${Redacted.isRedacted(value) ? Redacted.value(value) : (value ?? '')}`.includes('\0'));
                yield* refuse([
                    [Record.size(options.additionalFds ?? {}) > 0, 'SSH spawner does not support additionalFds'],
                    [Option.exists(nul, ([key]) => key.includes('\0')), 'environment variable name contains NUL character'],
                    [Option.isSome(nul), `environment variable ${Option.match(nul, { onNone: () => '', onSome: ([key]) => key })} contains NUL character`],
                ]);
                const input = yield* Match.value(stdin.stream).pipe(
                    Match.withReturnType<Effect.Effect<'pipe' | Stream.Stream<Uint8Array, PlatformError.PlatformError> | undefined, PlatformError.PlatformError>>(),
                    Match.when(Predicate.isNumber, () => badArg('SSH spawner does not support numeric stdin descriptors')),
                    Match.when('pipe', () => Effect.succeed('pipe')),
                    Match.when('ignore', () => Effect.undefined),
                    Match.when(Predicate.isString, (mode) => badArg(`SSH spawner does not support stdin mode '${mode}'`)),
                    Match.orElse((stream) => Effect.succeed(endOnDone ? stream : Stream.concat(stream, Stream.never))),
                );
                const [stdout, stderr] = yield* Effect.all([resolveOutput('stdout', options.stdout), resolveOutput('stderr', options.stderr)]);
                yield* refuse([
                    [options.shell === '', 'shell must not be empty'],
                    [shell && args.length > 0, 'Cannot pass both shell and args'],
                ]);
                const words = yield* Option.fromUndefinedOr(options.cwd).pipe(
                    Option.match({
                        onNone: () => Result.succeed(shell ? Array.make(Predicate.isString(options.shell) ? options.shell : dialects[format].bin, dialects[format].flag, command) : Array.make(command, ...args)),
                        onSome: (cwd) =>
                            Result.all([CommandLine.quote(cwd, { format }), shell ? Result.succeed(command) : Result.map(CommandLine.join(Array.make(command, ...args), { format }), (line) => `${dialects[format].exec}${line}`)]).pipe(
                                Result.map(([place, script]) => Array.make(Predicate.isString(options.shell) ? options.shell : dialects[format].bin, dialects[format].flag, `${dialects[format].enter(place)}${script}`)),
                            ),
                    }),
                    Effect.fromResult,
                    Effect.mapError((error) => badArg(error.message, error)),
                );
                const pid = yield* ensureMaster(host).pipe(Effect.mapError(mapSpawnerError(command)));
                const customKill = options.killSignal !== undefined || options.forceKillAfter !== undefined;
                const session = yield* mux(host)
                    .exec(words, { env: options.env, stdin: input, format: host.shell, closeSignal: !customKill })
                    .pipe(Effect.mapError(mapSpawnerError(command)));
                const exitFiber = yield* session.exit.pipe(Effect.catchTag('SshError', mapHandleError('exitStatus')), Effect.forkScoped);
                const exitStatus = Fiber.join(exitFiber);
                const kill = (killOptions?: ChildProcess.KillOptions) =>
                    session.signal(killOptions?.killSignal ?? 'SIGTERM').pipe(
                        Effect.mapError(mapHandleError('kill')),
                        Effect.andThen(
                            Option.fromUndefinedOr(killOptions?.forceKillAfter).pipe(
                                Option.map((duration) => exitStatus.pipe(Effect.exit, Effect.timeoutOrElse({ duration, orElse: () => Effect.ignore(session.signal('SIGKILL')) }))),
                                Effect.transposeOption,
                            ),
                        ),
                        Effect.when(Effect.sync(() => exitFiber.pollUnsafe() === undefined)),
                        Effect.asVoid,
                    );
                yield* Effect.when(
                    Effect.addFinalizer(() => Effect.ignore(kill({ killSignal: options.killSignal, forceKillAfter: options.forceKillAfter }))),
                    Effect.succeed(customKill),
                );
                const output = { stdout: yield* stdout(Stream.mapError(session.stdout, mapHandleError('stdout'))), stderr: yield* stderr(Stream.mapError(session.stderr, mapHandleError('stderr'))) };
                return ChildProcessSpawner.makeHandle({
                    pid: ChildProcessSpawner.ProcessId(pid),
                    exitCode: exitCodeOf(exitStatus),
                    exitStatus,
                    isRunning: Effect.sync(() => Option.fromUndefinedOr(exitFiber.pollUnsafe())).pipe(Effect.flatMap(Option.match({ onNone: () => Effect.succeed(true), onSome: Effect.as(false) }))),
                    kill,
                    stdin: Match.value(stdin.stream).pipe(
                        Match.when('ignore', () => Sink.drain),
                        Match.when(
                            () => endOnDone,
                            () => Sink.mapError(session.stdin, mapHandleError('stdin')),
                        ),
                        Match.orElse(() => Sink.mapError(Sink.forEach(session.write), mapHandleError('stdin'))),
                    ),
                    ...output,
                    all: Stream.merge(output.stdout, output.stderr),
                    getInputFd: () => Sink.drain,
                    getOutputFd: () => Stream.empty,
                    unref: Effect.succeed(Effect.void),
                });
            }, Mux.scoped);
            return ChildProcessSpawner.make(
                Match.type<ChildProcess.Command>().pipe(
                    Match.when(ChildProcess.isStandardCommand, standard),
                    Match.orElse(
                        Effect.fnUntraced(function* (piped: ChildProcess.PipedCommand) {
                            const { commands, pipeOptions } = flattenCommand(piped);
                            const routes = pipeOptions.map((option) => ({ from: option.from ?? 'stdout', to: option.to ?? 'stdin' }));
                            const sources = yield* Effect.forEach(
                                routes,
                                Match.type<Required<ChildProcess.PipeOptions>>().pipe(
                                    Match.when({ to: 'stdin', from: Match.is('stdout', 'stderr', 'all') }, (route) => Effect.succeed(route.from)),
                                    Match.when({ to: 'stdin' }, (route) => badArg(`SSH spawner does not support piping from ${route.from}`)),
                                    Match.orElse((route) => badArg(`SSH spawner does not support piping to ${route.to}`)),
                                ),
                            );
                            const failure = Deferred.makeUnsafe<never, PlatformError.PlatformError>();
                            const fail = (cause: Cause.Cause<PlatformError.PlatformError>) => Deferred.failCause(failure, cause);
                            const first = yield* standard(Array.headNonEmpty(commands));
                            const { handles, feeders } = yield* Effect.reduce(
                                Array.zip(Array.window(commands, 2), sources),
                                (): { readonly handles: Array.NonEmptyReadonlyArray<ChildProcessSpawner.ChildProcessHandle>; readonly feeders: readonly Fiber.Fiber<void>[] } => ({ handles: Array.make(first), feeders: [] }),
                                Effect.fnUntraced(function* (state, [[previous, next], from]) {
                                    const upstream = Array.lastNonEmpty(state.handles);
                                    const other = from === 'stdout' ? 'stderr' : 'stdout';
                                    const tracked = from !== 'all' && Sink.isSink(isOutputConfig(previous.options[other]) ? previous.options[other].stream : previous.options[other]);
                                    yield* upstream.exitStatus.pipe(Effect.catchCause(fail), Effect.asVoid, Effect.forkScoped);
                                    const feeder = yield* upstream[other].pipe(Stream.runDrain, tracked ? Effect.catchCause(fail) : Effect.ignore, Effect.asVoid, Effect.forkScoped, Effect.when(Effect.succeed(from !== 'all')));
                                    const handle = yield* standard(ChildProcess.make(next.command, next.args, { ...next.options, stdin: { ...(isStdinConfig(next.options.stdin) ? next.options.stdin : {}), stream: upstream[from] } }));
                                    return { handles: Array.append(state.handles, handle), feeders: [...state.feeders, ...feeder.pipe(Option.filter(Function.constant(tracked)), Option.toArray)] };
                                }),
                            );
                            const last = Array.lastNonEmpty(handles);
                            const exitStatus = yield* failure.pipe(Deferred.await, Effect.raceFirst(last.exitStatus.pipe(Effect.tap(Fiber.awaitAll(feeders)), Effect.tap(failure.pipe(Deferred.poll, Effect.flatMap(Effect.transposeOption))))), Effect.cached);
                            return ChildProcessSpawner.makeHandle({
                                ...last,
                                exitStatus,
                                exitCode: exitCodeOf(exitStatus),
                                isRunning: Effect.suspend(() => (Deferred.isDoneUnsafe(failure) ? failure.pipe(Deferred.await, Effect.as(false)) : last.isRunning)),
                                stdin: first.stdin,
                                kill: (killOptions) => Effect.forEach(handles.toReversed(), (handle) => Effect.ignore(handle.kill(killOptions)), { discard: true }),
                                unref: Effect.map(
                                    Effect.forEach(handles, (handle) => handle.unref),
                                    (rerefs) => Effect.all(rerefs.toReversed(), { discard: true }),
                                ),
                            });
                        }, Mux.scoped),
                    ),
                ),
            );
        };
        return {
            configure,
            status: Effect.fn('SshClient.status')((host: Destination) => Effect.andThen(annotateHost(host), mux(host).check())),
            info: Effect.fn('SshClient.info')((host: Destination, name: Parameters<Mux['info']>[0]) => Effect.andThen(annotateHost(host), mux(host).info(name))),
            stop: control('SshClient.stop', (master) => master.stop()),
            terminate: control('SshClient.terminate', (master) => master.terminate()),
            dial,
            exec: Effect.fn('SshClient.exec')(<E = never, R = never>(host: Destination, words: Array.NonEmptyReadonlyArray<CommandLine.Word>, options?: Omit<NonNullable<Parameters<typeof Mux.prototype.exec<E, R>>[1]>, 'format' | 'closeSignal'> & Partial<Pick<Mux, 'timeout'>>) =>
                Effect.andThen(ensureMaster(host), mux(host, options?.timeout).exec(words, { ...options, format: host.shell })),
            ),
            shell: Effect.fn('SshClient.shell')(<E = never, R = never>(host: Destination, options?: NonNullable<Parameters<typeof Mux.prototype.shell<E, R>>[0]> & Partial<Pick<Mux, 'timeout'>>) => Effect.andThen(ensureMaster(host), mux(host, options?.timeout).shell(options))),
            run: Effect.fn('SshClient.run')(
                <E = never, R = never>(host: Destination, words: Array.NonEmptyReadonlyArray<CommandLine.Word>, options?: Pick<NonNullable<Parameters<typeof Mux.prototype.exec<E, R>>[1]>, 'env'> & Partial<Pick<Mux, 'timeout'>> & { readonly stdin?: Stream.Stream<Uint8Array, E, R> | undefined }) =>
                    Effect.gen(function* () {
                        yield* ensureMaster(host);
                        const { stdout, stderr, exit } = yield* mux(host, options?.timeout).exec(words, { env: options?.env, stdin: options?.stdin, format: host.shell });
                        const [out, err, reason] = yield* Effect.all([stdout.pipe(Stream.decodeText, Stream.mkString), stderr.pipe(Stream.decodeText, Stream.mkString), exit], { concurrency: 'unbounded' });
                        return reason._tag === 'Exited' && reason.code === 0 ? out : yield* ExitError.of({ subject: CommandLine.display(words, { format: host.shell }), reason, stdout: out, stderr: err });
                    }).pipe(Effect.scoped, Effect.timeoutOrElse({ duration: options?.timeout ?? Duration.infinity, orElse: SshError.from({ _tag: 'Unreachable' }, host.name) })),
            ),
            spawn: Effect.fn('SshClient.spawn')(function* (host: Destination, words: Array.NonEmptyReadonlyArray<CommandLine.Word>, options?: ChildProcess.CommandOptions) {
                const sendEnv = yield* Effect.filterOrFail(
                    Effect.succeed(Record.keys(Record.filter(options?.env ?? {}, Predicate.isNotUndefined))),
                    (names) => !/[\0\s=]/u.test(names.join('')),
                    () => new Cause.IllegalArgumentError('environment variable name contains invalid characters'),
                );
                const line = yield* Effect.fromResult(CommandLine.join(words, { format: host.shell }));
                yield* Array.isReadonlyArrayNonEmpty(sendEnv) ? configure(host) : ensureMaster(host);
                return yield* Effect.provideService(
                    spawn(Array.make('ssh', '-F', host.configPath(path, folder), ...(Array.isReadonlyArrayNonEmpty(sendEnv) ? ['-S', 'none', ...sendEnv.flatMap((name) => ['-o', `SendEnv=${name}`])] : []), '--', host.name, line), { ...options, env: { ...posixEnv, ...options?.env } }),
                    ChildProcessSpawner.ChildProcessSpawner,
                    spawner,
                );
            }),
            forward: Effect.fn('SshClient.forward')(function* (host: Destination, spec: Forward) {
                yield* ensureMaster(host);
                const master = mux(host);
                return yield* Forward.matchOrElse(spec, { Local: ({ bind, connect }) => serveBridge(bind, host.name, dial(host, connect)).pipe(Effect.as(spec)) }, (remote) => master.proxy().pipe(Effect.andThen(Effect.acquireRelease(master.forward(remote), Function.constant(Effect.ignore(master.cancel(remote)))))));
            }, Mux.scoped),
            tunnel: Effect.fn('SshClient.tunnel')(function* (host: Destination, connect: Host.HostPort | NetAddress.UnixPathAddress, bindHost: Host.HostInput = '127.0.0.1') {
                const bind = yield* Effect.fromResult(
                    Host.hostFromInput(bindHost).pipe(
                        Result.flatMap((parsed) => Host.hostPort(parsed, 0)),
                        Result.mapError(SshError.from({ _tag: 'Refused', detail: 'invalid bind host' }, host.name)),
                    ),
                );
                yield* ensureMaster(host);
                const address = yield* serveBridge(bind, host.name, dial(host, connect)).pipe(Effect.filterOrFail(NetAddress.isInetAddress, SshError.from({ _tag: 'Protocol', detail: 'expected inet bound address' }, host.name)));
                return yield* Effect.fromResult(Host.hostPort(address.address, address.port).pipe(Result.mapError(SshError.from({ _tag: 'Protocol', detail: 'invalid bound socket address' }, host.name))));
            }, Mux.scoped),
            sftp,
            fileSystem,
            fileSystemLayer: (host: Destination, options?: Partial<Pick<Mux, 'timeout'>>) => Layer.effect(FileSystem.FileSystem, fileSystem(host, options)),
            spawner: remoteSpawner,
            spawnerLayer: (host: Destination) => Layer.succeed(ChildProcessSpawner.ChildProcessSpawner, remoteSpawner(host)),
        } as const;
    }),
}) {
    static readonly layer = (folder: string) => Layer.effect(SshClient, SshClient.make(folder));

    static readonly makeScoped = Effect.fn('SshClient.makeScoped')(function* (prefix?: string): Effect.fn.Return<SshClient['Service'], Cause.IllegalArgumentError | PlatformError.PlatformError | Schema.SchemaError, ChildProcessSpawner.ChildProcessSpawner | FileSystem.FileSystem | Path.Path | Scope.Scope> {
        const [fs, path] = yield* Effect.all([FileSystem.FileSystem, Path.Path]);
        const folder = yield* Result.liftPredicate(
            prefix ?? 'ssh-',
            (text) => !/[/\\]|\.\./u.test(text),
            (text) => new Cause.IllegalArgumentError(`prefix: ${text} must not contain path separators or '..'`),
        ).pipe(
            Effect.fromResult,
            Effect.flatMap((text) => fs.makeTempDirectoryScoped({ directory: '/tmp', prefix: text })),
        );
        const ssh = yield* SshClient.make(folder);
        yield* Effect.addFinalizer(() => fs.readDirectory(folder).pipe(Effect.flatMap(Effect.forEach((name) => Effect.ignore(new Mux({ control: path.join(folder, name, 'control'), subject: name, timeout: shutdownTimeout }).terminate()), { concurrency: 'unbounded', discard: true })), Effect.ignore));
        return ssh;
    });

    static readonly layerScoped = (prefix?: string) => Layer.effect(SshClient, SshClient.makeScoped(prefix));
}

// --- [OPERATIONS] ----------------------------------------------------------------------

const annotateHost = (host: Destination) => Effect.annotateCurrentSpan(ATTR_SERVER_ADDRESS, host.name);
const badArg = (description: string, cause?: unknown) => PlatformError.badArgument({ module: 'ChildProcessSpawner', method: 'spawn', description, ...(cause === undefined ? {} : { cause }) });
const refuse = (rows: readonly (readonly [boolean, string])[]) =>
    Array.findFirst(rows, ([refused]) => refused).pipe(
        Option.map(([, description]) => badArg(description)),
        Effect.transposeOption,
    );
const mapHandleError = (method: string) => (error: SshError) => Mux.toPlatformError(error, { module: 'ChildProcessSpawner', method });
const mapSpawnerError =
    (command: string) =>
    (error: PlatformError.PlatformError | SshError | Cause.IllegalArgumentError | CommandLine.CommandLineError): PlatformError.PlatformError =>
        Match.valueTags(error, {
            PlatformError: Function.identity,
            SshError: (sshError) => Mux.toPlatformError(sshError, { module: 'ChildProcessSpawner', method: 'spawn', pathOrDescriptor: command }),
            IllegalArgumentError: (illegal) => badArg(illegal.message, illegal),
            CommandLineError: (invalid) => badArg(invalid.message, invalid),
        });
const exitCodeOf = (exitStatus: Effect.Effect<ChildProcessSpawner.ExitStatus, PlatformError.PlatformError>) =>
    Effect.flatMap(
        exitStatus,
        Match.typeTags<ChildProcessSpawner.ExitStatus>()({
            Exited: ({ code }) => Effect.succeed(code),
            Signaled: ({ signal }) => PlatformError.systemError({ _tag: 'Unknown', module: 'ChildProcessSpawner', method: 'exitCode', description: `Process interrupted due to receipt of signal: '${signal}'` }),
        }),
    );
const isStdinConfig = (value: ChildProcess.CommandOptions['stdin']): value is ChildProcess.StdinConfig => Predicate.isObject(value) && !Stream.isStream(value);
const isOutputConfig = (value: ChildProcess.CommandOptions['stdout']): value is ChildProcess.StdoutConfig => Predicate.isObject(value) && !Sink.isSink(value);
const resolveOutput = (name: 'stdout' | 'stderr', output: ChildProcess.CommandOptions['stdout']) =>
    Match.value((isOutputConfig(output) ? output.stream : output) ?? 'pipe').pipe(
        Match.when(Predicate.isNumber, () => badArg(`SSH spawner does not support numeric ${name} descriptors`)),
        Match.when('pipe', () => Effect.succeed((raw: Stream.Stream<Uint8Array, PlatformError.PlatformError>) => Effect.succeed(raw))),
        Match.when('ignore', () => Effect.succeed((raw: Stream.Stream<Uint8Array, PlatformError.PlatformError>) => raw.pipe(Stream.runDrain, Effect.ignore, Effect.forkScoped, Effect.as(Stream.empty)))),
        Match.when(Predicate.isString, (mode) => badArg(`SSH spawner does not support ${name} mode '${mode}'`)),
        Match.orElse((sink) => Effect.succeed((raw: Stream.Stream<Uint8Array, PlatformError.PlatformError>) => raw.pipe(Stream.transduce(sink), Effect.succeed))),
    );
const serveBridge = Effect.fnUntraced(function* <E, R>(bind: Host.HostPort | NetAddress.UnixPathAddress, subject: string, connect: Effect.Effect<Socket.Socket, E, R>) {
    const server = yield* make({ ...(Host.isHostPort(bind) ? { host: Host.formatHost(bind.host), port: bind.port } : { path: bind.path }), allowHalfOpen: true }).pipe(Effect.mapError(SshError.from({ _tag: 'Refused', detail: `bind ${Host.isHostPort(bind) ? Host.formatHostPort(bind) : bind.path}` }, subject)));
    yield* Effect.forkScoped(server.run((inbound) => bridge(inbound, connect)));
    return server.address;
});
const bridge = Effect.fnUntraced(
    function* <E, R>(inbound: Socket.Socket, connect: Effect.Effect<Socket.Socket, E, R>) {
        const up = yield* Socket.readerBytes(inbound);
        const outbound = yield* connect;
        const down = yield* Socket.readerBytes(outbound);
        yield* Effect.forEach(
            [
                [up, outbound],
                [down, inbound],
            ] as const,
            ([pull, target]) =>
                target.writer.pipe(
                    Effect.flatMap((writer) => pull.pipe(Effect.flatMap(writer.writeAll), Effect.forever)),
                    Effect.scoped,
                    Effect.catchReason('SocketError', 'SocketCloseError', (reason, error) => Effect.when(error, Effect.succeed(reason.code !== 1000))),
                ),
            { concurrency: 'unbounded', discard: true },
        );
    },
    Effect.scoped,
    Effect.ignore({ log: 'Warn' }),
);

// --- [EXPORTS] -------------------------------------------------------------------------

export { SshClient };
