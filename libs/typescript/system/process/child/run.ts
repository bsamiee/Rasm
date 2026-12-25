import { ATTR_PROCESS_COMMAND_LINE } from '@opentelemetry/semantic-conventions/incubating';
import { Cause, Duration, Effect, Match, type Predicate, Stream } from 'effect';
import { ChildProcess, type ChildProcessSpawner, CommandLine } from 'effect/process';
import { spawn } from '#/child/spawn';
import { ExitError } from '#/errors';

// --- [OPERATIONS] ----------------------------------------------------------------------

const display = (command: ChildProcess.Command): string => Match.valueTags(command, { StandardCommand: (stage) => CommandLine.display([stage.command, ...stage.args]), PipedCommand: (piped) => `${display(piped.left)} | ${display(piped.right)}` });

const run = Effect.fn('run')(function* (
    target: Parameters<typeof spawn>[0],
    {
        within = Duration.infinity,
        accepts = ({ reason }) => reason._tag === 'Exited' && reason.code === 0,
        ...options
    }: ChildProcess.CommandOptions & { readonly within?: Duration.Input | undefined; readonly accepts?: Predicate.Predicate<{ readonly reason: ChildProcessSpawner.ExitStatus; readonly stdout: string; readonly stderr: string }> | undefined } = {},
) {
    const subject = ChildProcess.isCommand(target) ? display(target) : CommandLine.display(target);
    const limit = Duration.fromInputUnsafe(within);
    yield* Effect.annotateCurrentSpan(ATTR_PROCESS_COMMAND_LINE, subject);
    const handle = yield* spawn(target, { stdin: 'ignore', forceKillAfter: Duration.millis(100), ...options });
    const { bytes, stderr, reason } = yield* Effect.all({ bytes: Stream.mkUint8Array(handle.stdout), stderr: handle.stderr.pipe(Stream.decodeText, Stream.mkString), reason: handle.exitStatus }, { concurrency: 'unbounded' }).pipe(
        Effect.timeoutOrElse({ duration: limit, orElse: () => new Cause.TimeoutError(`${subject} timed out after ${Duration.format(limit)}`) }),
    );
    yield* Effect.annotateCurrentSpan(ExitError.attributes(reason));
    const { cwd = options.cwd } = ChildProcess.isCommand(target) && ChildProcess.isStandardCommand(target) ? target.options : options;
    const ended = { subject, reason, stdout: new TextDecoder().decode(bytes), stderr };
    return yield* accepts(ended) ? Effect.succeed({ ...ended, bytes }) : ExitError.of({ ...ended, ...(cwd !== undefined && { cwd }) });
}, Effect.scoped);

// --- [EXPORTS] -------------------------------------------------------------------------

export { run };
