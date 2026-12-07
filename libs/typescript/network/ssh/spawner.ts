import * as NodeChildProcessSpawner from '@effect/platform-node/NodeChildProcessSpawner';
import { Signal } from '@rasm/process/signal';
import { Array, type Cause, Deferred, type Duration, Effect, Fiber, Function, Match, Option, pipe, PlatformError, Predicate, Record, Redacted, Result, type Scope, Sink, Stream, String } from 'effect';
import { ChildProcess, ChildProcessSpawner, CommandLine } from 'effect/process';
import { SshError } from '#/error';
import type { Host } from '#/host';
import { Mux } from '#/mux';

// --- [TYPES] ---------------------------------------------------------------------------

interface SpawnerDependencies {
    readonly peer: (host: Host) => readonly [string, string];
    readonly ensureMaster: (host: Host) => Effect.Effect<Option.Option<number>, SshError | Cause.IllegalArgumentError | PlatformError.PlatformError>;
    readonly hostTimeout: (host: Host) => Duration.Input | undefined;
}

// --- [CONSTANTS] -----------------------------------------------------------------------

const powerShellBinPattern = /(?:^|[/\\])(?:pwsh|powershell)(?:\.exe)?$/iu;

// --- [OPERATIONS] ----------------------------------------------------------------------

const toProcessSignal = (sshSignal: string): ChildProcess.Signal =>
    pipe(
        sshSignal,
        String.split('@'),
        Array.headNonEmpty,
        Signal.parse,
        Option.getOrElse(() => 'SIGTERM' as const),
    );

const exitCodeFromStatus = (exitStatus: Effect.Effect<ChildProcessSpawner.ExitStatus, PlatformError.PlatformError>) =>
    Effect.flatMap(
        exitStatus,
        Match.typeTags<ChildProcessSpawner.ExitStatus>()({
            Exited: ({ code }) => Effect.succeed(code),
            Signaled: ({ signal }) => PlatformError.systemError({ _tag: 'Unknown', module: 'ChildProcessSpawner', method: 'exitCode', description: `Process interrupted due to receipt of signal: '${signal}'` }),
        }),
    );

const badArg = (description: string, cause?: unknown) => PlatformError.badArgument({ module: 'ChildProcessSpawner', method: 'spawn', description, ...(cause === undefined ? {} : { cause }) });

const mapSpawnerError =
    (command: string) =>
    (error: PlatformError.PlatformError | SshError | Cause.IllegalArgumentError | CommandLine.CommandLineError): PlatformError.PlatformError =>
        Match.valueTags(error, {
            PlatformError: Function.identity,
            SshError: (err) => err.toPlatformError('ChildProcessSpawner', 'spawn', command),
            IllegalArgumentError: (err) => badArg(err.message, err),
            CommandLineError: (err) => badArg(err.message, err),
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
            const forceKill = Option.fromUndefinedOr(killOptions?.forceKillAfter).pipe(
                Option.match({
                    onNone: Function.constant(Effect.void),
                    onSome: (timeout) => exitStatus.pipe(Effect.exit, Effect.timeoutOption(timeout), Effect.flatMap(Option.match({ onSome: Function.constant(Effect.void), onNone: () => Effect.ignore(session.signal('SIGKILL')) }))),
                }),
            );
            yield* session.signal(killOptions?.killSignal ?? 'SIGTERM').pipe(Effect.mapError(mapHandleError('kill')), Effect.andThen(forceKill), Effect.when(Effect.succeed(exitFiber.pollUnsafe() === undefined)));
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

const validateEnv = (env: ChildProcess.CommandOptions['env']): Effect.Effect<void, PlatformError.PlatformError> =>
    Option.fromUndefinedOr(env).pipe(
        Option.flatMap((entries) => Array.findFirst(Record.toEntries(entries), ([key, raw]) => key.includes('\0') || (raw !== undefined && (Redacted.isRedacted(raw) ? Redacted.value(raw) : raw).includes('\0')))),
        Option.match({
            onNone: Function.constant(Effect.void),
            onSome: ([key]) => badArg(key.includes('\0') ? 'environment variable name contains NUL character' : `environment variable ${key} contains NUL character`),
        }),
    );

const isStdinConfig = (value: ChildProcess.CommandOptions['stdin']): value is ChildProcess.StdinConfig => Predicate.isObject(value) && !Stream.isStream(value);
const isOutputConfig = (value: ChildProcess.CommandOptions['stdout']): value is ChildProcess.StdoutConfig => Predicate.isObject(value) && !Sink.isSink(value);

const resolveStdin = (stdin: ChildProcess.CommandOptions['stdin']) => {
    const config = isStdinConfig(stdin) ? stdin : { stream: stdin ?? 'pipe', endOnDone: true };
    const endOnDone = config.endOnDone !== false;
    const wrap = (base: ChildProcessSpawner.ChildProcessHandle['stdin'], write: (bytes: Uint8Array) => Effect.Effect<void, SshError>) => (endOnDone ? base : Sink.forEach((chunk: Uint8Array) => write(chunk).pipe(Effect.mapError(mapHandleError('stdin')))));
    return Match.value(config.stream).pipe(
        Match.when(Predicate.isNumber, () => badArg('SSH spawner does not support numeric stdin descriptors')),
        Match.literals({
            ignore: () => Effect.succeed({ input: undefined, wrap: Function.constant(Sink.drain) }),
            pipe: () => Effect.succeed({ input: 'pipe' as const, wrap }),
        }),
        Match.when(Predicate.isString, (mode) => badArg(`SSH spawner does not support stdin mode '${mode}'`)),
        Match.orElse((stream) => Effect.succeed({ input: endOnDone ? stream : Stream.concat(stream, Stream.never), wrap })),
    );
};

const resolveOutput = (name: 'stdout' | 'stderr', output: ChildProcess.CommandOptions['stdout']) => {
    const value = (isOutputConfig(output) ? output.stream : output) ?? 'pipe';
    return Match.value(value).pipe(
        Match.when(Predicate.isNumber, () => badArg(`SSH spawner does not support numeric ${name} descriptors`)),
        Match.literals({
            pipe: () => Effect.succeed((raw: Stream.Stream<Uint8Array, PlatformError.PlatformError>) => Effect.succeed(raw)),
            ignore: () => Effect.succeed((raw: Stream.Stream<Uint8Array, PlatformError.PlatformError>) => raw.pipe(Stream.runDrain, Effect.ignore, Effect.forkScoped, Effect.as(Stream.empty))),
        }),
        Match.when(Predicate.isString, (mode) => badArg(`SSH spawner does not support ${name} mode '${mode}'`)),
        Match.orElse((sink) => Effect.succeed((raw: Stream.Stream<Uint8Array, PlatformError.PlatformError>) => raw.pipe(Stream.transduce(sink), Effect.succeed))),
    );
};

const buildRemoteWordsWithCwd = (command: string, args: readonly CommandLine.Word[], cwd: string, shellBin: string, hasShell: boolean, usePowerShell: boolean) =>
    Result.gen(function* () {
        const quotedCwd = yield* CommandLine.quote(cwd, { format: usePowerShell ? 'powershell' : 'posix' });
        return yield* Match.value({ usePowerShell, hasShell }).pipe(
            Match.when({ usePowerShell: true }, () => (hasShell ? Result.succeed(command) : CommandLine.join(Array.make(command, ...args), { format: 'powershell' })).pipe(Result.map((joined) => Array.make(shellBin, '-Command', `Set-Location -LiteralPath ${quotedCwd} -ErrorAction Stop; ${joined}`)))),
            Match.when({ hasShell: true }, () => Result.succeed(Array.make(shellBin, '-c', `cd -- ${quotedCwd} || exit $?\n${command}`))),
            Match.orElse(() => CommandLine.join(Array.make(command, ...args), { format: 'posix' }).pipe(Result.map((joined) => Array.make('sh', '-c', `cd -- ${quotedCwd} || exit $?\nexec ${joined}`)))),
        );
    }).pipe(
        Effect.fromResult,
        Effect.mapError((error) => badArg(error.message, error)),
    );

const buildRemoteWords = (cmd: ChildProcess.StandardCommand, format: Host['shell']): Effect.Effect<Array.NonEmptyReadonlyArray<CommandLine.Word>, PlatformError.PlatformError> => {
    const { command, args, options } = cmd;
    const hasShell = options.shell !== undefined && options.shell !== false;
    const usePowerShell = Predicate.isString(options.shell) ? powerShellBinPattern.test(options.shell) : format === 'powershell';
    const defaultShell = usePowerShell ? 'powershell' : 'sh';
    const shellBin = Predicate.isString(options.shell) ? options.shell : defaultShell;
    const resolveWords = () =>
        Option.fromUndefinedOr(options.cwd).pipe(
            Option.match({
                onNone: () => Effect.succeed(hasShell ? Array.make(shellBin, usePowerShell ? '-Command' : '-c', command) : Array.make(command, ...args)),
                onSome: (cwd) => buildRemoteWordsWithCwd(command, args, cwd, shellBin, hasShell, usePowerShell),
            }),
        );
    const validateArgs = () => (hasShell && args.length > 0 ? badArg('Cannot pass both shell and args') : resolveWords());
    return options.shell === '' ? badArg('shell must not be empty') : validateArgs();
};

const validatePipeOption = (pipeOption: ChildProcess.PipeOptions): Effect.Effect<'stdout' | 'stderr' | 'all', PlatformError.PlatformError> => {
    const target = pipeOption.to ?? 'stdin';
    const from = pipeOption.from ?? 'stdout';
    const validatedFrom = from === 'stdout' || from === 'stderr' || from === 'all' ? Effect.succeed(from) : badArg(`SSH spawner does not support piping from ${from}`);
    return target === 'stdin' ? validatedFrom : badArg(`SSH spawner does not support piping to ${target}`);
};

const hasOutputSink = (output: ChildProcess.CommandOptions['stdout']) => Sink.isSink(isOutputConfig(output) ? output.stream : output);

const spawnPipeline = Effect.fnUntraced(function* (command: ChildProcess.PipedCommand, spawnStandard: (cmd: ChildProcess.StandardCommand) => Effect.Effect<ChildProcessSpawner.ChildProcessHandle, PlatformError.PlatformError, Scope.Scope>) {
    const { commands, pipeOptions } = NodeChildProcessSpawner.flattenCommand(command);
    const sources = yield* Effect.forEach(pipeOptions, validatePipeOption);
    const failure = Deferred.makeUnsafe<never, PlatformError.PlatformError>();
    const failPipeline = (cause: Cause.Cause<PlatformError.PlatformError>) => Deferred.failCause(failure, cause);
    const firstHandle = yield* spawnStandard(Array.headNonEmpty(commands));
    const stages = Array.zip(Array.window(commands, 2), sources);
    const { handles, feeders } = yield* Effect.reduce(
        stages,
        (): { readonly handles: Array.NonEmptyReadonlyArray<ChildProcessSpawner.ChildProcessHandle>; readonly feeders: readonly Fiber.Fiber<void>[] } => ({ handles: Array.make(firstHandle), feeders: [] }),
        Effect.fnUntraced(function* (acc, [[prevCommand, next], from]) {
            const prev = Array.lastNonEmpty(acc.handles);
            yield* prev.exitStatus.pipe(Effect.catchCause(failPipeline), Effect.asVoid, Effect.forkScoped);
            const other = from === 'stdout' ? 'stderr' : 'stdout';
            const shouldTrackFeeder = from !== 'all' && hasOutputSink(prevCommand.options[other]);
            const nextFeeders = shouldTrackFeeder ? [...acc.feeders, yield* prev[other].pipe(Stream.runDrain, Effect.catchCause(failPipeline), Effect.asVoid, Effect.forkScoped)] : acc.feeders;
            yield* prev[other].pipe(Stream.runDrain, Effect.ignore, Effect.forkScoped, Effect.asVoid, Effect.when(Effect.succeed(from !== 'all' && !shouldTrackFeeder)));
            const stdinOverrides = isStdinConfig(next.options.stdin) ? next.options.stdin : {};
            const nextHandle = yield* spawnStandard(ChildProcess.make(next.command, next.args, { ...next.options, stdin: { ...stdinOverrides, stream: prev[from] } }));
            return { handles: Array.append(acc.handles, nextHandle), feeders: nextFeeders };
        }),
    );
    const lastHandle = Array.lastNonEmpty(handles);
    const exitStatus = yield* failure.pipe(Deferred.await, Effect.raceFirst(lastHandle.exitStatus.pipe(Effect.tap(Fiber.awaitAll(feeders)), Effect.tap(failure.pipe(Deferred.poll, Effect.flatMap(Option.getOrElse(Function.constant(Effect.void))))))), Effect.cached);
    const isRunning = Effect.suspend(() => (Deferred.isDoneUnsafe(failure) ? failure.pipe(Deferred.await, Effect.as(false)) : lastHandle.isRunning));
    const kill = (killOptions?: ChildProcess.KillOptions) => Effect.forEach(handles.toReversed(), (handle) => Effect.ignore(handle.kill(killOptions)), { discard: true });
    const unref = Effect.map(
        Effect.forEach(handles, (handle) => handle.unref),
        (rerefs) => Effect.all(rerefs.toReversed(), { discard: true }),
    );
    return ChildProcessSpawner.makeHandle({ ...lastHandle, exitStatus, exitCode: exitStatus.pipe(exitCodeFromStatus), isRunning, stdin: firstHandle.stdin, kill, unref });
}, Mux.scoped);

const create = (deps: SpawnerDependencies, host: Host): ChildProcessSpawner.ChildProcessSpawner['Service'] => {
    const spawnStandard = Effect.fn('Ssh.spawner.spawn')(function* (cmd: ChildProcess.StandardCommand): Effect.fn.Return<ChildProcessSpawner.ChildProcessHandle, PlatformError.PlatformError, Scope.Scope> {
        const { options } = cmd;
        yield* badArg('SSH spawner does not support additionalFds').pipe(Effect.when(Effect.succeed(options.additionalFds !== undefined && Record.keys(options.additionalFds).length > 0)));
        yield* validateEnv(options.env);
        const stdinPlan = yield* resolveStdin(options.stdin);
        const applyStdout = yield* resolveOutput('stdout', options.stdout);
        const applyStderr = yield* resolveOutput('stderr', options.stderr);
        const words = yield* buildRemoteWords(cmd, host.shell);
        const masterPid = yield* deps.ensureMaster(host).pipe(Effect.mapError(mapSpawnerError(cmd.command)));
        const hasCustomKill = options.killSignal !== undefined || options.forceKillAfter !== undefined;
        const session = yield* Mux.exec(...deps.peer(host), words, { env: options.env, stdin: stdinPlan.input, format: host.shell, closeSignal: !hasCustomKill, timeout: deps.hostTimeout(host) }).pipe(Effect.mapError(mapSpawnerError(cmd.command)));
        const base = yield* toChildProcessHandle(session, { pid: Option.getOrUndefined(masterPid) });
        yield* Effect.addFinalizer(() => Effect.ignore(base.kill({ killSignal: options.killSignal, forceKillAfter: options.forceKillAfter }))).pipe(Effect.when(Effect.succeed(hasCustomKill)));
        const stdin = stdinPlan.wrap(base.stdin, session.write);
        const stdout = yield* applyStdout(base.stdout);
        const stderr = yield* applyStderr(base.stderr);
        return stdin === base.stdin && stdout === base.stdout && stderr === base.stderr ? base : ChildProcessSpawner.makeHandle({ ...base, stdin, stdout, stderr, all: Stream.merge(stdout, stderr) });
    }, Mux.scoped);
    return ChildProcessSpawner.make((command) => (ChildProcess.isStandardCommand(command) ? spawnStandard(command) : spawnPipeline(command, spawnStandard)));
};

// --- [COMPOSITION] ---------------------------------------------------------------------

const SshSpawner = {
    create,
    toProcessSignal,
} as const;

// --- [EXPORTS] -------------------------------------------------------------------------

export { SshSpawner };
