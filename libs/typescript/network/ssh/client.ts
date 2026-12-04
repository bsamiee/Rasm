import { flattenCommand } from '@effect/platform-node/NodeChildProcessSpawner';
import { make as listen } from '@effect/platform-node/NodeSocketServer';
import { ATTR_SERVER_ADDRESS } from '@opentelemetry/semantic-conventions';
import { ExitError } from '@rasm/process/error';
import { run } from '@rasm/process/run';
import { spawn } from '@rasm/process/spawn';
import { Array, Cause, Context, Deferred, Duration, Effect, Equal, Exit, Fiber, FileSystem, Layer, Match, Option, Path, PlatformError, Predicate, Record, Redacted, Result, Schema, Scope, Semaphore, Sink, Stream } from 'effect';
import { Host as Address, type NetAddress } from 'effect/net';
import { ChildProcess, ChildProcessSpawner, CommandLine } from 'effect/process';
import { Socket } from 'effect/socket';
import { SshError } from '#/error';
import type { Forward } from '#/forward';
import { Host } from '#/host';
import { Mux } from '#/mux';
import { Sftp } from '#/sftp';

// --- [TYPES] ---------------------------------------------------------------------------

type CopyDirection = 'upload' | 'download';
type ExecOptions<E, R> = Omit<NonNullable<Parameters<typeof Mux.exec<E, R>>[3]>, 'format'>;
type ShellOptions<E, R> = Parameters<typeof Mux.shell<E, R>>[2];
type RunOptions<E, R> = Readonly<{
    env?: ChildProcess.CommandOptions['env'];
    stdin?: Stream.Stream<Uint8Array, E, R> | undefined;
    timeout?: Duration.Input | undefined;
}>;
type SftpOptions = Parameters<typeof Sftp.open>[2];
type MuxInfoTarget = Parameters<typeof Mux.info>[2];
type ResolvedStdin = Readonly<{
    mode: 'pipe' | 'ignore' | 'stream';
    input: 'pipe' | Stream.Stream<Uint8Array, PlatformError.PlatformError> | undefined;
    endOnDone: boolean;
}>;
type ResolvedOutput = 'pipe' | 'ignore' | Sink.Sink<Uint8Array, Uint8Array, never, PlatformError.PlatformError>;

// --- [CONSTANTS] -----------------------------------------------------------------------

const posixEnv = { SHELL: undefined };
const shutdownTimeout = Duration.seconds(5);
const powerShellBinPattern = /(?:^|[/\\])(?:pwsh|powershell)(?:\.exe)?$/iu;

// --- [SERVICES] ------------------------------------------------------------------------

class Ssh extends Context.Service<Ssh>()('@rasm/ssh/client/Ssh', {
    make: Effect.fnUntraced(function* (folder: string) {
        const [spawner, fs, path, root] = yield* Effect.all([ChildProcessSpawner.ChildProcessSpawner, FileSystem.FileSystem, Path.Path, Schema.decodeEffect(Host.fields.user)(folder)]);
        const local = Effect.provideService(ChildProcessSpawner.ChildProcessSpawner, spawner);
        const provideFs = <A, E, R>(effect: Effect.Effect<A, E, R>) => effect.pipe(Effect.provideService(FileSystem.FileSystem, fs), Effect.provideService(Path.Path, path));
        const peer = (host: Host) => [host.controlPath(path, root), host.name] as const;
        const locks = new Map<string, Semaphore.Semaphore>();
        const configured = new Map<string, Host>();
        const lockFor = (name: string) => {
            const existing = locks.get(name);
            if (existing !== undefined) {
                return existing;
            }
            const created = Semaphore.makeUnsafe(1);
            locks.set(name, created);
            return created;
        };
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
        const ensureConfig = (host: Host) => annotateHost(host).pipe(Effect.andThen(lockFor(host.name).withPermits(1)(writeConfigUnlocked(host))));
        const ensureMaster = (host: Host) =>
            annotateHost(host).pipe(
                Effect.andThen(
                    lockFor(host.name).withPermits(1)(
                        Effect.gen(function* () {
                            const previous = configured.get(host.name);
                            const changed = previous !== undefined && !Equal.equals(previous, host);
                            if (changed) {
                                yield* Effect.ignore(Mux.terminate(...peer(host), shutdownTimeout));
                            }
                            yield* writeConfigUnlocked(host);
                            const alive = yield* Mux.check(...peer(host), hostTimeout(host));
                            if (Option.isSome(alive)) {
                                return alive;
                            }
                            const attempts = masterAttempts(host, path, root);
                            yield* Effect.firstSuccessOf(attempts.map(({ words, timeout }) => local(run(words, { within: timeout, env: posixEnv })))).pipe(
                                Effect.catchTags({
                                    ExitError: (exit) => SshError.of({ _tag: 'Unreachable', output: exit.stderr }, host.name)(exit),
                                    TimeoutError: SshError.of({ _tag: 'Unreachable' }, host.name),
                                }),
                            );
                            return yield* Mux.check(...peer(host), hostTimeout(host));
                        }),
                    ),
                ),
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
            yield* Mux.stop(...peer(host), hostTimeout(host));
        });
        const terminate = Effect.fn('Ssh.terminate')(function* (host: Host) {
            yield* annotateHost(host);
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
            const env = { ...options?.env, ...posixEnv };
            const sendEnv = Record.keys(Record.filter(env, Predicate.isNotUndefined));
            const argv = yield* Effect.fromResult(host.command(path, root, words, sendEnv));
            yield* Array.isReadonlyArrayNonEmpty(sendEnv) ? ensureConfig(host) : ensureMaster(host);
            return yield* local(spawn(argv, { ...options, env }));
        });
        const copy = Effect.fn('Ssh.copy')(function* (host: Host, direction: CopyDirection, source: string, target: string, timeout?: Duration.Input) {
            const transfer = ensureMaster(host).pipe(
                Effect.andThen(Sftp.open(...peer(host), { timeout: hostTimeout(host) })),
                Effect.flatMap((session) => (direction === 'upload' ? session.upload(source, target) : session.download(source, target))),
                Effect.scoped,
                provideFs,
            );
            if (timeout === undefined) {
                yield* transfer;
                return;
            }
            yield* transfer.pipe(Effect.timeout(timeout), Effect.catchTag('TimeoutError', SshError.of({ _tag: 'Unreachable' }, host.name)));
        });
        const forward = Effect.fn('Ssh.forward')(function* (host: Host, spec: Forward) {
            yield* ensureMaster(host);
            if (spec._tag !== 'Local') {
                yield* Mux.proxy(...peer(host), hostTimeout(host));
                return yield* Effect.acquireRelease(Mux.forward(...peer(host), spec, hostTimeout(host)), () => Effect.ignore(Mux.cancel(...peer(host), spec, hostTimeout(host))));
            }
            const [listenOptions, label] = Match.valueTags(spec.bind, { HostPort: (at) => [{ host: Address.formatHost(at.host), port: at.port }, Address.formatHostPort(at)] as const, UnixPathAddress: (at) => [{ path: at.path }, at.path] as const });
            const server = yield* listen({ ...listenOptions, allowHalfOpen: true }).pipe(Effect.mapError(SshError.of({ _tag: 'Refused', detail: `bind ${label}` }, host.name)));
            yield* Effect.forkScoped(server.run((inbound) => bridge(inbound, dial(host, spec.connect))));
            return spec;
        }, acquireScoped);
        const tunnel = Effect.fn('Ssh.tunnel')(function* (host: Host, connect: Address.HostPort | NetAddress.UnixPathAddress, bindHost: Address.HostInput = '127.0.0.1') {
            const parsedHost = yield* Effect.fromResult(Address.hostFromInput(bindHost).pipe(Result.mapError(SshError.of({ _tag: 'Refused', detail: 'invalid bind host' }, host.name))));
            const formattedHost = Address.formatHost(parsedHost);
            yield* ensureMaster(host);
            const server = yield* listen({ host: formattedHost, port: 0, allowHalfOpen: true }).pipe(Effect.mapError(SshError.of({ _tag: 'Refused', detail: `bind ${formattedHost}:0` }, host.name)));
            const bound = yield* extractBoundHostPort(server.address, host.name);
            yield* Effect.forkScoped(server.run((inbound) => bridge(inbound, dial(host, connect))));
            return bound;
        }, acquireScoped);
        const openSftp = Effect.fn('Ssh.sftp')(function* (host: Host, options?: SftpOptions) {
            yield* ensureMaster(host);
            return yield* Sftp.open(...peer(host), { ...options, timeout: options?.timeout ?? hostTimeout(host) });
        });
        const fileSystem = Effect.fn('Ssh.fileSystem')(function* (host: Host, options?: SftpOptions) {
            return (yield* openSftp(host, options)).toFileSystem();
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
                const session = yield* Mux.exec(...peer(host), words, { env: options.env, stdin: stdinOption.input, format: host.shell, timeout: hostTimeout(host) }).pipe(Effect.mapError((error) => mapSpawnerError(error, cmd.command)));
                const base = yield* Mux.toChildProcessHandle(session, { pid: Option.getOrUndefined(masterPid) });
                if (options.killSignal !== undefined || options.forceKillAfter !== undefined) {
                    yield* Effect.addFinalizer(() => Effect.ignore(base.kill({ killSignal: options.killSignal, forceKillAfter: options.forceKillAfter })));
                }
                const stdin = buildHandleStdin(base.stdin, session, stdinOption);
                const stdout = yield* applyOutputOption(base.stdout, stdoutOption);
                const stderr = yield* applyOutputOption(base.stderr, stderrOption);
                if (stdin === base.stdin && stdout === base.stdout && stderr === base.stderr) {
                    return base;
                }
                return ChildProcessSpawner.makeHandle({ ...base, stdin, stdout, stderr, all: Stream.merge(stdout, stderr) });
            }, acquireScoped);
            const spawnCommand = (command: ChildProcess.Command): Effect.Effect<ChildProcessSpawner.ChildProcessHandle, PlatformError.PlatformError, Scope.Scope> => (command._tag === 'StandardCommand' ? spawnStandard(command) : spawnPipeline(command, spawnStandard));
            return ChildProcessSpawner.make(spawnCommand);
        };
        const spawnerLayer = (host: Host) => Layer.succeed(ChildProcessSpawner.ChildProcessSpawner, remoteSpawner(host));
        const hostFacade = (host: Host) => ({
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
            sftp: (options?: SftpOptions) => openSftp(host, options),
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
            sftp: openSftp,
            fileSystem,
            fileSystemLayer,
            spawner: remoteSpawner,
            spawnerLayer,
            host: hostFacade,
        };
    }),
}) {
    static readonly layer = (folder: string) => Layer.effect(this, this.make(folder));

    static readonly makeScoped = Effect.fn('Ssh.makeScoped')(function* (prefix?: string) {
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

const acquireScoped = Effect.fnUntraced(function* <A, E, R>(effect: Effect.Effect<A, E, R | Scope.Scope>) {
    const scope = yield* Scope.fork(yield* Effect.scope);
    return yield* Scope.provide(effect, scope).pipe(Effect.onError((cause) => Scope.close(scope, Exit.failCause(cause))));
});
const hostTimeout = (host: Host) => Option.getOrUndefined(host.timeout);
const annotateHost = (host: Host) => Effect.annotateCurrentSpan(ATTR_SERVER_ADDRESS, host.name);
const validateScopedPrefix = (prefix: string) => {
    if (prefix.includes('/') || prefix.includes('\\') || prefix.includes('..')) {
        return Effect.fail(new Cause.IllegalArgumentError(`prefix: ${prefix} must not contain path separators or '..'`));
    }
    return Schema.decodeEffect(Host.fields.user)(prefix);
};
const masterAttempts = (host: Host, path: Path.Path, root: string) => {
    const commands = host.masterCommands(path, root);
    const preferredTimeouts = host.route._tag === 'Direct' ? host.route.preferred.map(({ timeout }) => timeout) : [];
    const fallbackTimeout = hostTimeout(host);
    return commands.map((words, index) => ({ words, timeout: preferredTimeouts[index] ?? fallbackTimeout }));
};
const extractBoundHostPort = (bound: NetAddress.SocketAddress, subject: string): Effect.Effect<Address.HostPort, SshError> => {
    if (bound._tag === 'UnixPathAddress') {
        return SshError.of({ _tag: 'Protocol', detail: 'expected inet bound address' }, subject)();
    }
    return Effect.fromResult(Address.hostPort(bound.address, bound.port).pipe(Result.mapError(SshError.of({ _tag: 'Protocol', detail: 'invalid bound socket address' }, subject))));
};
const mapSpawnerError = (error: unknown, command: string): PlatformError.PlatformError => {
    if (PlatformError.isPlatformError(error)) {
        return error;
    }
    if (Schema.is(SshError)(error)) {
        return error.toPlatformError('ChildProcessSpawner', 'spawn', command);
    }
    if (Cause.isIllegalArgumentError(error)) {
        return PlatformError.badArgument({ module: 'ChildProcessSpawner', method: 'spawn', description: error.message, cause: error });
    }
    if (Predicate.isTagged(error, 'CommandLineError')) {
        return PlatformError.badArgument({ module: 'ChildProcessSpawner', method: 'spawn', description: Error.isError(error) ? error.message : 'invalid command line', cause: error });
    }
    return PlatformError.systemError({ _tag: 'Unknown', module: 'ChildProcessSpawner', method: 'spawn', pathOrDescriptor: command, cause: error });
};
const validateEnv = (env: ChildProcess.CommandOptions['env']): Effect.Effect<void, PlatformError.PlatformError> => {
    if (env === undefined) {
        return Effect.void;
    }
    for (const [key, raw] of Record.toEntries(env)) {
        if (key.includes('\0')) {
            return PlatformError.badArgument({ module: 'ChildProcessSpawner', method: 'spawn', description: 'environment variable name contains NUL character' });
        }
        if (raw !== undefined) {
            const value = Redacted.isRedacted(raw) ? Redacted.value(raw) : raw;
            if (value.includes('\0')) {
                return PlatformError.badArgument({ module: 'ChildProcessSpawner', method: 'spawn', description: `environment variable ${key} contains NUL character` });
            }
        }
    }
    return Effect.void;
};
const isStdinConfig = (value: ChildProcess.CommandOptions['stdin']): value is ChildProcess.StdinConfig => typeof value === 'object' && !Stream.isStream(value);
const isOutputConfig = (value: ChildProcess.CommandOptions['stdout']): value is ChildProcess.StdoutConfig => typeof value === 'object' && !Sink.isSink(value);
const resolveStdinOption = (stdin: ChildProcess.CommandOptions['stdin']): Effect.Effect<ResolvedStdin, PlatformError.PlatformError> => {
    const config = isStdinConfig(stdin) ? stdin : { stream: stdin ?? 'pipe', endOnDone: true };
    const input = config.stream;
    const endOnDone = config.endOnDone !== false;
    if (Predicate.isNumber(input)) {
        return PlatformError.badArgument({ module: 'ChildProcessSpawner', method: 'spawn', description: 'SSH spawner does not support numeric stdin descriptors' });
    }
    if (Predicate.isString(input)) {
        if (input === 'ignore') {
            return Effect.succeed({ mode: 'ignore', input: undefined, endOnDone: true });
        }
        if (input === 'pipe') {
            return Effect.succeed({ mode: 'pipe', input: 'pipe', endOnDone });
        }
        return PlatformError.badArgument({ module: 'ChildProcessSpawner', method: 'spawn', description: `SSH spawner does not support stdin mode '${input}'` });
    }
    return Effect.succeed({ mode: 'stream', input: endOnDone ? input : Stream.concat(input, Stream.never), endOnDone });
};
const resolveOutputOption = (name: 'stdout' | 'stderr', output: ChildProcess.CommandOptions['stdout']): Effect.Effect<ResolvedOutput, PlatformError.PlatformError> => {
    const value = isOutputConfig(output) ? output.stream : output;
    if (Predicate.isNumber(value)) {
        return PlatformError.badArgument({ module: 'ChildProcessSpawner', method: 'spawn', description: `SSH spawner does not support numeric ${name} descriptors` });
    }
    if (value === undefined || value === 'pipe') {
        return Effect.succeed('pipe');
    }
    if (value === 'ignore') {
        return Effect.succeed('ignore');
    }
    if (Predicate.isString(value)) {
        return PlatformError.badArgument({ module: 'ChildProcessSpawner', method: 'spawn', description: `SSH spawner does not support ${name} mode '${value}'` });
    }
    return Effect.succeed(value);
};
const buildHandleStdin = (baseStdin: ChildProcessSpawner.ChildProcessHandle['stdin'], session: { readonly write: (bytes: Uint8Array) => Effect.Effect<void, SshError> }, stdinOption: ResolvedStdin) => {
    if (stdinOption.mode === 'ignore') {
        return Sink.drain;
    }
    if (!stdinOption.endOnDone) {
        return Sink.forEach((chunk: Uint8Array) => session.write(chunk).pipe(Effect.mapError((error) => error.toPlatformError('ChildProcessSpawner', 'stdin'))));
    }
    return baseStdin;
};
const applyOutputOption = Effect.fnUntraced(function* (raw: Stream.Stream<Uint8Array, PlatformError.PlatformError>, option: ResolvedOutput) {
    if (option === 'ignore') {
        yield* raw.pipe(Stream.runDrain, Effect.ignore, Effect.forkScoped);
        return Stream.empty;
    }
    return option === 'pipe' ? raw : Stream.transduce(raw, option);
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
        if (!hasShell) {
            return Effect.succeed(Array.make(command, ...args));
        }
        return Effect.succeed(Array.make(shellBin, usePowerShell ? '-Command' : '-c', command));
    }
    const quoteFormat: CommandLine.Format = usePowerShell ? 'powershell' : 'posix';
    const quotedCwd = CommandLine.quote(options.cwd, { format: quoteFormat });
    if (Result.isFailure(quotedCwd)) {
        return PlatformError.badArgument({ module: 'ChildProcessSpawner', method: 'spawn', description: quotedCwd.failure.message, cause: quotedCwd.failure });
    }
    if (usePowerShell) {
        const joined = hasShell ? Result.succeed(command) : CommandLine.join(Array.make(command, ...args), { format: 'powershell' });
        return Result.isFailure(joined) ? PlatformError.badArgument({ module: 'ChildProcessSpawner', method: 'spawn', description: joined.failure.message, cause: joined.failure }) : Effect.succeed(Array.make(shellBin, '-Command', `Set-Location -LiteralPath ${quotedCwd.success} -ErrorAction Stop; ${joined.success}`));
    }
    if (hasShell) {
        return Effect.succeed(Array.make(shellBin, '-c', `cd -- ${quotedCwd.success} || exit $?\n${command}`));
    }
    const joined = CommandLine.join(Array.make(command, ...args), { format: 'posix' });
    return Result.isFailure(joined) ? PlatformError.badArgument({ module: 'ChildProcessSpawner', method: 'spawn', description: joined.failure.message, cause: joined.failure }) : Effect.succeed(Array.make('sh', '-c', `cd -- ${quotedCwd.success} || exit $?\nexec ${joined.success}`));
};
const validatePipeOption = (pipeOption: ChildProcess.PipeOptions): Effect.Effect<'stdout' | 'stderr' | 'all', PlatformError.PlatformError> => {
    const target = pipeOption.to ?? 'stdin';
    if (target !== 'stdin') {
        return PlatformError.badArgument({ module: 'ChildProcessSpawner', method: 'spawn', description: `SSH spawner does not support piping to ${target}` });
    }
    const from = pipeOption.from ?? 'stdout';
    if (from === 'stdout' || from === 'stderr' || from === 'all') {
        return Effect.succeed(from);
    }
    return PlatformError.badArgument({ module: 'ChildProcessSpawner', method: 'spawn', description: `SSH spawner does not support piping from ${from}` });
};
const hasOutputSink = (output: ChildProcess.CommandOptions['stdout']) => {
    const value = isOutputConfig(output) ? output.stream : output;
    return Sink.isSink(value);
};
const spawnPipeline = Effect.fnUntraced(function* (command: ChildProcess.PipedCommand, spawnStandard: (cmd: ChildProcess.StandardCommand) => Effect.Effect<ChildProcessSpawner.ChildProcessHandle, PlatformError.PlatformError, Scope.Scope>) {
    const { commands, pipeOptions } = flattenCommand(command);
    const sources = yield* Effect.forEach(pipeOptions, validatePipeOption);
    const failure = yield* Deferred.make<never, PlatformError.PlatformError>();
    const feeders: Fiber.Fiber<void>[] = [];
    const [firstCommand, ...restCommands] = commands;
    const firstHandle = yield* spawnStandard(firstCommand);
    const handles: ChildProcessSpawner.ChildProcessHandle[] = [firstHandle];
    const watchStageFailure = (handle: ChildProcessSpawner.ChildProcessHandle) =>
        handle.exitStatus.pipe(
            Effect.catch((error) => Deferred.fail(failure, error)),
            Effect.asVoid,
            Effect.forkScoped,
        );
    const drainUnforwarded = (stream: Stream.Stream<Uint8Array, PlatformError.PlatformError>, hadSink: boolean) =>
        hadSink
            ? stream.pipe(
                  Stream.runDrain,
                  Effect.catch((error) => Deferred.fail(failure, error)),
                  Effect.asVoid,
                  Effect.forkScoped,
                  Effect.tap((fiber) => Effect.sync(() => feeders.push(fiber))),
              )
            : stream.pipe(Stream.runDrain, Effect.ignore, Effect.forkScoped);
    for (let index = 0; index < restCommands.length; index += 1) {
        const next = restCommands[index];
        const prevCommand = commands[index];
        const prev = handles[index];
        const from = sources[index] ?? 'stdout';
        if (next === undefined || prevCommand === undefined || prev === undefined) {
            break;
        }
        yield* watchStageFailure(prev);
        const sourceStream = Match.value(from).pipe(
            Match.when('stderr', () => prev.stderr),
            Match.when('all', () => prev.all),
            Match.when('stdout', () => prev.stdout),
            Match.exhaustive,
        );
        if (from === 'stdout') {
            yield* drainUnforwarded(prev.stderr, hasOutputSink(prevCommand.options.stderr));
        } else if (from === 'stderr') {
            yield* drainUnforwarded(prev.stdout, hasOutputSink(prevCommand.options.stdout));
        }
        const stdinOverrides = isStdinConfig(next.options.stdin) ? next.options.stdin : {};
        const stageCommand = ChildProcess.make(next.command, next.args, { ...next.options, stdin: { ...stdinOverrides, stream: sourceStream } });
        handles.push(yield* spawnStandard(stageCommand));
    }
    const lastHandle = handles.at(-1) ?? firstHandle;
    const exitStatus = Effect.raceFirst(
        Deferred.await(failure),
        lastHandle.exitStatus.pipe(
            Effect.tap(() => Effect.forEach(feeders, Fiber.join, { discard: true })),
            Effect.flatMap((status) => Effect.flatMap(Deferred.poll(failure), (failed) => (Option.isSome(failed) ? failed.value : Effect.succeed(status)))),
        ),
    );
    const exitCode = Effect.flatMap(exitStatus, (status) => (status._tag === 'Exited' ? Effect.succeed(status.code) : Effect.fail(PlatformError.systemError({ _tag: 'Unknown', module: 'ChildProcessSpawner', method: 'exitCode', description: `Process interrupted due to receipt of signal: '${status.signal}'` }))));
    const kill = (killOptions?: ChildProcess.KillOptions) => Effect.forEach(handles.toReversed(), (handle) => Effect.ignore(handle.kill(killOptions)), { discard: true });
    const unref = Effect.map(
        Effect.forEach(handles, (handle) => handle.unref),
        (rerefs) => Effect.forEach(rerefs.toReversed(), (reref) => reref, { discard: true }),
    );
    return ChildProcessSpawner.makeHandle({ ...lastHandle, exitStatus, exitCode, stdin: firstHandle.stdin, kill, unref });
}, acquireScoped);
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
                    Effect.catchIf(
                        (error) => Socket.isSocketError(error) && error.reason._tag === 'SocketCloseError' && error.reason.code === 1000,
                        () => Effect.void,
                    ),
                ),
            { concurrency: 'unbounded', discard: true },
        );
    },
    Effect.scoped,
    Effect.ignore({ log: 'Warn' }),
);

// --- [EXPORTS] -------------------------------------------------------------------------

export { Ssh };
