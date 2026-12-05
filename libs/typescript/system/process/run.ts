import { Cause, Duration, Effect, Function, type PlatformError, Stream } from 'effect';
import { ChildProcess, type ChildProcessSpawner, CommandLine } from 'effect/process';
import { ExitError } from '#/error';
import { spawn } from '#/spawn';

// --- [TYPES] ---------------------------------------------------------------------------

interface RunOutput<A> {
    readonly command: string;
    readonly stdout: A;
    readonly stderr: string;
}

interface Runner<A> {
    (argv: readonly [program: string, ...args: readonly CommandLine.Word[]], options?: ChildProcess.CommandOptions & { readonly within?: Duration.Input | undefined }): Effect.Effect<RunOutput<A>, ExitError | Cause.TimeoutError | PlatformError.PlatformError, ChildProcessSpawner.ChildProcessSpawner>;
    (command: ChildProcess.Command, options?: { readonly within?: Duration.Input | undefined }): Effect.Effect<RunOutput<A>, ExitError | Cause.TimeoutError | PlatformError.PlatformError, ChildProcessSpawner.ChildProcessSpawner>;
}

interface Run extends Runner<string> {
    readonly bytes: Runner<Uint8Array>;
}

// --- [OPERATIONS] ----------------------------------------------------------------------

const formatCommand = (command: ChildProcess.Command): string => (ChildProcess.isStandardCommand(command) ? CommandLine.display([command.command, ...command.args]) : `${formatCommand(command.left)} | ${formatCommand(command.right)}`);

const applyDefaults = (command: ChildProcess.Command, bounded: boolean, root: boolean): ChildProcess.Command =>
    ChildProcess.isStandardCommand(command)
        ? ChildProcess.make(command.command, command.args, {
              ...command.options,
              ...(root && command.options.stdin === undefined ? { stdin: 'ignore' } : {}),
              ...(command.options.detached === undefined ? { detached: bounded ? undefined : false } : {}),
              ...(command.options.forceKillAfter === undefined ? { forceKillAfter: bounded ? Duration.millis(100) : undefined } : {}),
          })
        : ChildProcess.pipeTo(applyDefaults(command.left, bounded, root), applyDefaults(command.right, bounded, false), command.options);

const makeRunner = <A>(spanName: string, readStdout: (stream: Stream.Stream<Uint8Array, PlatformError.PlatformError>) => Effect.Effect<A, PlatformError.PlatformError>, toFailureStdout: (stdout: A) => string): Runner<A> =>
    Effect.fn(spanName)(function* (target: readonly [program: string, ...args: readonly CommandLine.Word[]] | ChildProcess.Command, options?: ChildProcess.CommandOptions & { readonly within?: Duration.Input | undefined }) {
        const { within = Duration.infinity, ...commandOptions } = options ?? {};
        const deadline = Duration.fromInputUnsafe(within);
        const bounded = Duration.isLessThan(deadline, Duration.infinity);
        const command = ChildProcess.isCommand(target) ? formatCommand(target) : CommandLine.display(target);
        const handle = yield* ChildProcess.isCommand(target) ? spawn(applyDefaults(target, bounded, true)) : spawn(target, { stdin: 'ignore', detached: bounded ? undefined : false, forceKillAfter: bounded ? Duration.millis(100) : undefined, ...commandOptions });
        const collected = Effect.all([readStdout(handle.stdout), handle.stderr.pipe(Stream.decodeText, Stream.mkString), handle.exitStatus], { concurrency: 'unbounded' });
        const [stdout, stderr, status] = yield* bounded ? collected.pipe(Effect.timeoutOrElse({ duration: deadline, orElse: () => new Cause.TimeoutError(`${command} timed out after ${Duration.format(deadline)}`) })) : collected;
        return status._tag === 'Exited' && status.code === 0 ? { command, stdout, stderr } : yield* ExitError.of({ command, reason: status, stdout: toFailureStdout(stdout), stderr });
    }, Effect.scoped);

const run: Run = Object.assign(
    makeRunner('run', (stream) => stream.pipe(Stream.decodeText, Stream.mkString), Function.identity),
    { bytes: makeRunner('run.bytes', Stream.mkUint8Array, (bytes) => new TextDecoder().decode(bytes)) },
);

// --- [EXPORTS] -------------------------------------------------------------------------

export { run };
