import { Cause, Duration, Effect, Stream } from 'effect';
import { type ChildProcess, CommandLine } from 'effect/process';
import { ExitError } from '#/error';
import { spawn } from '#/spawn';

// --- [OPERATIONS] ----------------------------------------------------------------------

const run = Effect.fn('run')(function* (argv: readonly [program: string, ...args: readonly CommandLine.Word[]], options?: ChildProcess.CommandOptions & { readonly within?: Duration.Input | undefined }) {
    const { within = Duration.infinity, ...commandOptions } = options ?? {};
    const command = CommandLine.display(argv);
    const deadline = Duration.fromInputUnsafe(within);
    const bounded = Duration.isLessThan(deadline, Duration.infinity);
    const handle = yield* spawn(argv, { stdin: 'ignore', detached: bounded ? undefined : false, forceKillAfter: bounded ? Duration.millis(100) : undefined, ...commandOptions });
    const collected = Effect.all([handle.stdout.pipe(Stream.decodeText, Stream.mkString), handle.stderr.pipe(Stream.decodeText, Stream.mkString), handle.exitCode], { concurrency: 'unbounded' });
    const [stdout, stderr, code] = yield* bounded ? collected.pipe(Effect.timeoutOrElse({ duration: deadline, orElse: () => new Cause.TimeoutError(`${command} timed out after ${Duration.format(deadline)}`) })) : collected;
    const exited = { command, code, stdout, stderr } as const;
    return code === 0 ? exited : yield* ExitError.of(exited);
}, Effect.scoped);

// --- [EXPORTS] -------------------------------------------------------------------------

export { run };
