import * as NodeSocketServer from '@effect/platform-node/NodeSocketServer';
import { ATTR_SERVER_ADDRESS } from '@opentelemetry/semantic-conventions';
import { ExitError } from '@rasm/process/errors';
import { run } from '@rasm/process/run';
import { spawn } from '@rasm/process/spawn';
import { Array, Cause, Context, Duration, Effect, Equal, FileSystem, Function, Layer, Option, PartitionedSemaphore, Path, type PlatformError, Predicate, Record, Result, Schema, type Scope, Stream, TxHashMap } from 'effect';
import * as Net from 'effect/net';
import { type ChildProcess, ChildProcessSpawner, CommandLine } from 'effect/process';
import { Socket } from 'effect/socket';
import { SshError } from '#/error';
import { Forward } from '#/forward';
import { Host } from '#/host';
import { Mux } from '#/mux';
import { Sftp } from '#/sftp';
import { SshSpawner } from '#/spawner';

// --- [TYPES] ---------------------------------------------------------------------------

type SftpOptions = Parameters<typeof Sftp.open>[2];

// --- [CONSTANTS] -----------------------------------------------------------------------

const posixEnv = { SHELL: undefined };
const shutdownTimeout = Duration.seconds(5);
const invalidEnvNamePattern = /[\0\s=]/u;
const isValidEnvName = (name: string) => !invalidEnvNamePattern.test(name);

// --- [SERVICES] ------------------------------------------------------------------------

class Ssh extends Context.Service<Ssh>()('@rasm/ssh/client/Ssh', {
    make: Effect.fnUntraced(function* (folder: string) {
        const [spawner, fs, path, root, hostLocks, configured, active] = yield* Effect.all([
            ChildProcessSpawner.ChildProcessSpawner,
            FileSystem.FileSystem,
            Path.Path,
            Schema.decodeEffect(Host.configToken)(folder),
            PartitionedSemaphore.make<string>({ permits: 1 }),
            TxHashMap.empty<string, Host>(),
            TxHashMap.empty<string, Host>(),
        ]);
        const local = Effect.provideService(ChildProcessSpawner.ChildProcessSpawner, spawner);
        const peer = (host: Host) => [host.controlPath(path, root), host.name] as const;
        const withHostLock = (host: Host) => hostLocks.withPermit(host.name);
        const writeConfigUnlocked = Effect.fnUntraced(function* (host: Host) {
            const existing = yield* TxHashMap.get(configured, host.name);
            yield* writeHostConfig(fs, path, root, host).pipe(Effect.andThen(TxHashMap.set(configured, host.name, host)), Effect.when(Effect.succeed(!Option.exists(existing, Equal.equals(host)))));
        });
        const configure = Effect.fn('Ssh.configure')(function* (host: Host) {
            yield* annotateHost(host);
            yield* withHostLock(host)(writeConfigUnlocked(host));
        });
        const ensureMaster = Effect.fnUntraced(
            function* (host: Host) {
                yield* annotateHost(host);
                const running = yield* TxHashMap.get(active, host.name);
                const changed = Option.exists(running, (current) => !Equal.equals(current, host));
                yield* Effect.ignore(Mux.terminate(...peer(host), shutdownTimeout)).pipe(Effect.andThen(TxHashMap.remove(active, host.name)), Effect.when(Effect.succeed(changed)));
                yield* writeConfigUnlocked(host);
                const alive = yield* Mux.check(...peer(host), hostTimeout(host));
                return yield* Option.match(alive, {
                    onSome: () => TxHashMap.set(active, host.name, host).pipe(Effect.as(alive)),
                    onNone: Effect.fnUntraced(function* () {
                        yield* startMaster(local, path, root, host);
                        const started = yield* Mux.check(...peer(host), hostTimeout(host));
                        yield* Effect.fromOption(started, SshError.of({ _tag: 'Unreachable', output: 'control master did not stay alive' }, host.name));
                        yield* TxHashMap.set(active, host.name, host);
                        return started;
                    }),
                });
            },
            (effect, host) => withHostLock(host)(effect),
        );
        const status = Effect.fn('Ssh.status')((host: Host) => Effect.andThen(annotateHost(host), Mux.check(...peer(host), hostTimeout(host))));
        const info = Effect.fn('Ssh.info')((host: Host, name: Parameters<typeof Mux.info>[2]) => Effect.andThen(annotateHost(host), Mux.info(...peer(host), name, hostTimeout(host))));
        const controlAction = (name: string, runAction: typeof Mux.stop) =>
            Effect.fn(name)(
                function* (host: Host) {
                    yield* annotateHost(host);
                    yield* TxHashMap.remove(active, host.name);
                    yield* runAction(...peer(host), hostTimeout(host));
                },
                (effect, host) => withHostLock(host)(effect),
            );
        const stop = controlAction('Ssh.stop', Mux.stop);
        const terminate = controlAction('Ssh.terminate', Mux.terminate);
        const dial = Effect.fn('Ssh.dial')((host: Host, target: Net.Host.HostPort | Net.NetAddress.UnixPathAddress) => Effect.andThen(ensureMaster(host), Mux.dial(...peer(host), target, hostTimeout(host))));
        const exec = Effect.fn('Ssh.exec')(<E = never, R = never>(host: Host, words: Array.NonEmptyReadonlyArray<CommandLine.Word>, options?: Omit<NonNullable<Parameters<typeof Mux.exec<E, R>>[3]>, 'format' | 'closeSignal'>) =>
            Effect.andThen(ensureMaster(host), Mux.exec(...peer(host), words, { ...options, format: host.shell, timeout: options?.timeout ?? hostTimeout(host) })),
        );
        const shell = Effect.fn('Ssh.shell')(<E = never, R = never>(host: Host, options?: Parameters<typeof Mux.shell<E, R>>[2]) => Effect.andThen(ensureMaster(host), Mux.shell(...peer(host), { ...options, timeout: options?.timeout ?? hostTimeout(host) })));
        const runCommand = Effect.fn('Ssh.run')(
            function* <E = never, R = never>(
                host: Host,
                words: Array.NonEmptyReadonlyArray<CommandLine.Word>,
                options?: Pick<NonNullable<Parameters<typeof Mux.exec<E, R>>[3]>, 'env' | 'timeout'> & {
                    readonly stdin?: Stream.Stream<Uint8Array, E, R> | undefined;
                },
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
            const allValidEnvNames = sendEnv.every(isValidEnvName);
            yield* Effect.filterOrFail(Effect.succeed(allValidEnvNames), Function.identity, () => new Cause.IllegalArgumentError('environment variable name contains invalid characters'));
            const argv = yield* Effect.fromResult(host.command(path, root, words, sendEnv));
            yield* Array.isReadonlyArrayNonEmpty(sendEnv) ? configure(host) : ensureMaster(host);
            return yield* local(spawn(argv, { ...options, env }));
        });
        const forwardLocal = Effect.fnUntraced(function* (host: Host, spec: Extract<Forward, { readonly _tag: 'Local' }>) {
            const [listenOptions, label] = Net.Host.isHostPort(spec.bind) ? ([{ host: Net.Host.formatHost(spec.bind.host), port: spec.bind.port }, Net.Host.formatHostPort(spec.bind)] as const) : ([{ path: spec.bind.path }, spec.bind.path] as const);
            yield* serveBridge(listenOptions, label, host.name, dial(host, spec.connect));
            return spec;
        });
        const forwardRemoteOrDynamic = Effect.fnUntraced(function* (host: Host, spec: Forward) {
            yield* Mux.proxy(...peer(host), hostTimeout(host));
            const release = () => Effect.ignore(Mux.cancel(...peer(host), spec, hostTimeout(host)));
            return yield* Effect.acquireRelease(Mux.forward(...peer(host), spec, hostTimeout(host)), release);
        });
        const forward = Effect.fn('Ssh.forward')(function* (host: Host, spec: Forward) {
            yield* ensureMaster(host);
            return yield* Forward.guards.Local(spec) ? forwardLocal(host, spec) : forwardRemoteOrDynamic(host, spec);
        }, Mux.scoped);
        const tunnel = Effect.fn('Ssh.tunnel')(function* (host: Host, connect: Net.Host.HostPort | Net.NetAddress.UnixPathAddress, bindHost: Net.Host.HostInput = '127.0.0.1') {
            const parsedHost = yield* Effect.fromResult(Net.Host.hostFromInput(bindHost).pipe(Result.mapError(SshError.of({ _tag: 'Refused', detail: 'invalid bind host' }, host.name))));
            const formattedHost = Net.Host.formatHost(parsedHost);
            yield* ensureMaster(host);
            const address = yield* serveBridge({ host: formattedHost, port: 0 }, `${formattedHost}:0`, host.name, dial(host, connect));
            const inet = yield* Effect.filterOrFail(Effect.succeed(address), Net.NetAddress.isInetAddress, SshError.of({ _tag: 'Protocol', detail: 'expected inet bound address' }, host.name));
            return yield* Effect.fromResult(Net.Host.hostPort(inet.address, inet.port).pipe(Result.mapError(SshError.of({ _tag: 'Protocol', detail: 'invalid bound socket address' }, host.name))));
        }, Mux.scoped);
        const sftp = Effect.fn('Ssh.sftp')((host: Host, options?: SftpOptions) => Effect.andThen(ensureMaster(host), Sftp.open(...peer(host), { ...options, timeout: options?.timeout ?? hostTimeout(host) })));
        const fileSystem = Effect.fn('Ssh.fileSystem')((host: Host, options?: SftpOptions) => Effect.map(sftp(host, options), (session) => session.toFileSystem()));
        const fileSystemLayer = (host: Host, options?: SftpOptions) => Layer.effect(FileSystem.FileSystem, fileSystem(host, options));
        const remoteSpawner = (host: Host): ChildProcessSpawner.ChildProcessSpawner['Service'] => SshSpawner.create({ peer, ensureMaster, hostTimeout }, host);
        const spawnerLayer = (host: Host) => Layer.succeed(ChildProcessSpawner.ChildProcessSpawner, remoteSpawner(host));
        return { configure, status, info, stop, terminate, dial, exec, shell, run: runCommand, spawn: spawnLocal, forward, tunnel, sftp, fileSystem, fileSystemLayer, spawner: remoteSpawner, spawnerLayer } as const;
    }),
}) {
    static readonly layer = (folder: string) => Layer.effect(Ssh, Ssh.make(folder));

    static readonly makeScoped = Effect.fn('Ssh.makeScoped')(function* (prefix?: string): Effect.fn.Return<Ssh['Service'], Cause.IllegalArgumentError | PlatformError.PlatformError | Schema.SchemaError, ChildProcessSpawner.ChildProcessSpawner | FileSystem.FileSystem | Path.Path | Scope.Scope> {
        yield* prefix === undefined || (!prefix.includes('/') && !prefix.includes('\\') && !prefix.includes('..')) ? Effect.void : Effect.fail(new Cause.IllegalArgumentError(`prefix: ${prefix} must not contain path separators or '..'`));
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

const toExitReason = <E>(exit: Effect.Effect<number, E | SshError>): Effect.Effect<ExitError['reason'], E | SshError> =>
    exit.pipe(
        Effect.map((code): ExitError['reason'] => ({ _tag: 'Exited', code })),
        Effect.catchIf(
            (error): error is SshError & { readonly reason: { readonly _tag: 'Signal'; readonly signal: string } } => Schema.is(SshError)(error) && SshError.fields.reason.guards.Signal(error.reason),
            ({ reason: { signal } }) => Effect.succeed<ExitError['reason']>({ _tag: 'Signaled', signal: SshSpawner.toProcessSignal(signal) }),
        ),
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
    const timeouts = [...(host.route._tag === 'Direct' ? host.route.preferred.map(({ timeout }) => timeout) : []), hostTimeout(host)];
    const attempts = Iterator.zip([commands, timeouts]).map(([words, within]) => local(run(words, { within, env: posixEnv, detached: false })));
    return Effect.firstSuccessOf(attempts).pipe(
        Effect.catchTags({
            ExitError: (exit) => SshError.of({ _tag: 'Unreachable', output: exit.stderr }, host.name)(exit),
            TimeoutError: SshError.of({ _tag: 'Unreachable' }, host.name),
        }),
    );
};

const serveBridge = Effect.fnUntraced(function* <E, R>(listenOptions: { readonly host: string; readonly port: number } | { readonly path: string }, label: string, subject: string, connect: Effect.Effect<Socket.Socket, E, R>) {
    const server = yield* NodeSocketServer.make({ ...listenOptions, allowHalfOpen: true }).pipe(Effect.mapError(SshError.of({ _tag: 'Refused', detail: `bind ${label}` }, subject)));
    yield* Effect.forkScoped(server.run((inbound) => bridge(inbound, connect)));
    return server.address;
});

const pump = Effect.fnUntraced(
    function* (pull: Effect.Effect<Array.NonEmptyReadonlyArray<Uint8Array>, Socket.SocketError>, target: Socket.Socket) {
        const writer = yield* target.writer;
        return yield* pull.pipe(Effect.flatMap(writer.writeAll), Effect.forever);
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
