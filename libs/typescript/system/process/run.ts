import { ATTR_PROCESS_COMMAND_LINE } from '@opentelemetry/semantic-conventions/incubating';
import { Bytes, Chunk, Duration, Effect, flow, Match, type PlatformError, type Predicate, Record, Ref, Stream } from 'effect';
import { ChildProcess, type ChildProcessSpawner, CommandLine } from 'effect/process';
import { ProcessError } from '#/errors';
import { ProcessInheritance } from '#/inheritance';
import { ProcessResult } from '#/result';

// --- [TYPES] ---------------------------------------------------------------------------

type Options<E, R> = ChildProcess.CommandOptions & { readonly timeout?: Duration.Input | undefined; readonly accepts?: Predicate.Predicate<ProcessResult> | undefined; readonly onLine?: ((line: string, from: 'stdout' | 'stderr') => Effect.Effect<void, E, R>) | undefined };

// --- [OPERATIONS] ----------------------------------------------------------------------

const display = (command: ChildProcess.Command): string => Match.valueTags(command, { StandardCommand: (stage) => CommandLine.display([stage.command, ...stage.args]), PipedCommand: ({ left, right }) => `${display(left)} | ${display(right)}` });

const runProcess: <E = never, R = never>(target: ChildProcess.Command | readonly [program: string, ...args: readonly CommandLine.Word[]], options?: Options<E, R>) => Effect.Effect<ProcessResult, ProcessError | PlatformError.PlatformError | NoInfer<E>, ChildProcessSpawner.ChildProcessSpawner | NoInfer<R>> = Effect.fn(
    'runProcess',
)(function* <E, R>(target: ChildProcess.Command | readonly [program: string, ...args: readonly CommandLine.Word[]], { timeout = Duration.infinity, accepts = (result) => result.hasExitCode(0), onLine, stdin = 'ignore', extendEnv = true, forceKillAfter = '5 seconds', ...options }: Options<E, R> = {}) {
    const command = ChildProcess.isCommand(target) ? target : ChildProcess.make(target[0], target.slice(1));
    const { cwd = options.cwd } = ChildProcess.isStandardCommand(command) ? command.options : options;
    const subject = display(command);
    const limit = Duration.fromInputUnsafe(timeout);
    yield* Effect.annotateCurrentSpan(ATTR_PROCESS_COMMAND_LINE, subject);
    const output = yield* Effect.all({ stdout: Ref.make(Chunk.empty<Uint8Array>()), stderr: Ref.make(Chunk.empty<Uint8Array>()) });
    const timeoutReason = yield* Ref.make<'StartTimedOut' | 'TimedOut'>('StartTimedOut');
    const read = (handle: ChildProcessSpawner.ChildProcessHandle, from: 'stdout' | 'stderr') =>
        handle[from].pipe(
            Stream.tap((bytes) => Ref.update(output[from], Chunk.append(bytes))),
            onLine === undefined
                ? Stream.runDrain
                : flow(
                      Stream.decodeText,
                      Stream.splitLines,
                      Stream.runForEach((line) => onLine(line, from)),
                  ),
        );
    const reason = yield* command.pipe(
        Effect.provide(ProcessInheritance.layer({ ...options, stdin, extendEnv, forceKillAfter })),
        Effect.tap(() => Ref.set(timeoutReason, 'TimedOut')),
        Effect.flatMap((handle) => Effect.all([handle.exitStatus, read(handle, 'stdout'), read(handle, 'stderr')], { concurrency: 'unbounded' })),
        Effect.map(([status]) => status),
        Effect.timeoutOrElse({ duration: limit, orElse: () => Effect.map(Ref.get(timeoutReason), (_tag) => ({ _tag, after: limit })) }),
    );
    yield* Effect.annotateCurrentSpan(ProcessError.attributes({ reason }));
    const { stdout, stderr } = yield* Effect.all(Record.map(output, flow(Ref.get, Effect.map(flow(Chunk.toReadonlyArray, Bytes.concat)))));
    const fields = { stderr: new TextDecoder().decode(stderr), ...(cwd !== undefined && { cwd }) };
    return yield* 'after' in reason ? ProcessError.of(reason, subject, undefined, { ...fields, stdout: new TextDecoder().decode(stdout) }) : Effect.filterOrFail(Effect.succeed(new ProcessResult({ ...fields, subject, status: reason, stdoutBytes: stdout })), accepts, (result) => result.toError());
}, Effect.scoped);

// --- [EXPORTS] -------------------------------------------------------------------------

export { runProcess };
