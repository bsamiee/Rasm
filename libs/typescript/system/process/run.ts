import { ATTR_PROCESS_COMMAND_LINE } from '@opentelemetry/semantic-conventions/incubating';
import { Cause, Duration, Effect, Equal, Function, Match, Stream } from 'effect';
import { ChildProcess, CommandLine } from 'effect/process';
import { ExitError } from '#/errors';
import { spawn } from '#/spawn';

// --- [CONSTANTS] -----------------------------------------------------------------------

const UTF8 = new TextDecoder();

// --- [OPERATIONS] ----------------------------------------------------------------------

const display = (command: ChildProcess.Command): string =>
    Match.valueTags(command, {
        StandardCommand: (stage) => CommandLine.display([stage.command, ...stage.args]),
        PipedCommand: (piped) => `${display(piped.left)} | ${display(piped.right)}`,
    });

const captureOutput = <A>(name: string, decode: (stdout: Uint8Array) => A) =>
    Effect.fn(name)(function* (target: readonly [program: string, ...args: readonly CommandLine.Word[]] | ChildProcess.Command, { within = Duration.infinity, ...options }: ChildProcess.CommandOptions & { readonly within?: Duration.Input | undefined } = {}) {
        const command = ChildProcess.isCommand(target) ? display(target) : CommandLine.display(target);
        const limit = Duration.fromInputUnsafe(within);
        yield* Effect.annotateCurrentSpan(ATTR_PROCESS_COMMAND_LINE, command);
        const handle = yield* spawn(target, { stdin: 'ignore', ...(Duration.isLessThan(limit, Duration.infinity) ? { forceKillAfter: Duration.millis(100) } : { detached: false }), ...options });
        const { stdout, stderr } = yield* Effect.all({ stdout: Stream.mkUint8Array(handle.stdout), stderr: handle.stderr.pipe(Stream.decodeText, Stream.mkString), reason: handle.exitStatus }, { concurrency: 'unbounded' }).pipe(
            Effect.timeoutOrElse({ duration: limit, orElse: () => new Cause.TimeoutError(`${command} timed out after ${Duration.format(limit)}`) }),
            Effect.tap(({ reason }) => Effect.annotateCurrentSpan(ExitError.attributes(reason))),
            Effect.filterOrFail(
                ({ reason }) => Equal.equals(reason, { _tag: 'Exited', code: 0 }),
                (exited) => ExitError.of({ ...exited, command, stdout: UTF8.decode(exited.stdout) }),
            ),
        );
        return { command, stdout: decode(stdout), stderr };
    }, Effect.scoped);

// --- [COMPOSITION] ---------------------------------------------------------------------

const run = Object.assign(
    captureOutput('run', (stdout) => UTF8.decode(stdout)),
    { bytes: captureOutput('run.bytes', Function.identity) },
);

// --- [EXPORTS] -------------------------------------------------------------------------

export { run };
