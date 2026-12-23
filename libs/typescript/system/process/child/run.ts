import { ATTR_PROCESS_COMMAND_LINE } from '@opentelemetry/semantic-conventions/incubating';
import { Cause, Duration, Effect, Match, Stream } from 'effect';
import { ChildProcess, CommandLine } from 'effect/process';
import { spawn } from '#/child/spawn';
import { ExitError } from '#/errors';

// --- [OPERATIONS] ----------------------------------------------------------------------

const display = (command: ChildProcess.Command): string => Match.valueTags(command, { StandardCommand: (stage) => CommandLine.display([stage.command, ...stage.args]), PipedCommand: (piped) => `${display(piped.left)} | ${display(piped.right)}` });

const run = Effect.fn('run')(function* (target: readonly [program: string, ...args: readonly CommandLine.Word[]] | ChildProcess.Command, { within = Duration.infinity, ...options }: ChildProcess.CommandOptions & { readonly within?: Duration.Input | undefined } = {}) {
    const subject = ChildProcess.isCommand(target) ? display(target) : CommandLine.display(target);
    const limit = Duration.fromInputUnsafe(within);
    yield* Effect.annotateCurrentSpan(ATTR_PROCESS_COMMAND_LINE, subject);
    const handle = yield* spawn(target, { stdin: 'ignore', forceKillAfter: Duration.millis(100), ...options });
    const { bytes, stderr, reason } = yield* Effect.all({ bytes: Stream.mkUint8Array(handle.stdout), stderr: handle.stderr.pipe(Stream.decodeText, Stream.mkString), reason: handle.exitStatus }, { concurrency: 'unbounded' }).pipe(
        Effect.timeoutOrElse({ duration: limit, orElse: () => new Cause.TimeoutError(`${subject} timed out after ${Duration.format(limit)}`) }),
    );
    yield* Effect.annotateCurrentSpan(ExitError.attributes(reason));
    const stdout = yield* Stream.make(bytes).pipe(Stream.decodeText, Stream.mkString);
    const { cwd = options.cwd } = ChildProcess.isCommand(target) && ChildProcess.isStandardCommand(target) ? target.options : options;
    return yield* reason._tag === 'Exited' && reason.code === 0 ? Effect.succeed({ bytes, stderr, subject, stdout }) : ExitError.of({ subject, reason, stdout, stderr, ...(cwd !== undefined && { cwd }) });
}, Effect.scoped);

// --- [EXPORTS] -------------------------------------------------------------------------

export { run };
