import { ATTR_PROCESS_COMMAND_LINE } from '@opentelemetry/semantic-conventions/incubating';
import { Cause, Duration, Effect, Equal, Match, Stream, Struct } from 'effect';
import { ChildProcess, CommandLine } from 'effect/process';
import { spawn } from '#/child/spawn';
import { ExitError } from '#/errors';

// --- [OPERATIONS] ----------------------------------------------------------------------

const display = (command: ChildProcess.Command): string =>
    Match.valueTags(command, {
        StandardCommand: (stage) => CommandLine.display([stage.command, ...stage.args]),
        PipedCommand: (piped) => `${display(piped.left)} | ${display(piped.right)}`,
    });

// --- [COMPOSITION] ---------------------------------------------------------------------

const run = Effect.fn('run')(function* (target: readonly [program: string, ...args: readonly CommandLine.Word[]] | ChildProcess.Command, { within = Duration.infinity, ...options }: ChildProcess.CommandOptions & { readonly within?: Duration.Input | undefined } = {}) {
    const subject = ChildProcess.isCommand(target) ? display(target) : CommandLine.display(target);
    const limit = Duration.fromInputUnsafe(within);
    yield* Effect.annotateCurrentSpan(ATTR_PROCESS_COMMAND_LINE, subject);
    const handle = yield* spawn(target, { stdin: 'ignore', ...(Duration.isLessThan(limit, Duration.infinity) ? { forceKillAfter: Duration.millis(100) } : { detached: false }), ...options });
    return yield* Effect.all({ bytes: Stream.mkUint8Array(handle.stdout), stderr: handle.stderr.pipe(Stream.decodeText, Stream.mkString), reason: handle.exitStatus }, { concurrency: 'unbounded' }).pipe(
        Effect.timeoutOrElse({ duration: limit, orElse: () => new Cause.TimeoutError(`${subject} timed out after ${Duration.format(limit)}`) }),
        Effect.tap(({ reason }) => Effect.annotateCurrentSpan(ExitError.attributes(reason))),
        Effect.flatMap((exited) =>
            Stream.make(exited.bytes).pipe(
                Stream.decodeText,
                Stream.mkString,
                Effect.map((stdout) => ({ ...exited, subject, stdout })),
            ),
        ),
        Effect.filterOrFail(({ reason }) => Equal.equals(reason, { _tag: 'Exited', code: 0 }), ExitError.of),
        Effect.map(Struct.omit(['reason'])),
    );
}, Effect.scoped);

// --- [EXPORTS] -------------------------------------------------------------------------

export { run };
