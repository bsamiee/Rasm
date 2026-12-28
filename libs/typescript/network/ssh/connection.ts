import process from 'node:process';
import { flattenCommand } from '@effect/platform-node/NodeChildProcessSpawner';
import { layerPosix } from '@effect/platform-node/NodePath';
import { fromWritable } from '@effect/platform-node/NodeSink';
import { makeNet } from '@effect/platform-node/NodeSocket';
import { make } from '@effect/platform-node/NodeSocketServer';
import { fromReadable } from '@effect/platform-node/NodeStream';
import { ATTR_NETWORK_TRANSPORT, ATTR_SERVER_ADDRESS } from '@opentelemetry/semantic-conventions';
import type { SshReader } from '@peculiar/ssh';
import { ProcessError } from '@rasm/process/errors';
import { runProcess } from '@rasm/process/run';
import { Signal } from '@rasm/process/signal';
import { traceEnvironment } from '@rasm/process/trace-environment';
import { Array, Cause, Context, Data, Deferred, type Duration, Effect, Exit, FileSystem, flow, Layer, Match, Option, PlatformError, Predicate, Record, Redacted, Ref, Result, Schema, Scope, Semaphore, Sink, Stream, Struct } from 'effect';
import { Host, NetAddress } from 'effect/net';
import { ChildProcess, ChildProcessSpawner, CommandLine } from 'effect/process';
import { Socket } from 'effect/socket';
import { SshError } from '#/errors';
import { Forward } from '#/forward';
import { openChannel } from '#/open-channel';
import { Sftp } from '#/sftp';
import { transfer } from '#/transfer';
import { Wire } from '#/wire';

// --- [VALUES] --------------------------------------------------------------------------

const MUX = { hello: 0x00_00_00_01, version: 4, check: 0x10_00_00_04, terminate: 0x10_00_00_05, openForward: 0x10_00_00_06, closeForward: 0x10_00_00_07, stop: 0x10_00_00_09, proxy: 0x10_00_00_0f, info: 0x20_00_00_01 } as const;
const REPLY = { ok: 0x80_00_00_01, denied: 0x80_00_00_02, failure: 0x80_00_00_03, alive: 0x80_00_00_05, remotePort: 0x80_00_00_07, proxy: 0x80_00_00_0f, info: 0x90_00_00_01 } as const;
const FORWARD = { remote: 2, dynamic: 3 } as const;
const STREAMLOCAL = 0xff_ff_ff_fe;
const MAX_REPLY_LENGTH = 256 * 1024;
const ENDING_SIGNALS: ReadonlySet<ChildProcess.Signal> = new Set(['SIGHUP', 'SIGINT', 'SIGKILL', 'SIGQUIT', 'SIGTERM']);
const traceVariables: ReadonlySet<string> = new Set(Struct.keys(traceEnvironment()));
const dialects = {
    posix: { shellPrefix: 'sh -c ', flag: '-c', changeFolder: (folder: string) => `cd -- ${folder} || exit $?\n`, assign: (name: string, value: string) => `export ${name}=${value}\n`, start: 'exec ', end: '', pipe: { stdout: ' 2>/dev/null | ', stderr: ' 2>&1 >/dev/null | ', all: ' 2>&1 | ' } },
    powershell: {
        shellPrefix: '& (Get-Process -Id $PID).Path -Command ',
        flag: '-Command',
        changeFolder: (folder: string) => `Set-Location -LiteralPath ${folder} -ErrorAction Stop; `,
        assign: (name: string, value: string) => `$env:${name}=${value}; `,
        start: '',
        end: '; $ok = $?; exit $(if ($null -ne $LASTEXITCODE) { $LASTEXITCODE } else { [int]!$ok })',
        pipe: { stdout: ' 2>$null | ', all: ' 2>&1 | ' },
    },
} as const;

// --- [TYPES] ---------------------------------------------------------------------------

type Dialect = keyof typeof dialects;
type Fields = Parameters<typeof Wire.pack>[0];

type TerminalSize = { readonly cols?: number | undefined; readonly rows?: number | undefined; readonly widthPx?: number | undefined; readonly heightPx?: number | undefined };
type Replies<A> = Readonly<Record<number, (reader: SshReader) => Effect.Effect<A, SshError>>>;
type DialTarget = typeof Forward.cases.Local.fields.connect.Encoded;
type ClientOptions = ChildProcess.CommandOptions & { readonly args?: readonly string[] | undefined };
type Channel = Effect.Success<ReturnType<typeof openChannel>>;
type SessionInput = readonly [
    target?: ChildProcess.Command | { readonly subsystem: string },
    options?: Pick<ChildProcess.CommandOptions, 'env' | 'stdin' | 'stdout' | 'stderr' | 'killSignal' | 'forceKillAfter'> & { readonly pty?: (TerminalSize & { readonly term?: string | undefined; readonly modes?: Uint8Array | undefined }) | undefined },
];

class SshConnection extends Data.Class<{ readonly name: string; readonly controlPath: string; readonly args: Array.NonEmptyReadonlyArray<string>; readonly shell: Dialect; readonly refusedEnv: 'expose' | 'fail'; readonly timeout: Duration.Input; readonly establish: Effect.Effect<void, SshError> }> {
    readonly #controlLock = Semaphore.makeUnsafe(1);

    static readonly attach = (controlPath: string, { name, shell = 'posix', refusedEnv = 'expose', timeout = 'Infinity' }: { readonly name: string; readonly shell?: Dialect | undefined; readonly refusedEnv?: 'expose' | 'fail' | undefined; readonly timeout?: Duration.Input | undefined }) =>
        new SshConnection({ name, controlPath, args: ['-F', 'none', '-S', controlPath], shell, refusedEnv, timeout, establish: Effect.void });

    // --- [CONTROL]

    readonly #connect = <A>(type: number, body: Fields, replies: Replies<A>) =>
        Effect.gen({ self: this }, function* () {
            yield* Effect.annotateCurrentSpan({ [ATTR_SERVER_ADDRESS]: this.name, [ATTR_NETWORK_TRANSPORT]: 'unix' });
            const toProtocolError = (detail: string) => SshError.of({ _tag: 'Protocol', detail }, this.name);
            const toRefusal = (reader: SshReader) => SshError.of({ _tag: 'Refused', detail: reader.readString() }, this.name);
            const answers: Replies<A> = { [REPLY.denied]: toRefusal, [REPLY.failure]: toRefusal, ...replies };
            const socket = yield* makeNet({ path: this.controlPath });
            const wire = new Wire({ subject: this.name, maximum: MAX_REPLY_LENGTH, pull: yield* Socket.readerBytes(socket) });
            const writer = yield* socket.writer;
            yield* writer.write(Wire.pack([[MUX.hello, MUX.version]]));
            const [hello, greetingRest] = yield* wire.next(new Uint8Array());
            yield* wire
                .read(hello, (reader) => [reader.readUint32(), reader.readUint32()])
                .pipe(
                    Effect.filterOrFail(
                        ([code, version]) => code === MUX.hello && version === MUX.version,
                        (greeting) => toProtocolError(`hello ${greeting.join(' version ')}`),
                    ),
                );
            yield* writer.write(Wire.pack([[type, 0, ...body]]));
            const [frame, rest] = yield* wire.next(greetingRest);
            const reply = yield* wire
                .read(frame, (reader): Effect.Effect<A, SshError> => {
                    const code = reader.readUint32();
                    reader.readUint32();
                    return answers[code]?.(reader) ?? toProtocolError(`reply 0x${code.toString(16)}`);
                })
                .pipe(Effect.flatten);
            return { reply, timeout: this.timeout, wire, rest, writer };
        });

    readonly #withTimeout = <A, R>(effect: Effect.Effect<A, SshError | Socket.SocketError, R>) => {
        const unreachable = SshError.from({ _tag: 'Unreachable' }, this.name);
        return effect.pipe(Effect.timeout(this.timeout), Effect.catchTags({ SocketError: unreachable, TimeoutError: unreachable }));
    };

    readonly #request = <A>(type: number, body: Fields, replies: Replies<A>) =>
        this.#connect(type, body, replies).pipe(
            Effect.map(({ reply }) => reply),
            Effect.scoped,
            this.#withTimeout,
        );

    readonly #endMaster = (type: number) =>
        this.#request(type, [], { [REPLY.ok]: () => Effect.void }).pipe(
            Effect.catchIf(
                ({ cause }) => Socket.isSocketError(cause),
                () => Effect.void,
            ),
            this.#controlLock.withPermit,
        );

    readonly #channel = <E = never>(kind: string, fields: Fields, prepare: (channel: Channel) => Effect.Effect<void, E> = () => Effect.void) =>
        Effect.gen({ self: this }, function* () {
            const scope = Scope.forkUnsafe(yield* Effect.scope);
            yield* this.start;
            return yield* this.#proxy.pipe(
                Effect.flatMap((link) => openChannel(link, kind, fields)),
                Effect.tap(prepare),
                Scope.provide(scope),
                Effect.onError((cause) => Scope.close(scope, Exit.failCause(cause))),
            );
        });

    readonly #requireGrant = (channel: Channel, detail: string, ...request: Parameters<Channel['ask']>[0][number]) => Effect.flatMap(channel.ask([request]), ([granted = false]) => (granted ? Effect.void : SshError.of({ _tag: 'Refused', detail }, this.name)));

    get #proxy() {
        return this.#withTimeout(this.#connect(MUX.proxy, [], { [REPLY.proxy]: () => Effect.void }));
    }

    readonly check = this.#request(MUX.check, [], { [REPLY.alive]: (reader) => Effect.succeedSome(reader.readUint32()) }).pipe(
        Effect.catchReason('SshError', 'Unreachable', () => Effect.succeed(Option.none<number>())),
        Effect.withSpan('SshConnection.check'),
    );

    readonly start = this.check.pipe(
        Effect.flatMap(Option.match({ onSome: Effect.succeed, onNone: () => Effect.andThen(this.establish, this.check).pipe(Effect.flatMap(Effect.fromOption), Effect.catchTag('NoSuchElementError', SshError.from({ _tag: 'Unreachable', output: 'no control master answers' }, this.name))) })),
        this.#controlLock.withPermit,
        Effect.withSpan('SshConnection.start'),
    );

    readonly stop = Effect.withSpan(this.#endMaster(MUX.stop), 'SshConnection.stop');
    readonly terminate = Effect.withSpan(this.#endMaster(MUX.terminate), 'SshConnection.terminate');

    readonly info = Effect.fn('SshConnection.info')((name: 'connection' | 'channels') =>
        this.#request(MUX.info, [name], {
            [REPLY.info]: (reader) => {
                const status = reader.readUint32();
                const text = reader.readString();
                return status === 1 ? Effect.succeed(text) : SshError.of({ _tag: 'Refused', detail: text }, this.name);
            },
        }),
    );

    // --- [CLIENT]

    readonly #isKeptOffLine = (value: unknown) => this.refusedEnv === 'fail' || Redacted.isRedacted(value);

    readonly #clientCommand = ({ args = [], env = {}, ...options }: ClientOptions, target?: ChildProcess.Command) => {
        const commandVariables = Array.fromNullishOr(target).flatMap((command) => flattenCommand(command).commands.flatMap(({ options: { env: commandEnv = {} } }) => Record.toEntries(commandEnv).filter(([, value]) => this.#isKeptOffLine(value))));
        return Result.map(Result.all(Array.fromNullishOr(target).map((command) => remoteLine(command, this.shell, {}, new Set(commandVariables.map(([name]) => name))))), (line) => {
            const variables = { ...Record.fromEntries(commandVariables), ...env };
            const sendEnvArguments = Record.keys(Record.filter(variables, Predicate.isNotUndefined)).flatMap((name) => ['-o', `SendEnv=${name}`]);
            return ChildProcess.make('ssh', [...this.args, ...(sendEnvArguments.length === 0 ? [] : ['-S', 'none', ...sendEnvArguments]), ...args, '--', this.name, ...line], { ...options, env: { SHELL: undefined, ...variables }, extendEnv: true });
        });
    };

    readonly command = Effect.fn('SshConnection.command')({ self: this }, function* (this: SshConnection, target?: ChildProcess.Command, options: ClientOptions = {}) {
        const command = yield* Effect.fromResult(this.#clientCommand(options, target));
        yield* options.env === undefined ? this.start : Effect.void;
        return command;
    });

    readonly configuration = Effect.fromResult(this.#clientCommand({ args: ['-G'] })).pipe(
        Effect.flatMap((command) => runProcess(command)),
        Effect.map(({ lines }) =>
            Record.map(
                Array.groupBy(lines, (line) => line.slice(0, line.indexOf(' '))),
                Array.map((line) => line.slice(line.indexOf(' ') + 1)),
            ),
        ),
        Effect.withSpan('SshConnection.configuration'),
    );

    // --- [SESSIONS]

    readonly #open = Effect.fn('SshConnection.session')({ self: this }, function* (this: SshConnection, hasSentCommand: Ref.Ref<boolean>, ...[target, { env = {}, pty, ...overrides } = {}]: SessionInput) {
        const stages = ChildProcess.isCommand(target) ? flattenCommand(target) : undefined;
        const { stdin, stdout, stderr, ...ending } = { ...stages?.commands.at(-1)?.options, stdin: stages?.commands[0].options.stdin, ...overrides };
        const input = { endOnDone: true, ...(typeof stdin === 'object' && !Stream.isStream(stdin) ? stdin : { stream: stdin }) };
        const outputs = Record.map({ stdout, stderr }, (output) => streamOf(output) ?? 'pipe');
        yield* [input.stream, ...Record.values(outputs)].some(Predicate.isNumber) ? refuse('a remote process has no descriptors of this one') : Effect.void;
        const variables = stages === undefined ? [env] : stages.commands.map(({ options }) => ({ ...options.env, ...env }));
        const definedVariables = Record.filter(Record.fromEntries(variables.flatMap((variableSet) => Record.toEntries(variableSet))), Predicate.isNotUndefined);
        const requestedVariables = Record.filter(definedVariables, (value, name) => Redacted.isRedacted(value) || variables.every((variableSet) => variableSet[name] === value));
        const formatLine = (granted: ReadonlySet<string>) => (ChildProcess.isCommand(target) ? Effect.fromResult(remoteLine(target, this.shell, env, granted.union(traceVariables))) : Effect.succeed(''));
        yield* formatLine(new Set(Record.keys(requestedVariables)));
        yield* this.start;
        const channel = yield* this.#channel(
            'session',
            [],
            Effect.fnUntraced({ self: this }, function* (this: SshConnection, openedChannel: Channel) {
                const toUnreachable = <A>(effect: Effect.Effect<A, SshError>) => Effect.catchReason(effect, 'SshError', 'Disconnected', (_reason, error) => SshError.of({ _tag: 'Unreachable' }, this.name, error));
                const answers = yield* toUnreachable(openedChannel.ask(Record.collect(requestedVariables, (name, value) => ['env', name, Predicate.isString(value) ? value : Redacted.value(value)] as const)));
                const granted = new Set(Record.keys(requestedVariables).filter((_, index) => answers[index]));
                const withheldVariable = Array.findFirst(Record.toEntries(definedVariables), ([name, value]) => !granted.has(name) && !traceVariables.has(name) && (!ChildProcess.isCommand(target) || this.#isKeptOffLine(value)));
                yield* Option.isSome(withheldVariable) ? SshError.of({ _tag: 'Refused', detail: `env ${withheldVariable.value[0]}` }, this.name) : Effect.void;
                yield* pty === undefined ? Effect.void : toUnreachable(this.#requireGrant(openedChannel, 'pty-req', 'pty-req', pty.term ?? 'xterm-256color', ...dimensions(pty), pty.modes ?? Uint8Array.of(0)));
                const commandLine = yield* formatLine(granted);
                yield* Ref.set(hasSentCommand, true);
                yield* Match.value(target).pipe(
                    Match.when(Predicate.isUndefined, () => this.#requireGrant(openedChannel, 'shell', 'shell')),
                    Match.when(ChildProcess.isCommand, () => this.#requireGrant(openedChannel, 'exec', 'exec', commandLine)),
                    Match.orElse(({ subsystem }) => this.#requireGrant(openedChannel, `subsystem ${subsystem}`, 'subsystem', subsystem)),
                );
            }),
        );

        const mapPlatformError = (method: string) => Effect.mapError((error: SshError) => error.toPlatformError({ module: 'ChildProcessSpawner', method }));
        const isRunning = Effect.sync(() => !Deferred.isDoneUnsafe(channel.status));
        const signal = (name: ChildProcess.Signal) => channel.request('signal', encodeSignal(name)).pipe(Effect.when(isRunning), Effect.asVoid);
        const kill = ({ killSignal = 'SIGTERM', forceKillAfter }: ChildProcess.KillOptions = {}) =>
            (ENDING_SIGNALS.has(killSignal) ? Effect.ignore(channel.endInput) : Effect.void).pipe(
                Effect.andThen(signal(killSignal)),
                Effect.andThen(forceKillAfter === undefined || killSignal === 'SIGKILL' ? Effect.void : channel.status.pipe(Deferred.await, Effect.exit, Effect.timeoutOrElse({ duration: forceKillAfter, orElse: () => signal('SIGKILL') }), Effect.asVoid)),
            );
        yield* Effect.addFinalizer(() => Effect.ignore(kill(ending)));

        const inputFailure = Deferred.makeUnsafe<never, PlatformError.PlatformError>();
        const sink = Sink.forEachArray((chunks: Array.NonEmptyReadonlyArray<Uint8Array>) => channel.send(chunks)).pipe(
            Sink.mapEffect(() => (input.endOnDone === false ? Effect.void : channel.eof)),
            Sink.mapError((error) => error.toPlatformError({ module: 'ChildProcessSpawner', method: 'stdin' })),
        );
        const feed = (source: Stream.Stream<Uint8Array, PlatformError.PlatformError>) =>
            source.pipe(
                Stream.tapError((error) => Deferred.fail(inputFailure, error)),
                Stream.run(sink),
                Effect.ignore,
                Effect.forkScoped,
            );
        yield* Match.value(input.stream ?? 'pipe').pipe(
            Match.when('ignore', () => Effect.ignore(channel.eof)),
            Match.when('inherit', () => feed(fromReadable({ evaluate: () => process.stdin, onError: (cause) => refuse('stdin', cause), closeOnDone: false }))),
            Match.when(Stream.isStream, feed),
            Match.orElse(() => Effect.void),
        );
        const openOutput = (name: 'stdout' | 'stderr') => {
            const raw = Stream.mapError(channel[name], (error) => error.toPlatformError({ module: 'ChildProcessSpawner', method: name }));
            const drainInBackground = (drain: Effect.Effect<void, PlatformError.PlatformError>) => drain.pipe(Effect.ignore, Effect.forkScoped, Effect.as(Stream.empty));
            return Match.value(outputs[name]).pipe(
                Match.when('ignore', () => raw.pipe(Stream.runDrain, drainInBackground)),
                Match.when('inherit', () => raw.pipe(Stream.run(fromWritable({ evaluate: () => process[name], onError: (cause) => refuse(name, cause), endOnDone: false })), drainInBackground)),
                Match.when(Sink.isSink, (consumer) => raw.pipe(Stream.transduce(consumer), Effect.succeed)),
                Match.orElse(() => Effect.succeed(raw)),
            );
        };
        const [standardOutput, standardError] = yield* Effect.all([openOutput('stdout'), openOutput('stderr')]);
        const exitStatus = Effect.raceFirst(Deferred.await(inputFailure), Deferred.await(channel.status).pipe(mapPlatformError('exitStatus'))).pipe(Effect.tap(Effect.suspend(() => (Deferred.isDoneUnsafe(inputFailure) ? Deferred.await(inputFailure) : Effect.void))));
        const handle = ChildProcessSpawner.makeHandle({
            pid: ChildProcessSpawner.ProcessId(Number.NaN),
            exitStatus,
            exitCode: Effect.flatMap(exitStatus, (status) => (status._tag === 'Exited' ? Effect.succeed(status.code) : PlatformError.systemError({ _tag: 'Unknown', module: 'ChildProcessSpawner', method: 'exitCode', description: `Process interrupted due to receipt of signal: '${status.signal}'` }))),
            isRunning,
            kill: flow(kill, mapPlatformError('kill')),
            stdin: input.stream === 'ignore' ? Sink.drain : sink,
            stdout: standardOutput,
            stderr: standardError,
            all: Stream.merge(standardOutput, standardError),
            getInputFd: () => Sink.drain,
            getOutputFd: () => Stream.empty,
            unref: Effect.succeed(Effect.void),
        });
        return Object.assign(handle, { signal, resize: (size: TerminalSize) => channel.request('window-change', ...dimensions(size)) });
    });

    readonly session = (...input: SessionInput) => this.#open(Ref.makeUnsafe(false), ...input);

    readonly #spawner = (hasSentCommand: Ref.Ref<boolean>) => ChildProcessSpawner.make((command) => Effect.catchTag(this.#open(hasSentCommand, command), 'SshError', (error) => Effect.fail(error.toPlatformError({ module: 'ChildProcessSpawner', method: 'spawn' }))));

    readonly spawner = this.#spawner(Ref.makeUnsafe(false));

    readonly run = <E = never, R = never>(...input: Parameters<typeof runProcess<E, R>>) =>
        Effect.suspend(() => {
            const hasSentCommand = Ref.makeUnsafe(false);
            return runProcess<E, R>(...input).pipe(
                Effect.provideService(ChildProcessSpawner.ChildProcessSpawner, this.#spawner(hasSentCommand)),
                Effect.mapError((error) => (error instanceof PlatformError.PlatformError && isSshError(error.cause) ? error.cause : error)),
                Effect.mapError((error) =>
                    isProcessError(error) && error.reason._tag === 'StartTimedOut' && Ref.getUnsafe(hasSentCommand) ? ProcessError.of({ _tag: 'TimedOut', after: error.reason.after }, error.subject, error.cause, { ...(error.cwd !== undefined && { cwd: error.cwd }), stdout: error.stdout, stderr: error.stderr }) : error,
                ),
            );
        });

    readonly sftp = Effect.withSpan(
        Effect.flatMap(
            this.#channel('session', [], (channel) => this.#requireGrant(channel, 'subsystem sftp', 'subsystem', 'sftp')),
            (channel) => Sftp.make(channel, this),
        ),
        'SshConnection.sftp',
    );

    readonly upload = Effect.fn('SshConnection.upload')(
        { self: this },
        function* (this: SshConnection, localPath: string, remotePath: string, options?: Parameters<typeof transfer>[2]) {
            const [fs, sftp] = yield* Effect.all([FileSystem.FileSystem, this.sftp]);
            yield* transfer({ fs, path: localPath }, { fs: sftp, path: remotePath }, options);
        },
        Effect.scoped,
    );

    readonly download = Effect.fn('SshConnection.download')(
        { self: this },
        function* (this: SshConnection, remotePath: string, localPath: string, options?: Parameters<typeof transfer>[2]) {
            const [fs, sftp] = yield* Effect.all([FileSystem.FileSystem, this.sftp]);
            yield* transfer({ fs: sftp, path: remotePath }, { fs, path: localPath }, options);
        },
        Effect.scoped,
    );

    get layer() {
        return Layer.merge(
            layerPosix,
            this.sftp.pipe(
                Effect.map((sftp) => Context.make(Sftp, sftp).pipe(Context.add(FileSystem.FileSystem, sftp), Context.add(ChildProcessSpawner.ChildProcessSpawner, this.spawner))),
                Layer.effectContext,
            ),
        );
    }

    // --- [FORWARDING]

    readonly dial = Effect.fn('SshConnection.dial')({ self: this }, function* (this: SshConnection, target: DialTarget) {
        const address = yield* Schema.decodeEffect(Forward.cases.Local.fields.connect)(target);
        const channel = yield* Host.isHostPort(address) ? this.#channel('direct-tcpip', [Host.formatHost(address.host), address.port, '127.0.0.1', 65_535]) : this.#channel('direct-streamlocal@openssh.com', [address.path, '', 0]);
        const toWriteError = (cause: SshError) => Socket.SocketError.make({ reason: Socket.SocketWriteError.make({ cause }) });
        const toCloseError = (code: number) => Socket.SocketError.make({ reason: Socket.SocketCloseError.make({ code }) });
        return Socket.make({
            reader: Effect.gen(function* () {
                const pull = yield* Stream.toPull(channel.stdout);
                const abandonment = Deferred.makeUnsafe<never, Socket.SocketError>();
                yield* Effect.addFinalizer(() => Deferred.fail(abandonment, toCloseError(1006)));
                return {
                    pull: Effect.raceFirst(
                        Deferred.await(abandonment),
                        Effect.mapError(pull, (cause) => (Cause.isDone(cause) ? toCloseError(1000) : Socket.SocketError.make({ reason: Socket.SocketReadError.make({ cause }) }))),
                    ),
                    upgrade: Socket.SocketUpgradeError.unsupported,
                };
            }),
            writer: Effect.acquireRelease(
                Effect.succeed({
                    write: (chunk: Uint8Array | string | Socket.CloseEvent) => Effect.mapError(Socket.isCloseEvent(chunk) ? Effect.ensuring(channel.eof, chunk.code > 1000 ? channel.close : Effect.void) : channel.send([toBytes(chunk)]), toWriteError),
                    writeAll: (chunks: Array.NonEmptyReadonlyArray<Uint8Array | string>) => Effect.mapError(channel.send(chunks.map(toBytes)), toWriteError),
                }),
                () => Effect.ignore(channel.eof),
            ),
        });
    });

    readonly forward = Effect.fn('SshConnection.forward')({ self: this }, function* (this: SshConnection, spec: typeof Forward.Encoded) {
        const decodedForward = yield* Schema.decodeEffect(Forward)(spec);
        yield* this.start;
        return yield* Forward.matchOrElse(decodedForward, { Local: (local) => Effect.map(this.#listen(local.bind, local.connect), (bind): Forward => ({ ...local, bind })) }, (remote) => this.#forwardThroughMaster(remote));
    });

    readonly forwardLocal = Effect.fn('SshConnection.forwardLocal')({ self: this }, function* (this: SshConnection, target: DialTarget, bind: string | Host.HostPort = '127.0.0.1:0') {
        const [connect, listener] = yield* Effect.all([Schema.decodeEffect(Forward.cases.Local.fields.connect)(target), Host.isHostPort(bind) ? Effect.succeed(bind) : Schema.decodeEffect(Schema.HostPortFromString)(bind)]);
        yield* this.start;
        return yield* this.#listen(listener, connect);
    });

    readonly #listen = <Bind extends Host.HostPort | NetAddress.UnixPathAddress>(bind: Bind, connect: Host.HostPort | NetAddress.UnixPathAddress) =>
        Effect.gen({ self: this }, function* () {
            const server = yield* make({ ...(Host.isHostPort(bind) ? { host: Host.formatHost(bind.host), port: bind.port } : { path: bind.path }), allowHalfOpen: true }).pipe(Effect.mapError(SshError.from({ _tag: 'Refused', detail: `bind ${Host.isHostPort(bind) ? Host.formatHostPort(bind) : bind.path}` }, this.name)));
            yield* Effect.forkScoped(server.run((inbound) => relay(inbound, this.dial(connect))));
            return Host.isHostPort(bind) && NetAddress.isInetAddress(server.address) ? Host.hostPortUnsafe(bind.host, server.address.port) : bind;
        });

    readonly #forwardThroughMaster = Effect.fnUntraced({ self: this }, function* (this: SshConnection, spec: Exclude<Forward, { readonly _tag: 'Local' }>): Effect.fn.Return<Forward, SshError, Scope.Scope> {
        const { code, target, withPort } = Match.valueTags(spec, {
            Remote: (remote) => ({ code: FORWARD.remote, target: endpoint(remote.connect), withPort: (port: number): Forward => (Host.isHostPort(remote.bind) ? { ...remote, bind: Host.hostPortUnsafe(remote.bind.host, port) } : remote) }),
            Dynamic: (dynamic) => ({ code: FORWARD.dynamic, target: ['socks', 0], withPort: (): Forward => dynamic }),
        });
        const body = [code, ...endpoint(spec.bind), ...target];
        yield* this.#proxy;
        const registerForward: Effect.Effect<Forward, SshError> = this.#request(MUX.openForward, body, { [REPLY.ok]: () => Effect.succeed(spec), [REPLY.remotePort]: (reader) => Effect.succeed(withPort(reader.readUint32())) });
        return yield* Effect.acquireRelease(registerForward, () => Effect.ignore(this.#request(MUX.closeForward, body, { [REPLY.ok]: () => Effect.void })));
    });
}

// --- [OPERATIONS] ----------------------------------------------------------------------

const encoder = new TextEncoder();
const encodeSignal = Schema.encodeSync(Signal);
const isSshError = Schema.is(SshError);
const isProcessError = Schema.is(ProcessError);
const streamOf = (output: ChildProcess.CommandOptions['stdout']) => (typeof output === 'object' && !Sink.isSink(output) ? output.stream : output);
const toBytes = (chunk: Uint8Array | string) => (Predicate.isString(chunk) ? encoder.encode(chunk) : chunk);
const endpoint = (address: Host.HostPort | NetAddress.UnixPathAddress): Fields => (Host.isHostPort(address) ? [Host.formatHost(address.host), address.port] : [address.path, STREAMLOCAL]);
const dimensions = ({ cols = 80, rows = 24, widthPx = 0, heightPx = 0 }: TerminalSize) => [cols, rows, widthPx, heightPx];
const refuse = (description: string, cause?: unknown) => PlatformError.badArgument({ module: 'ChildProcessSpawner', method: 'spawn', description, cause });

const remoteLine = (target: ChildProcess.Command, login: Dialect, overrides: NonNullable<ChildProcess.CommandOptions['env']> = {}, granted: ReadonlySet<string> = new Set()) => {
    const { commands, pipeOptions } = flattenCommand(target);
    const stages = commands.map(({ command, args, options: { shell = false, cwd, env = {}, additionalFds = {} } }) =>
        Result.gen(function* () {
            const format = /(?:^|[\/\\])(?:powershell|pwsh)(?:\.exe)?$/iv.test(Predicate.isString(shell) ? shell : login) ? 'powershell' : 'posix';
            const { shellPrefix, flag, changeFolder, assign, start, end } = dialects[format];
            const variables = Record.toEntries(Record.filter({ ...env, ...overrides }, Predicate.isString)).filter(([name]) => !granted.has(name));
            const refusals = [
                [!Record.isEmptyRecord(additionalFds), 'a remote process has no additional descriptors'],
                [shell === '', 'shell must not be empty'],
                [shell !== false && args.length > 0, 'cannot pass both shell and args'],
                [variables.some(([name]) => !/^[A-Z_a-z]\w*$/v.test(name)), 'environment variable name must be a shell identifier'],
            ] as const;
            yield* Result.all(refusals.map(([isRefused, description]) => (isRefused ? Result.fail(refuse(description)) : Result.void)));
            const setup = yield* Result.all([...Array.fromNullishOr(cwd).map((folder) => Result.map(CommandLine.quote(folder, { format }), changeFolder)), ...variables.map(([name, value]) => Result.map(CommandLine.quote(value, { format }), (quotedValue) => assign(name, quotedValue)))]);
            const line = yield* shell === false ? CommandLine.join([command, ...args], { format }) : Result.succeed(command);
            const script = `${setup.join('')}${shell === false && setup.length > 0 ? start : ''}${line}`;
            const isDirect = login === 'powershell' && commands.length === 1 ? !Predicate.isString(shell) : shell === false && setup.length === 0;
            const shellLine = Predicate.isString(shell) ? CommandLine.join([shell, flag, `${script}${end}`], { format: login }) : Result.map(CommandLine.quote(`${script}${end}`, { format: login }), (quotedScript) => `${shellPrefix}${quotedScript}`);
            return yield* isDirect ? Result.succeed(script) : shellLine;
        }),
    );
    const pipes = pipeOptions.map(({ from = 'stdout', to = 'stdin' }, index) => {
        const otherOutput = from === 'all' ? undefined : streamOf(commands[index]?.options[from === 'stdout' ? 'stderr' : 'stdout']);
        const isSeparate = from === 'stdout' && otherOutput !== undefined && otherOutput !== 'ignore';
        return Result.fromNullishOr(to === 'stdin' ? new Map(Record.toEntries<string, string>(dialects[login].pipe)).get(from) : undefined, () => refuse(`a remote pipeline has no pipe from ${from} to ${to}`)).pipe(
            Result.filterOrFail(
                () => !Sink.isSink(otherOutput) && !Predicate.isNumber(otherOutput),
                () => refuse('a remote pipeline keeps no output of an earlier stage apart'),
            ),
            Result.map((pipe) => (isSeparate ? ' | ' : pipe)),
        );
    });
    return Result.all({ lines: Result.all(stages), separators: Result.all(pipes) }).pipe(
        Result.mapBoth({ onFailure: (error) => (error._tag === 'PlatformError' ? error : refuse(error.message, error)), onSuccess: ({ lines, separators }) => `${Array.zipWith(lines, [...separators, ''], (line, pipe) => `${line}${pipe}`).join('')}${dialects[login].end}` }),
    );
};

const relay = Effect.fnUntraced(
    function* <E, R>(inbound: Socket.Socket, connect: Effect.Effect<Socket.Socket, E, R>) {
        const pullInbound = yield* Socket.readerBytes(inbound);
        const outbound = yield* connect;
        const pullOutbound = yield* Socket.readerBytes(outbound);
        yield* Effect.forEach(
            [
                [pullInbound, outbound],
                [pullOutbound, inbound],
            ] as const,
            ([pull, target]) =>
                target.writer.pipe(
                    Effect.flatMap((writer) => pull.pipe(Effect.flatMap(writer.writeAll), Effect.forever)),
                    Effect.scoped,
                    Effect.catchReason('SocketError', 'SocketCloseError', (reason, error) => (reason.code === 1000 ? Effect.void : error)),
                ),
            { concurrency: 'unbounded', discard: true },
        );
    },
    Effect.scoped,
    Effect.ignore({ log: 'Warn' }),
);

// --- [EXPORTS] -------------------------------------------------------------------------

export { SshConnection };
