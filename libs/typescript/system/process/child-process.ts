import { type Array, Cause, Duration, Effect, Stream } from 'effect';
import { type ChildProcess, CommandLine } from 'effect/process';
import { ExitError } from '#/error';
import { spawn } from '#/spawn';

// --- [OPERATIONS] ----------------------------------------------------------------------

const run = Effect.fn('run')(function* (argv: Array.NonEmptyReadonlyArray<string>, { within = Duration.infinity, ...options }: ChildProcess.CommandOptions & { readonly within?: Duration.Input | undefined } = {}) {
    const command = CommandLine.display(argv);
    const deadline = Duration.fromInputUnsafe(within);
    const bounded = Duration.isFinite(deadline);
    const handle = yield* spawn(argv, { stdin: 'ignore', forceKillAfter: bounded ? '100 millis' : undefined, ...options, detached: bounded ? undefined : false });
    const [stdout, stderr, code] = yield* Effect.all([handle.stdout.pipe(Stream.decodeText, Stream.mkString), handle.stderr.pipe(Stream.decodeText, Stream.mkString), handle.exitCode], { concurrency: 'unbounded' }).pipe(
        Effect.timeoutOrElse({ duration: deadline, orElse: () => new Cause.TimeoutError(`${command} ran past ${Duration.format(deadline)}`) }),
    );
    const exited = { command, code, stdout, stderr };
    return code === 0 ? exited : yield* ExitError.of(exited);
}, Effect.scoped);

// --- [EXPORTS] -------------------------------------------------------------------------

export { run };
