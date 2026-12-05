import { flattenCommand } from '@effect/platform-node/NodeChildProcessSpawner';
import { make as listen } from '@effect/platform-node/NodeSocketServer';
import { ATTR_SERVER_ADDRESS } from '@opentelemetry/semantic-conventions';
import { ExitError } from '@rasm/process/error';
import { run } from '@rasm/process/run';
import { spawn } from '@rasm/process/spawn';
import { Array, Cause, Context, Data, Deferred, Duration, Effect, Equal, Exit, Fiber, FileSystem, Layer, Match, Option, Path, PlatformError, Predicate, Record, Redacted, Result, Schema, type Scope, Semaphore, Sink, Stream } from 'effect';
import { Host as Address, type NetAddress } from 'effect/net';
import { ChildProcess, ChildProcessSpawner, CommandLine } from 'effect/process';
import { Socket } from 'effect/socket';
import { SshError } from '#/error';
import type { Forward } from '#/forward';
import { Host } from '#/host';
import { Mux } from '#/mux';
import { openSftp } from '#/sftp';

// --- [TYPES] ---------------------------------------------------------------------------

type CopyDirection = 'upload' | 'download';
type ExecOptions<E, R> = Omit<NonNullable<Parameters<typeof Mux.exec<E, R>>[3]>, 'format' | 'closeSignal'>;
type ShellOptions<E, R> = Parameters<typeof Mux.shell<E, R>>[2];
type RunOptions<E, R> = Readonly<{
    env?: ChildProcess.CommandOptions['env'];
    stdin?: Stream.Stream<Uint8Array, E, R> | undefined;
    timeout?: Duration.Input | undefined;
}>;
type SftpOptions = Parameters<typeof openSftp>[2];
type MuxInfoTarget = Parameters<typeof Mux.info>[2];
type SftpSession = Effect.Success<ReturnType<typeof openSftp>>;
type SessionHandle<E = never> = Effect.Success<ReturnType<typeof Mux.exec<E, never>>>;
type SshHostClient = Readonly<{
    host: Host;
    configure: () => Effect.Effect<void, Cause.IllegalArgumentError | PlatformError.PlatformError>;
    status: () => Effect.Effect<Option.Option<number>, SshError>;
    info: (name: MuxInfoTarget) => Effect.Effect<string, SshError>;
    stop: () => Effect.Effect<void, SshError>;
    terminate: () => Effect.Effect<void, SshError>;
    dial: (target: Address.HostPort | NetAddress.UnixPathAddress) => Effect.Effect<Socket.Socket, Cause.IllegalArgumentError | PlatformError.PlatformError | SshError, Scope.Scope>;
    exec: <E = never, R = never>(words: Array.NonEmptyReadonlyArray<CommandLine.Word>, options?: ExecOptions<E, R>) => Effect.Effect<SessionHandle<E>, CommandLine.CommandLineError | Cause.IllegalArgumentError | PlatformError.PlatformError | SshError, Scope.Scope | Exclude<R, Scope.Scope>>;
    shell: <E = never, R = never>(options?: ShellOptions<E, R>) => Effect.Effect<SessionHandle<E>, Cause.IllegalArgumentError | PlatformError.PlatformError | SshError, Scope.Scope | Exclude<R, Scope.Scope>>;
    run: <E = never, R = never>(words: Array.NonEmptyReadonlyArray<CommandLine.Word>, options?: RunOptions<E, R>) => Effect.Effect<string, E | CommandLine.CommandLineError | ExitError | Cause.IllegalArgumentError | PlatformError.PlatformError | SshError, Exclude<R, Scope.Scope>>;
    spawn: (words: Array.NonEmptyReadonlyArray<CommandLine.Word>, options?: ChildProcess.CommandOptions) => Effect.Effect<ChildProcessSpawner.ChildProcessHandle, CommandLine.CommandLineError | Cause.IllegalArgumentError | PlatformError.PlatformError | SshError, Scope.Scope>;
    copy: (direction: CopyDirection, source: string, target: string, timeout?: Duration.Input) => Effect.Effect<void, Cause.IllegalArgumentError | PlatformError.PlatformError | SshError>;
    forward: (spec: Forward) => Effect.Effect<Forward, Cause.IllegalArgumentError | PlatformError.PlatformError | SshError, Scope.Scope>;
    tunnel: (connect: Address.HostPort | NetAddress.UnixPathAddress, bindHost?: Address.HostInput) => Effect.Effect<Address.HostPort, Cause.IllegalArgumentError | PlatformError.PlatformError | SshError, Scope.Scope>;
    sftp: (options?: SftpOptions) => Effect.Effect<SftpSession, Cause.IllegalArgumentError | PlatformError.PlatformError | SshError, Scope.Scope>;
    fileSystem: (options?: SftpOptions) => Effect.Effect<FileSystem.FileSystem, Cause.IllegalArgumentError | PlatformError.PlatformError | SshError, Scope.Scope>;
    fileSystemLayer: (options?: SftpOptions) => Layer.Layer<FileSystem.FileSystem, Cause.IllegalArgumentError | PlatformError.PlatformError | SshError>;
    spawner: () => ChildProcessSpawner.ChildProcessSpawner['Service'];
    spawnerLayer: () => Layer.Layer<ChildProcessSpawner.ChildProcessSpawner>;
}>;
type SshService = Readonly<{
    configure: (host: Host) => Effect.Effect<void, Cause.IllegalArgumentError | PlatformError.PlatformError>;
    status: (host: Host) => Effect.Effect<Option.Option<number>, SshError>;
    info: (host: Host, name: MuxInfoTarget) => Effect.Effect<string, SshError>;
    stop: (host: Host) => Effect.Effect<void, SshError>;
    terminate: (host: Host) => Effect.Effect<void, SshError>;
    dial: (host: Host, target: Address.HostPort | NetAddress.UnixPathAddress) => Effect.Effect<Socket.Socket, Cause.IllegalArgumentError | PlatformError.PlatformError | SshError, Scope.Scope>;
    exec: <E = never, R = never>(host: Host, words: Array.NonEmptyReadonlyArray<CommandLine.Word>, options?: ExecOptions<E, R>) => Effect.Effect<SessionHandle<E>, CommandLine.CommandLineError | Cause.IllegalArgumentError | PlatformError.PlatformError | SshError, Scope.Scope | Exclude<R, Scope.Scope>>;
    shell: <E = never, R = never>(host: Host, options?: ShellOptions<E, R>) => Effect.Effect<SessionHandle<E>, Cause.IllegalArgumentError | PlatformError.PlatformError | SshError, Scope.Scope | Exclude<R, Scope.Scope>>;
    run: <E = never, R = never>(host: Host, words: Array.NonEmptyReadonlyArray<CommandLine.Word>, options?: RunOptions<E, R>) => Effect.Effect<string, E | CommandLine.CommandLineError | ExitError | Cause.IllegalArgumentError | PlatformError.PlatformError | SshError, Exclude<R, Scope.Scope>>;
    spawn: (host: Host, words: Array.NonEmptyReadonlyArray<CommandLine.Word>, options?: ChildProcess.CommandOptions) => Effect.Effect<ChildProcessSpawner.ChildProcessHandle, CommandLine.CommandLineError | Cause.IllegalArgumentError | PlatformError.PlatformError | SshError, Scope.Scope>;
    copy: (host: Host, direction: CopyDirection, source: string, target: string, timeout?: Duration.Input) => Effect.Effect<void, Cause.IllegalArgumentError | PlatformError.PlatformError | SshError>;
    forward: (host: Host, spec: Forward) => Effect.Effect<Forward, Cause.IllegalArgumentError | PlatformError.PlatformError | SshError, Scope.Scope>;
    tunnel: (host: Host, connect: Address.HostPort | NetAddress.UnixPathAddress, bindHost?: Address.HostInput) => Effect.Effect<Address.HostPort, Cause.IllegalArgumentError | PlatformError.PlatformError | SshError, Scope.Scope>;
    sftp: (host: Host, options?: SftpOptions) => Effect.Effect<SftpSession, Cause.IllegalArgumentError | PlatformError.PlatformError | SshError, Scope.Scope>;
    fileSystem: (host: Host, options?: SftpOptions) => Effect.Effect<FileSystem.FileSystem, Cause.IllegalArgumentError | PlatformError.PlatformError | SshError, Scope.Scope>;
    fileSystemLayer: (host: Host, options?: SftpOptions) => Layer.Layer<FileSystem.FileSystem, Cause.IllegalArgumentError | PlatformError.PlatformError | SshError>;
    spawner: (host: Host) => ChildProcessSpawner.ChildProcessSpawner['Service'];
    spawnerLayer: (host: Host) => Layer.Layer<ChildProcessSpawner.ChildProcessSpawner>;
    host: (host: Host) => SshHostClient;
}>;
type StdinPlan = Data.TaggedEnum<{
    Ignore: object;
    Pipe: { readonly endOnDone: boolean };
    Stream: { readonly input: Stream.Stream<Uint8Array, PlatformError.PlatformError>; readonly endOnDone: boolean };
}>;
type OutputPlan = Data.TaggedEnum<{
    Pipe: object;
    Ignore: object;
    Sink: { readonly sink: Sink.Sink<Uint8Array, Uint8Array, never, PlatformError.PlatformError> };
}>;

// --- [CONSTANTS] -----------------------------------------------------------------------

const posixEnv = { SHELL: undefined };
const shutdownTimeout = Duration.seconds(5);
const powerShellBinPattern = /(?:^|[/\\])(?:pwsh|powershell)(?:\.exe)?$/iu;
const processSignalNames = [
    'SIGABRT',
    'SIGALRM',
    'SIGBREAK',
    'SIGBUS',
    'SIGCHLD',
    'SIGCONT',
    'SIGEMT',
    'SIGFPE',
    'SIGHUP',
    'SIGILL',
    'SIGINFO',
    'SIGINT',
    'SIGIO',
    'SIGIOT',
    'SIGKILL',
    'SIGLOST',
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
] as const satisfies readonly ChildProcess.Signal[];

// --- [MODELS] --------------------------------------------------------------------------

const StdinPlan = Data.taggedEnum<StdinPlan>();
const OutputPlan = Data.taggedEnum<OutputPlan>();
const ProcessSignal = Schema.Literals(processSignalNames);
const PipeSource = Schema.Literals(['stdout', 'stderr', 'all']);

// --- [SERVICES] ------------------------------------------------------------------------

class Ssh extends Context.Service<Ssh>()('@rasm/ssh/client/Ssh', {
    make: Effect.fnUntraced(function* (folder: string): Effect.fn.Return<SshService, Schema.SchemaError, ChildProcessSpawner.ChildProcessSpawner | FileSystem.FileSystem | Path.Path> {
        const [spawner, fs, path, root] = yield* Effect.all([ChildProcessSpawner.ChildProcessSpawner, FileSystem.FileSystem, Path.Path, Schema.decodeEffect(Host.fields.user)(folder)]);
        const local = Effect.provideService(ChildProcessSpawner.ChildProcessSpawner, spawner);
        const provideFs = <A, E, R>(effect: Effect.Effect<A, E, R>) => effect.pipe(Effect.provideService(FileSystem.FileSystem, fs), Effect.provideService(Path.Path, path));
        const peer = (host: Host) => [host.controlPath(path, root), host.name] as const;
        const locks = new Map<string, Semaphore.Semaphore>();
        const configured = new Map<string, Host>();
        const active = new Map<string, Host>();
        const writeConfigUnlocked = Effect.fnUntraced(function* (host: Host) {
            if (Equal.equals(configured.get(host.name), host)) {
                return;
            }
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
            configured.set(host.name, host);
        });
        const ensureConfig = Effect.fnUntraced(function* (host: Host) {
            yield* annotateHost(host);
            yield* locks.getOrInsertComputed(host.name, () => Semaphore.makeUnsafe(1)).withPermits(1)(writeConfigUnlocked(host));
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
                const attempts = masterAttempts(host, path, root);
                yield* Effect.firstSuccessOf(attempts.map(({ words, timeout }) => local(run(words, { within: timeout, env: posixEnv })))).pipe(
                    Effect.catchTags({
                        ExitError: (exit) => SshError.of({ _tag: 'Unreachable', output: exit.stderr }, host.name)(exit),
                        TimeoutError: SshError.of({ _tag: 'Unreachable' }, host.name),
                    }),
                );
                const started = yield* Mux.check(...peer(host), hostTimeout(host));
                active.set(host.name, host);
                return started;
            },
            (effect, host) => locks.getOrInsertComputed(host.name, () => Semaphore.makeUnsafe(1)).withPermits(1)(effect),
        );
        const configure = Effect.fn('Ssh.configure')(function* (host: Host) {
            yield* ensureConfig(host);
        });
        const status = Effect.fn('Ssh.status')(function* (host: Host) {
            yield* annotateHost(host);
            return yield* Mux.check(...peer(host), hostTimeout(host));
        });
        const info = Effect.fn('Ssh.info')(function* (host: Host, name: MuxInfoTarget) {
            yield* annotateHost(host);
            return yield* Mux.info(...peer(host), name, hostTimeout(host));
        });
        const stop = Effect.fn('Ssh.stop')(function* (host: Host) {
            yield* annotateHost(host);
            active.delete(host.name);
            yield* Mux.stop(...peer(host), hostTimeout(host));
        });
        const terminate = Effect.fn('Ssh.terminate')(function* (host: Host) {
            yield* annotateHost(host);
            active.delete(host.name);
            yield* Mux.terminate(...peer(host), hostTimeout(host));
        });
        const dial = Effect.fn('Ssh.dial')(function* (host: Host, target: Address.HostPort | NetAddress.UnixPathAddress) {
            yield* ensureMaster(host);
            return yield* Mux.dial(...peer(host), target, hostTimeout(host));
        });
        const exec = Effect.fn('Ssh.exec')(function* <E = never, R = never>(host: Host, words: Array.NonEmptyReadonlyArray<CommandLine.Word>, options?: ExecOptions<E, R>) {
            yield* ensureMaster(host);
            return yield* Mux.exec(...peer(host), words, { ...options, format: host.shell, timeout: options?.timeout ?? hostTimeout(host) });
        });
        const shell = Effect.fn('Ssh.shell')(function* <E = never, R = never>(host: Host, options?: ShellOptions<E, R>) {
            yield* ensureMaster(host);
            return yield* Mux.shell(...peer(host), { ...options, timeout: options?.timeout ?? hostTimeout(host) });
        });
        const runCommand = Effect.fn('Ssh.run')(function* <E = never, R = never>(host: Host, words: Array.NonEmptyReadonlyArray<CommandLine.Word>, options?: RunOptions<E, R>) {
            yield* ensureMaster(host);
            const { stdout, stderr, exit } = yield* Mux.exec(...peer(host), words, { env: options?.env, stdin: options?.stdin, format: host.shell, timeout: options?.timeout ?? hostTimeout(host) });
            const [out, err, code] = yield* Effect.all([stdout.pipe(Stream.decodeText, Stream.mkString), stderr.pipe(Stream.decodeText, Stream.mkString), exit], { concurrency: 'unbounded' });
            return code === 0 ? out : yield* ExitError.of({ command: CommandLine.display(words, { format: host.shell }), code, stdout: out, stderr: err });
        }, Effect.scoped);
        const spawnLocal = Effect.fn('Ssh.spawn')(function* (host: Host, words: Array.NonEmptyReadonlyArray<CommandLine.Word>, options?: ChildProcess.CommandOptions) {
            const env = { ...posixEnv, ...options?.env };
            const sendEnv = Record.keys(Record.filter(options?.env ?? {}, Predicate.isNotUndefined));
            const argv = yield* Effect.fromResult(host.command(path, root, words, sendEnv));
            yield* Array.isReadonlyArrayNonEmpty(sendEnv) ? ensureConfig(host) : ensureMaster(host);
            return yield* local(spawn(argv, { ...options, env }));
        });
        const copy = Effect.fn('Ssh.copy')(function* (host: Host, direction: CopyDirection, source: string, target: string, timeout?: Duration.Input) {
            const transfer = ensureMaster(host).pipe(
                Effect.andThen(openSftp(...peer(host), { timeout: hostTimeout(host) })),
                Effect.flatMap((session) => session[direction](source, target)),
                Effect.scoped,
                provideFs,
            );
            yield* timeout === undefined ? transfer : transfer.pipe(Effect.timeout(timeout), Effect.catchTag('TimeoutError', SshError.of({ _tag: 'Unreachable' }, host.name)));
        });
        const serveBridge = Effect.fnUntraced(function* (host: Host, listenOptions: { readonly host: string; readonly port: number } | { readonly path: string }, label: string, connect: Address.HostPort | NetAddress.UnixPathAddress) {
            const server = yield* listen({ ...listenOptions, allowHalfOpen: true }).pipe(Effect.mapError(SshError.of({ _tag: 'Refused', detail: `bind ${label}` }, host.name)));
            yield* Effect.forkScoped(server.run((inbound) => bridge(inbound, dial(host, connect))));
            return server.address;
        });
        const forward = Effect.fn('Ssh.forward')(function* (host: Host, spec: Forward) {
            yield* ensureMaster(host);
            if (spec._tag !== 'Local') {
                yield* Mux.proxy(...peer(host), hostTimeout(host));
                return yield* Effect.acquireRelease(Mux.forward(...peer(host), spec, hostTimeout(host)), () => Effect.ignore(Mux.cancel(...peer(host), spec, hostTimeout(host))));
            }
            const [listenOptions, label] = Match.valueTags(spec.bind, { HostPort: (at) => [{ host: Address.formatHost(at.host), port: at.port }, Address.formatHostPort(at)] as const, UnixPathAddress: (at) => [{ path: at.path }, at.path] as const });
            yield* serveBridge(host, listenOptions, label, spec.connect);
            return spec;
        }, Mux.scoped);
        const tunnel = Effect.fn('Ssh.tunnel')(function* (host: Host, connect: Address.HostPort | NetAddress.UnixPathAddress, bindHost: Address.HostInput = '127.0.0.1') {
            const parsedHost = yield* Effect.fromResult(Address.hostFromInput(bindHost).pipe(Result.mapError(SshError.of({ _tag: 'Refused', detail: 'invalid bind host' }, host.name))));
            const formattedHost = Address.formatHost(parsedHost);
            yield* ensureMaster(host);
            const address = yield* serveBridge(host, { host: formattedHost, port: 0 }, `${formattedHost}:0`, connect);
            return yield* extractBoundHostPort(address, host.name);
        }, Mux.scoped);
        const sftp = Effect.fn('Ssh.sftp')(function* (host: Host, options?: SftpOptions) {
            yield* ensureMaster(host);
            return yield* openSftp(...peer(host), { ...options, timeout: options?.timeout ?? hostTimeout(host) });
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
                const stdinOption = yield* resolveStdinOption(options.stdin);
                const stdoutOption = yield* resolveOutputOption('stdout', options.stdout);
                const stderrOption = yield* resolveOutputOption('stderr', options.stderr);
                const words = yield* buildRemoteWords(cmd, host.shell);
                const masterPid = yield* ensureMaster(host).pipe(Effect.mapError((error) => mapSpawnerError(error, cmd.command)));
                const stdinInput = StdinPlan.$match(stdinOption, { Ignore: () => undefined, Pipe: () => 'pipe' as const, Stream: ({ input }) => input });
                const hasCustomKill = options.killSignal !== undefined || options.forceKillAfter !== undefined;
                const session = yield* Mux.exec(...peer(host), words, { env: options.env, stdin: stdinInput, format: host.shell, closeSignal: !hasCustomKill, timeout: hostTimeout(host) }).pipe(Effect.mapError((error) => mapSpawnerError(error, cmd.command)));
                const base = yield* toChildProcessHandle(session, { pid: Option.getOrUndefined(masterPid) });
                if (hasCustomKill) {
                    yield* Effect.addFinalizer(() => Effect.ignore(base.kill({ killSignal: options.killSignal, forceKillAfter: options.forceKillAfter })));
                }
                const stdin = buildHandleStdin(base.stdin, session, stdinOption);
                const stdout = yield* applyOutputOption(base.stdout, stdoutOption);
                const stderr = yield* applyOutputOption(base.stderr, stderrOption);
                return stdin === base.stdin && stdout === base.stdout && stderr === base.stderr ? base : ChildProcessSpawner.makeHandle({ ...base, stdin, stdout, stderr, all: Stream.merge(stdout, stderr) });
            }, Mux.scoped);
            return ChildProcessSpawner.make((command) => (command._tag === 'StandardCommand' ? spawnStandard(command) : spawnPipeline(command, spawnStandard)));
        };
        const spawnerLayer = (host: Host) => Layer.succeed(ChildProcessSpawner.ChildProcessSpawner, remoteSpawner(host));
        const hostFacade = (host: Host): SshHostClient => ({
            host,
            configure: () => configure(host),
            status: () => status(host),
            info: (name: MuxInfoTarget) => info(host, name),
            stop: () => stop(host),
            terminate: () => terminate(host),
            dial: (target: Address.HostPort | NetAddress.UnixPathAddress) => dial(host, target),
            exec: <E = never, R = never>(words: Array.NonEmptyReadonlyArray<CommandLine.Word>, options?: ExecOptions<E, R>) => exec(host, words, options),
            shell: <E = never, R = never>(options?: ShellOptions<E, R>) => shell(host, options),
            run: <E = never, R = never>(words: Array.NonEmptyReadonlyArray<CommandLine.Word>, options?: RunOptions<E, R>) => runCommand(host, words, options),
            spawn: (words: Array.NonEmptyReadonlyArray<CommandLine.Word>, options?: ChildProcess.CommandOptions) => spawnLocal(host, words, options),
            copy: (direction: CopyDirection, source: string, target: string, timeout?: Duration.Input) => copy(host, direction, source, target, timeout),
            forward: (spec: Forward) => forward(host, spec),
            tunnel: (connect: Address.HostPort | NetAddress.UnixPathAddress, bindHost?: Address.HostInput) => tunnel(host, connect, bindHost),
            sftp: (options?: SftpOptions) => sftp(host, options),
            fileSystem: (options?: SftpOptions) => fileSystem(host, options),
            fileSystemLayer: (options?: SftpOptions) => fileSystemLayer(host, options),
            spawner: () => remoteSpawner(host),
            spawnerLayer: () => spawnerLayer(host),
        });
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
            copy,
            forward,
            tunnel,
            sftp,
            fileSystem,
            fileSystemLayer,
            spawner: remoteSpawner,
            spawnerLayer,
            host: hostFacade,
        };
    }),
}) {
    static readonly layer = (folder: string) => Layer.effect(this, this.make(folder));

    static readonly makeScoped = Effect.fn('Ssh.makeScoped')(function* (prefix?: string): Effect.fn.Return<SshService, Cause.IllegalArgumentError | PlatformError.PlatformError | Schema.SchemaError, ChildProcessSpawner.ChildProcessSpawner | FileSystem.FileSystem | Path.Path | Scope.Scope> {
        const safePrefix = yield* validateScopedPrefix(prefix ?? 'ssh-');
        const [fs, path] = yield* Effect.all([FileSystem.FileSystem, Path.Path]);
        const folder = yield* fs.makeTempDirectoryScoped({ directory: '/tmp', prefix: safePrefix });
        const ssh = yield* Ssh.make(folder);
        yield* Effect.addFinalizer(() => fs.readDirectory(folder).pipe(Effect.flatMap(Effect.forEach((name) => Mux.terminate(path.join(folder, name, 'control'), name, shutdownTimeout).pipe(Effect.ignore), { concurrency: 'unbounded', discard: true })), Effect.ignore));
        return ssh;
    });

    static readonly layerScoped = (prefix?: string) => Layer.effect(this, Ssh.makeScoped(prefix));
}

// --- [OPERATIONS] ----------------------------------------------------------------------

const hostTimeout = (host: Host) => Option.getOrUndefined(host.timeout);
const annotateHost = (host: Host) => Effect.annotateCurrentSpan(ATTR_SERVER_ADDRESS, host.name);
const decodeProcessSignal = Schema.decodeUnknownOption(ProcessSignal);
const decodePipeSource = Schema.decodeUnknownOption(PipeSource);
const toProcessSignal = (sshSignal: string): ChildProcess.Signal => {
    const [base = ''] = sshSignal.split('@');
    const upper = base.toUpperCase();
    return Option.getOrElse(decodeProcessSignal(upper.startsWith('SIG') ? upper : `SIG${upper}`), () => 'SIGTERM' as const);
};
const exitCodeFromStatus = (exitStatus: Effect.Effect<ChildProcessSpawner.ExitStatus, PlatformError.PlatformError>) =>
    Effect.flatMap(exitStatus, (status) => (status._tag === 'Exited' ? Effect.succeed(status.code) : Effect.fail(PlatformError.systemError({ _tag: 'Unknown', module: 'ChildProcessSpawner', method: 'exitCode', description: `Process interrupted due to receipt of signal: '${status.signal}'` }))));
const validateScopedPrefix = (prefix: string) => (prefix.includes('/') || prefix.includes('\\') || prefix.includes('..') ? Effect.fail(new Cause.IllegalArgumentError(`prefix: ${prefix} must not contain path separators or '..'`)) : Schema.decodeEffect(Host.fields.user)(prefix));
const masterAttempts = (host: Host, path: Path.Path, root: string) => {
    const commands = host.masterCommands(path, root);
    const preferredTimeouts = host.route._tag === 'Direct' ? host.route.preferred.map(({ timeout }) => timeout) : [];
    const fallbackTimeout = hostTimeout(host);
    return commands.map((words, index) => ({ words, timeout: preferredTimeouts[index] ?? fallbackTimeout }));
};
const extractBoundHostPort = (bound: NetAddress.SocketAddress, subject: string): Effect.Effect<Address.HostPort, SshError> =>
    bound._tag === 'UnixPathAddress' ? SshError.of({ _tag: 'Protocol', detail: 'expected inet bound address' }, subject)() : Effect.fromResult(Address.hostPort(bound.address, bound.port).pipe(Result.mapError(SshError.of({ _tag: 'Protocol', detail: 'invalid bound socket address' }, subject))));
const mapSpawnerError = (error: unknown, command: string): PlatformError.PlatformError =>
    Match.value(error).pipe(
        Match.when(PlatformError.isPlatformError, (err) => err),
        Match.when(Schema.is(SshError), (err) => err.toPlatformError('ChildProcessSpawner', 'spawn', command)),
        Match.when(Cause.isIllegalArgumentError, (err) => PlatformError.badArgument({ module: 'ChildProcessSpawner', method: 'spawn', description: err.message, cause: err })),
        Match.when(Predicate.isTagged('CommandLineError'), (err) => PlatformError.badArgument({ module: 'ChildProcessSpawner', method: 'spawn', description: Error.isError(err) ? err.message : 'invalid command line', cause: err })),
        Match.orElse((err) => PlatformError.systemError({ _tag: 'Unknown', module: 'ChildProcessSpawner', method: 'spawn', pathOrDescriptor: command, cause: err })),
    );
const toChildProcessHandle = Effect.fnUntraced(function* (session: Effect.Success<ReturnType<typeof Mux.exec<PlatformError.PlatformError, never>>>, options?: { readonly pid?: number | undefined }) {
    const settled = Deferred.makeUnsafe<ChildProcessSpawner.ExitStatus, PlatformError.PlatformError>();
    yield* Effect.exit(session.exit).pipe(
        Effect.flatMap((outcome) => {
            if (Exit.isSuccess(outcome)) {
                return Deferred.succeed(settled, { _tag: 'Exited', code: ChildProcessSpawner.ExitCode(outcome.value) });
            }
            const found = Cause.findError(outcome.cause);
            if (Result.isFailure(found)) {
                return Deferred.failCause(settled, found.failure);
            }
            const error = found.success;
            if (PlatformError.isPlatformError(error)) {
                return Deferred.fail(settled, error);
            }
            return error.reason._tag === 'Signal' ? Deferred.succeed(settled, { _tag: 'Signaled', signal: toProcessSignal(error.reason.signal) }) : Deferred.fail(settled, error.toPlatformError('ChildProcessSpawner', 'exitStatus'));
        }),
        Effect.forkScoped,
    );
    const exitStatus = Deferred.await(settled);
    const stdout = Stream.mapError(session.stdout, (error) => error.toPlatformError('ChildProcessSpawner', 'stdout'));
    const stderr = Stream.mapError(session.stderr, (error) => error.toPlatformError('ChildProcessSpawner', 'stderr'));
    return ChildProcessSpawner.makeHandle({
        pid: ChildProcessSpawner.ProcessId(options?.pid ?? 0),
        exitCode: exitCodeFromStatus(exitStatus),
        exitStatus,
        isRunning: Effect.flatMap(Deferred.isDone(settled), (done) => (done ? Effect.as(exitStatus, false) : Effect.succeed(true))),
        kill: Effect.fnUntraced(function* (killOptions) {
            if (Deferred.isDoneUnsafe(settled)) {
                return;
            }
            yield* session.signal(killOptions?.killSignal ?? 'SIGTERM').pipe(Effect.mapError((error) => error.toPlatformError('ChildProcessSpawner', 'kill')));
            if (killOptions?.forceKillAfter !== undefined && Option.isNone(yield* Effect.timeoutOption(Effect.exit(exitStatus), killOptions.forceKillAfter))) {
                yield* Effect.ignore(session.signal('SIGKILL'));
            }
        }),
        stdin: Sink.mapError(session.stdin, (error) => error.toPlatformError('ChildProcessSpawner', 'stdin')),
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
        onNone: () => Effect.void,
        onSome: ([key]) => PlatformError.badArgument({ module: 'ChildProcessSpawner', method: 'spawn', description: key.includes('\0') ? 'environment variable name contains NUL character' : `environment variable ${key} contains NUL character` }),
    });
};
const isStdinConfig = (value: ChildProcess.CommandOptions['stdin']): value is ChildProcess.StdinConfig => Predicate.isObject(value) && !Stream.isStream(value);
const isOutputConfig = (value: ChildProcess.CommandOptions['stdout']): value is ChildProcess.StdoutConfig => Predicate.isObject(value) && !Sink.isSink(value);
const resolveStdinOption = (stdin: ChildProcess.CommandOptions['stdin']): Effect.Effect<StdinPlan, PlatformError.PlatformError> => {
    const config = isStdinConfig(stdin) ? stdin : { stream: stdin ?? 'pipe', endOnDone: true };
    const input = config.stream;
    const endOnDone = config.endOnDone !== false;
    return Match.value(input).pipe(
        Match.when(Predicate.isNumber, () => Effect.fail(PlatformError.badArgument({ module: 'ChildProcessSpawner', method: 'spawn', description: 'SSH spawner does not support numeric stdin descriptors' }))),
        Match.literals({
            ignore: () => Effect.succeed(StdinPlan.Ignore()),
            pipe: () => Effect.succeed(StdinPlan.Pipe({ endOnDone })),
        }),
        Match.when(Predicate.isString, (mode) => Effect.fail(PlatformError.badArgument({ module: 'ChildProcessSpawner', method: 'spawn', description: `SSH spawner does not support stdin mode '${mode}'` }))),
        Match.orElse((stream) => Effect.succeed(StdinPlan.Stream({ input: endOnDone ? stream : Stream.concat(stream, Stream.never), endOnDone }))),
    );
};
const resolveOutputOption = (name: 'stdout' | 'stderr', output: ChildProcess.CommandOptions['stdout']): Effect.Effect<OutputPlan, PlatformError.PlatformError> => {
    const value = (isOutputConfig(output) ? output.stream : output) ?? 'pipe';
    return Match.value(value).pipe(
        Match.when(Predicate.isNumber, () => Effect.fail(PlatformError.badArgument({ module: 'ChildProcessSpawner', method: 'spawn', description: `SSH spawner does not support numeric ${name} descriptors` }))),
        Match.literals({
            pipe: () => Effect.succeed(OutputPlan.Pipe()),
            ignore: () => Effect.succeed(OutputPlan.Ignore()),
        }),
        Match.when(Predicate.isString, (mode) => Effect.fail(PlatformError.badArgument({ module: 'ChildProcessSpawner', method: 'spawn', description: `SSH spawner does not support ${name} mode '${mode}'` }))),
        Match.orElse((sink) => Effect.succeed(OutputPlan.Sink({ sink }))),
    );
};
const buildHandleStdin = (baseStdin: ChildProcessSpawner.ChildProcessHandle['stdin'], session: { readonly write: (bytes: Uint8Array) => Effect.Effect<void, SshError> }, stdinOption: StdinPlan) =>
    StdinPlan.$match(stdinOption, {
        Ignore: () => Sink.drain,
        Pipe: ({ endOnDone }) => (endOnDone ? baseStdin : Sink.forEach((chunk: Uint8Array) => session.write(chunk).pipe(Effect.mapError((error) => error.toPlatformError('ChildProcessSpawner', 'stdin'))))),
        Stream: ({ endOnDone }) => (endOnDone ? baseStdin : Sink.forEach((chunk: Uint8Array) => session.write(chunk).pipe(Effect.mapError((error) => error.toPlatformError('ChildProcessSpawner', 'stdin'))))),
    });
const applyOutputOption = (raw: Stream.Stream<Uint8Array, PlatformError.PlatformError>, option: OutputPlan) =>
    OutputPlan.$match(option, {
        Pipe: () => Effect.succeed(raw),
        Ignore: () => raw.pipe(Stream.runDrain, Effect.ignore, Effect.forkScoped, Effect.as(Stream.empty)),
        Sink: ({ sink }) => Effect.succeed(Stream.transduce(raw, sink)),
    });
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
    return Option.match(decodePipeSource(from), {
        onSome: Effect.succeed,
        onNone: () => PlatformError.badArgument({ module: 'ChildProcessSpawner', method: 'spawn', description: `SSH spawner does not support piping from ${from}` }),
    });
};
const hasOutputSink = (output: ChildProcess.CommandOptions['stdout']) => Sink.isSink(isOutputConfig(output) ? output.stream : output);
const spawnPipeline = Effect.fnUntraced(function* (command: ChildProcess.PipedCommand, spawnStandard: (cmd: ChildProcess.StandardCommand) => Effect.Effect<ChildProcessSpawner.ChildProcessHandle, PlatformError.PlatformError, Scope.Scope>) {
    const { commands, pipeOptions } = flattenCommand(command);
    const sources = yield* Effect.forEach(pipeOptions, validatePipeOption);
    const failure = Deferred.makeUnsafe<never, PlatformError.PlatformError>();
    const [firstCommand, ...restCommands] = commands;
    const firstHandle = yield* spawnStandard(firstCommand);
    const drainUnforwarded = (stream: Stream.Stream<Uint8Array, PlatformError.PlatformError>, hadSink: boolean): Effect.Effect<Option.Option<Fiber.Fiber<void>>, never, Scope.Scope> =>
        hadSink
            ? stream.pipe(
                  Stream.runDrain,
                  Effect.catch((error) => Deferred.fail(failure, error)),
                  Effect.asVoid,
                  Effect.forkScoped,
                  Effect.asSome,
              )
            : stream.pipe(Stream.runDrain, Effect.ignore, Effect.forkScoped, Effect.as(Option.none()));
    const stages = Array.zip(restCommands, sources).map(([next, from], index) => ({ next, from, prevCommand: commands[index] ?? firstCommand }));
    const { handles, feeders } = yield* Effect.reduce(
        stages,
        () => ({ handles: Array.make(firstHandle) as readonly ChildProcessSpawner.ChildProcessHandle[], feeders: [] as readonly Fiber.Fiber<void>[] }),
        Effect.fnUntraced(function* (acc, { next, from, prevCommand }) {
            const prev = acc.handles.at(-1) ?? firstHandle;
            yield* prev.exitStatus.pipe(
                Effect.catch((error) => Deferred.fail(failure, error)),
                Effect.asVoid,
                Effect.forkScoped,
            );
            const other = from === 'stdout' ? 'stderr' : 'stdout';
            const feeder = from === 'all' ? Option.none() : yield* drainUnforwarded(prev[other], hasOutputSink(prevCommand.options[other]));
            const stdinOverrides = isStdinConfig(next.options.stdin) ? next.options.stdin : {};
            const nextHandle = yield* spawnStandard(ChildProcess.make(next.command, next.args, { ...next.options, stdin: { ...stdinOverrides, stream: prev[from] } }));
            return {
                handles: [...acc.handles, nextHandle],
                feeders: Option.isSome(feeder) ? [...acc.feeders, feeder.value] : acc.feeders,
            };
        }),
    );
    const lastHandle = handles.at(-1) ?? firstHandle;
    const exitStatus = Effect.raceFirst(
        Deferred.await(failure),
        lastHandle.exitStatus.pipe(
            Effect.tap(() => Fiber.awaitAll(feeders)),
            Effect.filterOrElse(
                () => !Deferred.isDoneUnsafe(failure),
                () => Deferred.await(failure),
            ),
        ),
    );
    const kill = (killOptions?: ChildProcess.KillOptions) => Effect.forEach(handles.toReversed(), (handle) => Effect.ignore(handle.kill(killOptions)), { discard: true });
    const unref = Effect.map(
        Effect.forEach(handles, (handle) => handle.unref),
        (rerefs) => Effect.forEach(rerefs.toReversed(), (reref) => reref, { discard: true }),
    );
    return ChildProcessSpawner.makeHandle({ ...lastHandle, exitStatus, exitCode: exitStatus.pipe(exitCodeFromStatus), stdin: firstHandle.stdin, kill, unref });
}, Mux.scoped);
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
                    Effect.flatMap((writer) => Effect.forever(Effect.flatMap(pull, writer.writeAll))),
                    Effect.scoped,
                    Effect.catchReason('SocketError', 'SocketCloseError', (reason, error) => (reason.code === 1000 ? Effect.void : Effect.fail(error))),
                ),
            { concurrency: 'unbounded', discard: true },
        );
    },
    Effect.scoped,
    Effect.ignore({ log: 'Warn' }),
);

// --- [EXPORTS] -------------------------------------------------------------------------

export { Ssh };
