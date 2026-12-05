import { flattenCommand } from '@effect/platform-node/NodeChildProcessSpawner';
import { make as listen } from '@effect/platform-node/NodeSocketServer';
import { ATTR_SERVER_ADDRESS } from '@opentelemetry/semantic-conventions';
import { ExitError } from '@rasm/process/error';
import { run } from '@rasm/process/run';
import { Signal } from '@rasm/process/signal';
import { spawn } from '@rasm/process/spawn';
import { Array, Cause, Context, Deferred, Duration, Effect, Equal, Fiber, FileSystem, Function, Layer, Match, Option, Path, pipe, PlatformError, Predicate, Record, Redacted, Result, Schema, type Scope, Semaphore, Sink, Stream, String } from 'effect';
import { Host as Address, NetAddress } from 'effect/net';
import { ChildProcess, ChildProcessSpawner, CommandLine } from 'effect/process';
import { Socket } from 'effect/socket';
import { SshError } from '#/error';
import { Forward } from '#/forward';
import { Host } from '#/host';
import { Mux } from '#/mux';
import { Sftp } from '#/sftp';

// --- [TYPES] ---------------------------------------------------------------------------

type SftpOptions = Parameters<typeof Sftp.open>[2];

// --- [CONSTANTS] -----------------------------------------------------------------------

const posixEnv = { SHELL: undefined };
const shutdownTimeout = Duration.seconds(5);
const powerShellBinPattern = /(?:^|[/\\])(?:pwsh|powershell)(?:\.exe)?$/iu;

// --- [SERVICES] ------------------------------------------------------------------------

class Ssh extends Context.Service<Ssh>()('@rasm/ssh/client/Ssh', {
    make: Effect.fnUntraced(function* (folder: string) {
        const [spawner, fs, path, root] = yield* Effect.all([ChildProcessSpawner.ChildProcessSpawner, FileSystem.FileSystem, Path.Path, Schema.decodeEffect(Host.configToken)(folder)]);
        const local = Effect.provideService(ChildProcessSpawner.ChildProcessSpawner, spawner);
        const peer = (host: Host) => [host.controlPath(path, root), host.name] as const;
        const locks = new Map<string, Semaphore.Semaphore>();
        const configured = new Map<string, Host>();
        const active = new Map<string, Host>();
        const withHostLock = (host: Host) => locks.getOrInsertComputed(host.name, () => Semaphore.makeUnsafe(1)).withPermit;
        const writeConfigUnlocked = Effect.fnUntraced(function* (host: Host) {
            if (Equal.equals(configured.get(host.name), host)) {
                return;
            }
            yield* writeHostConfig(fs, path, root, host);
            configured.set(host.name, host);
        });
        const configure = Effect.fn('Ssh.configure')(function* (host: Host) {
            yield* annotateHost(host);
            yield* withHostLock(host)(writeConfigUnlocked(host));
        });
        const ensureMaster = Effect.fnUntraced(
            function* (host: Host) {
                yield* annotateHost(host);
                const running = active.get(host.name);
                if (running !== undefined && !Equal.equals(running, host)) {
                    yield* Effect.ignore(Mux.terminate(...peer(host), shutdownTimeout));
                    active.delete(host.name);
                }
                yield* writeConfigUnlocked(host);
                const alive = yield* Mux.check(...peer(host), hostTimeout(host));
                if (Option.isSome(alive)) {
                    active.set(host.name, host);
                    return alive;
                }
                yield* startMaster(local, path, root, host);
                const started = yield* Mux.check(...peer(host), hostTimeout(host));
                if (Option.isNone(started)) {
                    return yield* SshError.of({ _tag: 'Unreachable', output: 'control master did not stay alive' }, host.name)();
                }
                active.set(host.name, host);
                return started;
            },
            (effect, host) => withHostLock(host)(effect),
        );
        const status = Effect.fn('Ssh.status')(function* (host: Host) {
            yield* annotateHost(host);
            return yield* Mux.check(...peer(host), hostTimeout(host));
        });
        const info = Effect.fn('Ssh.info')(function* (host: Host, name: Parameters<typeof Mux.info>[2]) {
            yield* annotateHost(host);
            return yield* Mux.info(...peer(host), name, hostTimeout(host));
        });
        const stop = Effect.fn('Ssh.stop')(
            function* (host: Host) {
                yield* annotateHost(host);
                active.delete(host.name);
                yield* Mux.stop(...peer(host), hostTimeout(host));
            },
            (effect, host) => withHostLock(host)(effect),
        );
        const terminate = Effect.fn('Ssh.terminate')(
            function* (host: Host) {
                yield* annotateHost(host);
                active.delete(host.name);
                yield* Mux.terminate(...peer(host), hostTimeout(host));
            },
            (effect, host) => withHostLock(host)(effect),
        );
        const dial = Effect.fn('Ssh.dial')(function* (host: Host, target: Address.HostPort | NetAddress.UnixPathAddress) {
            yield* ensureMaster(host);
            return yield* Mux.dial(...peer(host), target, hostTimeout(host));
        });
        const exec = Effect.fn('Ssh.exec')(function* <E = never, R = never>(host: Host, words: Array.NonEmptyReadonlyArray<CommandLine.Word>, options?: Omit<NonNullable<Parameters<typeof Mux.exec<E, R>>[3]>, 'format' | 'closeSignal'>) {
            yield* ensureMaster(host);
            return yield* Mux.exec(...peer(host), words, { ...options, format: host.shell, timeout: options?.timeout ?? hostTimeout(host) });
        });
        const shell = Effect.fn('Ssh.shell')(function* <E = never, R = never>(host: Host, options?: Parameters<typeof Mux.shell<E, R>>[2]) {
            yield* ensureMaster(host);
            return yield* Mux.shell(...peer(host), { ...options, timeout: options?.timeout ?? hostTimeout(host) });
        });
        const runCommand = Effect.fn('Ssh.run')(
            function* <E = never, R = never>(
                host: Host,
                words: Array.NonEmptyReadonlyArray<CommandLine.Word>,
                options?: Readonly<{
                    env?: ChildProcess.CommandOptions['env'];
                    stdin?: Stream.Stream<Uint8Array, E, R> | undefined;
                    timeout?: Duration.Input | undefined;
                }>,
            ) {
                yield* ensureMaster(host);
                const { stdout, stderr, exit } = yield* Mux.exec(...peer(host), words, { env: options?.env, stdin: options?.stdin, format: host.shell, timeout: options?.timeout ?? hostTimeout(host) });
                const [out, err, reason] = yield* Effect.all([stdout.pipe(Stream.decodeText, Stream.mkString), stderr.pipe(Stream.decodeText, Stream.mkString), toExitReason(exit)], { concurrency: 'unbounded' });
                return reason._tag === 'Exited' && reason.code === 0 ? out : yield* ExitError.of({ command: CommandLine.display(words, { format: host.shell }), reason, stdout: out, stderr: err });
            },
            (effect, host, _words, options?) => (options?.timeout === undefined ? Effect.scoped(effect) : Mux.withTimeout(Effect.scoped(effect), host.name, options.timeout)),
        );
        const spawnLocal = Effect.fn('Ssh.spawn')(function* (host: Host, words: Array.NonEmptyReadonlyArray<CommandLine.Word>, options?: ChildProcess.CommandOptions) {
            const env = { ...posixEnv, ...options?.env };
            const sendEnv = Record.keys(Record.filter(options?.env ?? {}, Predicate.isNotUndefined));
            for (const name of sendEnv) {
                if (/[\0\s=]/u.test(name)) {
                    return yield* new Cause.IllegalArgumentError('environment variable name contains invalid characters');
                }
            }
            const argv = yield* Effect.fromResult(host.command(path, root, words, sendEnv));
            yield* Array.isReadonlyArrayNonEmpty(sendEnv) ? configure(host) : ensureMaster(host);
            return yield* local(spawn(argv, { ...options, env }));
        });
        const forward = Effect.fn('Ssh.forward')(function* (host: Host, spec: Forward) {
            yield* ensureMaster(host);
            if (!Forward.guards.Local(spec)) {
                yield* Mux.proxy(...peer(host), hostTimeout(host));
                const release = () => Effect.ignore(Mux.cancel(...peer(host), spec, hostTimeout(host)));
                return yield* Effect.acquireRelease(Mux.forward(...peer(host), spec, hostTimeout(host)), release);
            }
            const [listenOptions, label] = Address.isHostPort(spec.bind) ? ([{ host: Address.formatHost(spec.bind.host), port: spec.bind.port }, Address.formatHostPort(spec.bind)] as const) : ([{ path: spec.bind.path }, spec.bind.path] as const);
            yield* serveBridge(listenOptions, label, host.name, dial(host, spec.connect));
            return spec;
        }, Mux.scoped);
        const tunnel = Effect.fn('Ssh.tunnel')(function* (host: Host, connect: Address.HostPort | NetAddress.UnixPathAddress, bindHost: Address.HostInput = '127.0.0.1') {
            const parsedHost = yield* Effect.fromResult(Address.hostFromInput(bindHost).pipe(Result.mapError(SshError.of({ _tag: 'Refused', detail: 'invalid bind host' }, host.name))));
            const formattedHost = Address.formatHost(parsedHost);
            yield* ensureMaster(host);
            const address = yield* serveBridge({ host: formattedHost, port: 0 }, `${formattedHost}:0`, host.name, dial(host, connect));
            if (NetAddress.isUnixPathAddress(address)) {
                return yield* SshError.of({ _tag: 'Protocol', detail: 'expected inet bound address' }, host.name)();
            }
            return yield* Effect.fromResult(Address.hostPort(address.address, address.port).pipe(Result.mapError(SshError.of({ _tag: 'Protocol', detail: 'invalid bound socket address' }, host.name))));
        }, Mux.scoped);
        const sftp = Effect.fn('Ssh.sftp')(function* (host: Host, options?: SftpOptions) {
            yield* ensureMaster(host);
            return yield* Sftp.open(...peer(host), { ...options, timeout: options?.timeout ?? hostTimeout(host) });
        });
        const fileSystem = Effect.fn('Ssh.fileSystem')(function* (host: Host, options?: SftpOptions) {
            return (yield* sftp(host, options)).toFileSystem();
        });
        const fileSystemLayer = (host: Host, options?: SftpOptions) => Layer.effect(FileSystem.FileSystem, fileSystem(host, options));
        const remoteSpawner = (host: Host): ChildProcessSpawner.ChildProcessSpawner['Service'] => {
            const spawnStandard = Effect.fn('Ssh.spawner.spawn')(function* (cmd: ChildProcess.StandardCommand): Effect.fn.Return<ChildProcessSpawner.ChildProcessHandle, PlatformError.PlatformError, Scope.Scope> {
                const { options } = cmd;
                if (options.additionalFds !== undefined && Record.keys(options.additionalFds).length > 0) {
                    return yield* PlatformError.badArgument({ module: 'ChildProcessSpawner', method: 'spawn', description: 'SSH spawner does not support additionalFds' });
                }
                yield* validateEnv(options.env);
                const stdinPlan = yield* resolveStdin(options.stdin);
                const applyStdout = yield* resolveOutput('stdout', options.stdout);
                const applyStderr = yield* resolveOutput('stderr', options.stderr);
                const words = yield* buildRemoteWords(cmd, host.shell);
                const masterPid = yield* ensureMaster(host).pipe(Effect.mapError(mapSpawnerError(cmd.command)));
                const hasCustomKill = options.killSignal !== undefined || options.forceKillAfter !== undefined;
                const session = yield* Mux.exec(...peer(host), words, { env: options.env, stdin: stdinPlan.input, format: host.shell, closeSignal: !hasCustomKill, timeout: hostTimeout(host) }).pipe(Effect.mapError(mapSpawnerError(cmd.command)));
                const base = yield* toChildProcessHandle(session, { pid: Option.getOrUndefined(masterPid) });
                if (hasCustomKill) {
                    const killOnClose = () => Effect.ignore(base.kill({ killSignal: options.killSignal, forceKillAfter: options.forceKillAfter }));
                    yield* Effect.addFinalizer(killOnClose);
                }
                const stdin = stdinPlan.wrap(base.stdin, session.write);
                const stdout = yield* applyStdout(base.stdout);
                const stderr = yield* applyStderr(base.stderr);
                return stdin === base.stdin && stdout === base.stdout && stderr === base.stderr ? base : ChildProcessSpawner.makeHandle({ ...base, stdin, stdout, stderr, all: Stream.merge(stdout, stderr) });
            }, Mux.scoped);
            return ChildProcessSpawner.make((command) => (ChildProcess.isStandardCommand(command) ? spawnStandard(command) : spawnPipeline(command, spawnStandard)));
        };
        const spawnerLayer = (host: Host) => Layer.succeed(ChildProcessSpawner.ChildProcessSpawner, remoteSpawner(host));
        return {
            configure,
            status,
            info,
            stop,
            terminate,
            dial,
            exec,
            shell,
            run: runCommand,
            spawn: spawnLocal,
            forward,
            tunnel,
            sftp,
            fileSystem,
            fileSystemLayer,
            spawner: remoteSpawner,
            spawnerLayer,
        } as const;
    }),
}) {
    static readonly layer = (folder: string) => Layer.effect(Ssh, Ssh.make(folder));

    static readonly makeScoped = Effect.fn('Ssh.makeScoped')(function* (prefix?: string): Effect.fn.Return<Ssh['Service'], Cause.IllegalArgumentError | PlatformError.PlatformError | Schema.SchemaError, ChildProcessSpawner.ChildProcessSpawner | FileSystem.FileSystem | Path.Path | Scope.Scope> {
        if (prefix !== undefined && (prefix.includes('/') || prefix.includes('\\') || prefix.includes('..'))) {
            return yield* new Cause.IllegalArgumentError(`prefix: ${prefix} must not contain path separators or '..'`);
        }
        const safePrefix = yield* Schema.decodeEffect(Host.configToken)(prefix ?? 'ssh-');
        const [fs, path] = yield* Effect.all([FileSystem.FileSystem, Path.Path]);
        const folder = yield* fs.makeTempDirectoryScoped({ directory: '/tmp', prefix: safePrefix });
        const ssh = yield* Ssh.make(folder);
        yield* Effect.addFinalizer(() => cleanupScopedFolder(fs, path, folder));
        return ssh;
    });

    static readonly layerScoped = (prefix?: string) => Layer.effect(Ssh, Ssh.makeScoped(prefix));
}

// --- [OPERATIONS] ----------------------------------------------------------------------

const hostTimeout = (host: Host) => Option.getOrUndefined(host.timeout);
const annotateHost = (host: Host) => Effect.annotateCurrentSpan(ATTR_SERVER_ADDRESS, host.name);
const toProcessSignal = (sshSignal: string): ChildProcess.Signal =>
    pipe(
        sshSignal,
        String.split('@'),
        Array.headNonEmpty,
        Signal.parse,
        Option.getOrElse(() => 'SIGTERM' as const),
    );
const toExitReason = <E>(exit: Effect.Effect<number, E | SshError>): Effect.Effect<ExitError['reason'], E | SshError> =>
    exit.pipe(
        Effect.map((code): ExitError['reason'] => ({ _tag: 'Exited', code })),
        Effect.catchIf(
            (error): error is SshError & { readonly reason: { readonly _tag: 'Signal'; readonly signal: string } } => Schema.is(SshError)(error) && SshError.fields.reason.guards.Signal(error.reason),
            ({ reason: { signal } }) => Effect.succeed<ExitError['reason']>({ _tag: 'Signaled', signal: toProcessSignal(signal) }),
        ),
    );
const exitCodeFromStatus = (exitStatus: Effect.Effect<ChildProcessSpawner.ExitStatus, PlatformError.PlatformError>) =>
    Effect.flatMap(
        exitStatus,
        Match.typeTags<ChildProcessSpawner.ExitStatus>()({
            Exited: ({ code }) => Effect.succeed(code),
            Signaled: ({ signal }) => PlatformError.systemError({ _tag: 'Unknown', module: 'ChildProcessSpawner', method: 'exitCode', description: `Process interrupted due to receipt of signal: '${signal}'` }),
        }),
    );
const cleanupScopedFolder = Effect.fnUntraced(function* (fs: FileSystem.FileSystem, path: Path.Path, folder: string) {
    const names = yield* fs.readDirectory(folder);
    yield* Effect.forEach(names, (name) => Mux.terminate(path.join(folder, name, 'control'), name, shutdownTimeout).pipe(Effect.ignore), { concurrency: 'unbounded', discard: true });
}, Effect.ignore());
const writeHostConfig = Effect.fnUntraced(function* (fs: FileSystem.FileSystem, path: Path.Path, root: string, host: Host) {
    const files = yield* Effect.fromResult(host.configFiles(path, root));
    yield* Effect.forEach(Array.dedupe(Record.keys(files).map(path.dirname)), (directory) => fs.makeDirectory(directory, { recursive: true, mode: 0o700 }), { discard: true });
    yield* Effect.forEach(
        Record.toEntries(files),
        Effect.fnUntraced(function* ([file, text]) {
            const tempFile = path.join(yield* fs.makeTempDirectoryScoped({ directory: path.dirname(file) }), path.basename(file));
            yield* fs.writeFileString(tempFile, text, { mode: 0o600 });
            yield* fs.rename(tempFile, file);
        }, Effect.scoped),
        { concurrency: 'unbounded', discard: true },
    );
});
const startMaster = (local: <A, E, R>(effect: Effect.Effect<A, E, R>) => Effect.Effect<A, E, Exclude<R, ChildProcessSpawner.ChildProcessSpawner>>, path: Path.Path, root: string, host: Host) => {
    const commands = host.masterCommands(path, root);
    const preferredTimeouts = host.route._tag === 'Direct' ? host.route.preferred.map(({ timeout }) => timeout) : [];
    const fallbackTimeout = hostTimeout(host);
    const attempts = commands.map((words, index) => local(run(words, { within: preferredTimeouts[index] ?? fallbackTimeout, env: posixEnv, detached: false })));
    return Effect.firstSuccessOf(attempts).pipe(
        Effect.catchTags({
            ExitError: (exit) => SshError.of({ _tag: 'Unreachable', output: exit.stderr }, host.name)(exit),
            TimeoutError: SshError.of({ _tag: 'Unreachable' }, host.name),
        }),
    );
};
const serveBridge = Effect.fnUntraced(function* <E, R>(listenOptions: { readonly host: string; readonly port: number } | { readonly path: string }, label: string, subject: string, connect: Effect.Effect<Socket.Socket, E, R>) {
    const server = yield* listen({ ...listenOptions, allowHalfOpen: true }).pipe(Effect.mapError(SshError.of({ _tag: 'Refused', detail: `bind ${label}` }, subject)));
    yield* Effect.forkScoped(server.run((inbound) => bridge(inbound, connect)));
    return server.address;
});
const mapSpawnerError =
    (command: string) =>
    (error: PlatformError.PlatformError | SshError | Cause.IllegalArgumentError | CommandLine.CommandLineError): PlatformError.PlatformError =>
        Match.valueTags(error, {
            PlatformError: Function.identity,
            SshError: (err) => err.toPlatformError('ChildProcessSpawner', 'spawn', command),
            IllegalArgumentError: (err) => PlatformError.badArgument({ module: 'ChildProcessSpawner', method: 'spawn', description: err.message, cause: err }),
            CommandLineError: (err) => PlatformError.badArgument({ module: 'ChildProcessSpawner', method: 'spawn', description: err.message, cause: err }),
        });
const mapHandleError = (method: string) => (error: SshError) => error.toPlatformError('ChildProcessSpawner', method);
const toChildProcessHandle = Effect.fnUntraced(function* (session: Effect.Success<ReturnType<typeof Mux.exec<PlatformError.PlatformError, never>>>, options?: { readonly pid?: number | undefined }) {
    const exitFiber = yield* session.exit.pipe(
        Effect.map((code): ChildProcessSpawner.ExitStatus => ({ _tag: 'Exited', code: ChildProcessSpawner.ExitCode(code) })),
        Effect.catchTag('SshError', (error) => (SshError.fields.reason.guards.Signal(error.reason) ? Effect.succeed<ChildProcessSpawner.ExitStatus>({ _tag: 'Signaled', signal: toProcessSignal(error.reason.signal) }) : error.toPlatformError('ChildProcessSpawner', 'exitStatus'))),
        Effect.forkScoped,
    );
    const exitStatus = Fiber.join(exitFiber);
    const stdout = Stream.mapError(session.stdout, mapHandleError('stdout'));
    const stderr = Stream.mapError(session.stderr, mapHandleError('stderr'));
    return ChildProcessSpawner.makeHandle({
        pid: ChildProcessSpawner.ProcessId(options?.pid ?? 0),
        exitCode: exitCodeFromStatus(exitStatus),
        exitStatus,
        isRunning: Effect.suspend(() => {
            const exit = exitFiber.pollUnsafe();
            return exit === undefined ? Effect.succeed(true) : Effect.as(exit, false);
        }),
        kill: Effect.fnUntraced(function* (killOptions) {
            if (exitFiber.pollUnsafe() !== undefined) {
                return;
            }
            yield* session.signal(killOptions?.killSignal ?? 'SIGTERM').pipe(Effect.mapError(mapHandleError('kill')));
            if (killOptions?.forceKillAfter !== undefined && Option.isNone(yield* Effect.timeoutOption(Effect.exit(exitStatus), killOptions.forceKillAfter))) {
                yield* Effect.ignore(session.signal('SIGKILL'));
            }
        }),
        stdin: Sink.mapError(session.stdin, mapHandleError('stdin')),
        stdout,
        stderr,
        all: Stream.merge(stdout, stderr),
        getInputFd: () => Sink.drain,
        getOutputFd: () => Stream.empty,
        unref: Effect.succeed(Effect.void),
    });
});
const validateEnv = (env: ChildProcess.CommandOptions['env']): Effect.Effect<void, PlatformError.PlatformError> => {
    if (env === undefined) {
        return Effect.void;
    }
    const invalid = Array.findFirst(Record.toEntries(env), ([key, raw]) => key.includes('\0') || (raw !== undefined && (Redacted.isRedacted(raw) ? Redacted.value(raw) : raw).includes('\0')));
    return Option.match(invalid, {
        onNone: Function.constant(Effect.void),
        onSome: ([key]) => PlatformError.badArgument({ module: 'ChildProcessSpawner', method: 'spawn', description: key.includes('\0') ? 'environment variable name contains NUL character' : `environment variable ${key} contains NUL character` }),
    });
};
const isStdinConfig = (value: ChildProcess.CommandOptions['stdin']): value is ChildProcess.StdinConfig => Predicate.isObject(value) && !Stream.isStream(value);
const isOutputConfig = (value: ChildProcess.CommandOptions['stdout']): value is ChildProcess.StdoutConfig => Predicate.isObject(value) && !Sink.isSink(value);
const resolveStdin = (
    stdin: ChildProcess.CommandOptions['stdin'],
): Effect.Effect<
    {
        readonly input: Stream.Stream<Uint8Array, PlatformError.PlatformError> | 'pipe' | undefined;
        readonly wrap: (base: ChildProcessSpawner.ChildProcessHandle['stdin'], write: (bytes: Uint8Array) => Effect.Effect<void, SshError>) => ChildProcessSpawner.ChildProcessHandle['stdin'];
    },
    PlatformError.PlatformError
> => {
    const config = isStdinConfig(stdin) ? stdin : { stream: stdin ?? 'pipe', endOnDone: true };
    const endOnDone = config.endOnDone !== false;
    const wrap = (base: ChildProcessSpawner.ChildProcessHandle['stdin'], write: (bytes: Uint8Array) => Effect.Effect<void, SshError>) => (endOnDone ? base : Sink.forEach((chunk: Uint8Array) => write(chunk).pipe(Effect.mapError(mapHandleError('stdin')))));
    return Match.value(config.stream).pipe(
        Match.when(Predicate.isNumber, () => PlatformError.badArgument({ module: 'ChildProcessSpawner', method: 'spawn', description: 'SSH spawner does not support numeric stdin descriptors' })),
        Match.literals({
            ignore: () => Effect.succeed({ input: undefined, wrap: Function.constant(Sink.drain) }),
            pipe: () => Effect.succeed({ input: 'pipe' as const, wrap }),
        }),
        Match.when(Predicate.isString, (mode) => PlatformError.badArgument({ module: 'ChildProcessSpawner', method: 'spawn', description: `SSH spawner does not support stdin mode '${mode}'` })),
        Match.orElse((stream) => Effect.succeed({ input: endOnDone ? stream : Stream.concat(stream, Stream.never), wrap })),
    );
};
const resolveOutput = (name: 'stdout' | 'stderr', output: ChildProcess.CommandOptions['stdout']): Effect.Effect<(raw: Stream.Stream<Uint8Array, PlatformError.PlatformError>) => Effect.Effect<Stream.Stream<Uint8Array, PlatformError.PlatformError>, never, Scope.Scope>, PlatformError.PlatformError> => {
    const value = (isOutputConfig(output) ? output.stream : output) ?? 'pipe';
    return Match.value(value).pipe(
        Match.when(Predicate.isNumber, () => PlatformError.badArgument({ module: 'ChildProcessSpawner', method: 'spawn', description: `SSH spawner does not support numeric ${name} descriptors` })),
        Match.literals({
            pipe: () => Effect.succeed((raw: Stream.Stream<Uint8Array, PlatformError.PlatformError>) => Effect.succeed(raw)),
            ignore: () => Effect.succeed((raw: Stream.Stream<Uint8Array, PlatformError.PlatformError>) => raw.pipe(Stream.runDrain, Effect.ignore, Effect.forkScoped, Effect.as(Stream.empty))),
        }),
        Match.when(Predicate.isString, (mode) => PlatformError.badArgument({ module: 'ChildProcessSpawner', method: 'spawn', description: `SSH spawner does not support ${name} mode '${mode}'` })),
        Match.orElse((sink) => Effect.succeed((raw: Stream.Stream<Uint8Array, PlatformError.PlatformError>) => Effect.succeed(Stream.transduce(raw, sink)))),
    );
};
const buildRemoteWords = (cmd: ChildProcess.StandardCommand, format: Host['shell']): Effect.Effect<Array.NonEmptyReadonlyArray<CommandLine.Word>, PlatformError.PlatformError> => {
    const { command, args, options } = cmd;
    if (options.shell === '') {
        return PlatformError.badArgument({ module: 'ChildProcessSpawner', method: 'spawn', description: 'shell must not be empty' });
    }
    const hasShell = options.shell !== undefined && options.shell !== false;
    if (hasShell && args.length > 0) {
        return PlatformError.badArgument({ module: 'ChildProcessSpawner', method: 'spawn', description: 'Cannot pass both shell and args' });
    }
    const usePowerShell = Predicate.isString(options.shell) ? powerShellBinPattern.test(options.shell) : format === 'powershell';
    const defaultShell = usePowerShell ? 'powershell' : 'sh';
    const shellBin = Predicate.isString(options.shell) ? options.shell : defaultShell;
    if (options.cwd === undefined) {
        return Effect.succeed(hasShell ? Array.make(shellBin, usePowerShell ? '-Command' : '-c', command) : Array.make(command, ...args));
    }
    const { cwd } = options;
    return Result.gen(function* () {
        const quotedCwd = yield* CommandLine.quote(cwd, { format: usePowerShell ? 'powershell' : 'posix' });
        if (usePowerShell) {
            const joined = hasShell ? command : yield* CommandLine.join(Array.make(command, ...args), { format: 'powershell' });
            return Array.make(shellBin, '-Command', `Set-Location -LiteralPath ${quotedCwd} -ErrorAction Stop; ${joined}`);
        }
        if (hasShell) {
            return Array.make(shellBin, '-c', `cd -- ${quotedCwd} || exit $?\n${command}`);
        }
        const joined = yield* CommandLine.join(Array.make(command, ...args), { format: 'posix' });
        return Array.make('sh', '-c', `cd -- ${quotedCwd} || exit $?\nexec ${joined}`);
    }).pipe(
        Effect.fromResult,
        Effect.mapError((error) => PlatformError.badArgument({ module: 'ChildProcessSpawner', method: 'spawn', description: error.message, cause: error })),
    );
};
const validatePipeOption = (pipeOption: ChildProcess.PipeOptions): Effect.Effect<'stdout' | 'stderr' | 'all', PlatformError.PlatformError> => {
    const target = pipeOption.to ?? 'stdin';
    if (target !== 'stdin') {
        return PlatformError.badArgument({ module: 'ChildProcessSpawner', method: 'spawn', description: `SSH spawner does not support piping to ${target}` });
    }
    const from = pipeOption.from ?? 'stdout';
    return from === 'stdout' || from === 'stderr' || from === 'all' ? Effect.succeed(from) : PlatformError.badArgument({ module: 'ChildProcessSpawner', method: 'spawn', description: `SSH spawner does not support piping from ${from}` });
};
const hasOutputSink = (output: ChildProcess.CommandOptions['stdout']) => Sink.isSink(isOutputConfig(output) ? output.stream : output);
const spawnPipeline = Effect.fnUntraced(function* (command: ChildProcess.PipedCommand, spawnStandard: (cmd: ChildProcess.StandardCommand) => Effect.Effect<ChildProcessSpawner.ChildProcessHandle, PlatformError.PlatformError, Scope.Scope>) {
    const { commands, pipeOptions } = flattenCommand(command);
    const sources = yield* Effect.forEach(pipeOptions, validatePipeOption);
    const failure = Deferred.makeUnsafe<never, PlatformError.PlatformError>();
    const failPipeline = (cause: Cause.Cause<PlatformError.PlatformError>) => Deferred.failCause(failure, cause);
    const firstHandle = yield* spawnStandard(Array.headNonEmpty(commands));
    const stages = Array.zip(Array.window(commands, 2), sources);
    const { handles, feeders } = yield* Effect.reduce(
        stages,
        () => ({ handles: Array.make(firstHandle) as Array.NonEmptyReadonlyArray<ChildProcessSpawner.ChildProcessHandle>, feeders: [] as readonly Fiber.Fiber<void>[] }),
        Effect.fnUntraced(function* (acc, [[prevCommand, next], from]) {
            const prev = Array.lastNonEmpty(acc.handles);
            yield* prev.exitStatus.pipe(Effect.catchCause(failPipeline), Effect.asVoid, Effect.forkScoped);
            const other = from === 'stdout' ? 'stderr' : 'stdout';
            const shouldTrackFeeder = from !== 'all' && hasOutputSink(prevCommand.options[other]);
            const nextFeeders = shouldTrackFeeder ? [...acc.feeders, yield* prev[other].pipe(Stream.runDrain, Effect.catchCause(failPipeline), Effect.asVoid, Effect.forkScoped)] : acc.feeders;
            if (from !== 'all' && !shouldTrackFeeder) {
                yield* prev[other].pipe(Stream.runDrain, Effect.ignore, Effect.forkScoped);
            }
            const stdinOverrides = isStdinConfig(next.options.stdin) ? next.options.stdin : {};
            const nextHandle = yield* spawnStandard(ChildProcess.make(next.command, next.args, { ...next.options, stdin: { ...stdinOverrides, stream: prev[from] } }));
            return { handles: Array.append(acc.handles, nextHandle), feeders: nextFeeders };
        }),
    );
    const lastHandle = Array.lastNonEmpty(handles);
    const exitStatus = yield* Effect.raceFirst(
        Deferred.await(failure),
        lastHandle.exitStatus.pipe(
            Effect.tap(() => Fiber.awaitAll(feeders)),
            Effect.filterOrElse(
                () => !Deferred.isDoneUnsafe(failure),
                () => Deferred.await(failure),
            ),
        ),
    ).pipe(Effect.cached);
    const isRunning = Effect.suspend(() => (Deferred.isDoneUnsafe(failure) ? Effect.as(Deferred.await(failure), false) : lastHandle.isRunning));
    const kill = (killOptions?: ChildProcess.KillOptions) => Effect.forEach(handles.toReversed(), (handle) => Effect.ignore(handle.kill(killOptions)), { discard: true });
    const unref = Effect.map(
        Effect.forEach(handles, (handle) => handle.unref),
        (rerefs) => Effect.all(rerefs.toReversed(), { discard: true }),
    );
    return ChildProcessSpawner.makeHandle({ ...lastHandle, exitStatus, exitCode: exitStatus.pipe(exitCodeFromStatus), isRunning, stdin: firstHandle.stdin, kill, unref });
}, Mux.scoped);
const pump = Effect.fnUntraced(
    function* (pull: Effect.Effect<Array.NonEmptyReadonlyArray<Uint8Array>, Socket.SocketError>, target: Socket.Socket) {
        const writer = yield* target.writer;
        return yield* Effect.forever(Effect.flatMap(pull, writer.writeAll));
    },
    Effect.scoped,
    Effect.catchReason('SocketError', 'SocketCloseError', (reason, error) => (reason.code === 1000 ? Effect.void : error)),
);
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
            ([pull, target]) => pump(pull, target),
            { concurrency: 'unbounded', discard: true },
        );
    },
    Effect.scoped,
    Effect.ignore({ log: 'Warn' }),
);

// --- [EXPORTS] -------------------------------------------------------------------------

export { Ssh };
