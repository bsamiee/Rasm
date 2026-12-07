import { ATTR_PROCESS_COMMAND_LINE } from '@opentelemetry/semantic-conventions/incubating';
import { Cause, Duration, Effect, Equal, Match, Stream, Struct } from 'effect';
import { ChildProcess, CommandLine } from 'effect/process';
import { ExitError } from '#/errors';
import { spawn } from '#/spawn';

// --- [OPERATIONS] ----------------------------------------------------------------------

const display = (command: ChildProcess.Command): string =>
    Match.valueTags(command, {
        StandardCommand: (stage) => CommandLine.display([stage.command, ...stage.args]),
        PipedCommand: (piped) => `${display(piped.left)} | ${display(piped.right)}`,
    });

// --- [COMPOSITION] ---------------------------------------------------------------------

const run = Effect.fn('run')(function* (target: readonly [program: string, ...args: readonly CommandLine.Word[]] | ChildProcess.Command, { within = Duration.infinity, ...options }: ChildProcess.CommandOptions & { readonly within?: Duration.Input | undefined } = {}) {
    const command = ChildProcess.isCommand(target) ? display(target) : CommandLine.display(target);
    const limit = Duration.fromInputUnsafe(within);
    yield* Effect.annotateCurrentSpan(ATTR_PROCESS_COMMAND_LINE, command);
    const handle = yield* spawn(target, { stdin: 'ignore', ...(Duration.isLessThan(limit, Duration.infinity) ? { forceKillAfter: Duration.millis(100) } : { detached: false }), ...options });
    return yield* Effect.all({ bytes: Stream.mkUint8Array(handle.stdout), stderr: handle.stderr.pipe(Stream.decodeText, Stream.mkString), reason: handle.exitStatus }, { concurrency: 'unbounded' }).pipe(
        Effect.timeoutOrElse({ duration: limit, orElse: () => new Cause.TimeoutError(`${command} timed out after ${Duration.format(limit)}`) }),
        Effect.tap(({ reason }) => Effect.annotateCurrentSpan(ExitError.attributes(reason))),
        Effect.map((exited) => ({ ...exited, command, stdout: new TextDecoder().decode(exited.bytes) })),
        Effect.filterOrFail(({ reason }) => Equal.equals(reason, { _tag: 'Exited', code: 0 }), ExitError.of),
        Effect.map(Struct.omit(['reason'])),
    );
}, Effect.scoped);

// --- [EXPORTS] -------------------------------------------------------------------------

export { run };
