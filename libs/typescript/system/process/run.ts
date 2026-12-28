import { Bytes, Chunk, Duration, Effect, Fiber, flow, Latch, type PlatformError, Predicate, Record, Ref, type Scope, Stream, Struct } from 'effect';
import { ChildProcess, type ChildProcessSpawner, type CommandLine } from 'effect/process';
import { ProcessError } from '#/errors';
import { PipelineSpawner } from '#/pipeline-spawner';
import { ProcessResult } from '#/result';

// --- [VALUES] --------------------------------------------------------------------------

const OUTPUTS = ['stdout', 'stderr'] as const;

// --- [OPERATIONS] ----------------------------------------------------------------------

const runProcess = Effect.fn('runProcess')(function* <E = never, R = never>(
    target: ChildProcess.Command | readonly [program: string, ...args: readonly CommandLine.Word[]],
    options: ChildProcess.CommandOptions & {
        readonly timeout?: Duration.Input | undefined;
        readonly isDispatched?: (() => boolean) | undefined;
        readonly accepts?: Predicate.Predicate<ProcessResult> | undefined;
        readonly capture?: readonly (typeof OUTPUTS)[number][] | undefined;
        readonly onLine?: ((line: string, from: (typeof OUTPUTS)[number]) => Effect.Effect<void, E, R>) | undefined;
    } = {},
): Effect.fn.Return<ProcessResult, ProcessError | PlatformError.PlatformError | NoInfer<E>, ChildProcessSpawner.ChildProcessSpawner | Scope.Scope | NoInfer<R>> {
    const { timeout = Duration.infinity, accepts = (result) => result.hasExitCode(0), capture = OUTPUTS, onLine, isDispatched, ...defaults } = options;
    const { spawn, describe, additionalFds, ...location } = yield* PipelineSpawner.prepare(ChildProcess.isCommand(target) ? target : ChildProcess.make(target[0], target.slice(1)), defaults);
    const subject = describe();
    const after = Duration.fromInputUnsafe(timeout);
    yield* Effect.annotateCurrentSpan(ProcessError.attributes({ subject, ...location }));
    const buffers = yield* Effect.all(Struct.Record(OUTPUTS, Ref.make(Chunk.empty<Uint8Array>())));
    const started = Duration.Equivalence(after, Duration.infinity) ? undefined : yield* Latch.make();
    const run = Effect.gen(function* () {
        const handle = yield* spawn;
        yield* started?.open ?? Effect.void;
        const readers = OUTPUTS.map((from) => {
            const stream = capture.includes(from) ? Stream.mapArrayEffect(handle[from], (parts) => Effect.as(Ref.update(buffers[from], Chunk.appendAll(Chunk.fromArrayUnsafe(parts))), parts)) : handle[from];
            return onLine === undefined
                ? Stream.runDrain(stream)
                : stream.pipe(
                      Stream.decodeText,
                      Stream.splitLines,
                      Stream.runForEach((line) => onLine(line, from)),
                  );
        });
        const descriptors = Record.collect(additionalFds ?? {}, (name, fd) => (!Predicate.isNumber(fd) && fd.type !== 'input' ? ChildProcess.parseFdName(name) : undefined)).filter(Predicate.isNotUndefined);
        const [status] = yield* Effect.all([handle.exitStatus, ...readers, ...descriptors.map((fd) => Stream.runDrain(handle.getOutputFd(fd)))], { concurrency: 'unbounded' });
        return status;
    });
    const reason = yield* started === undefined
        ? run
        : Effect.acquireUseRelease(Effect.forkChild(run, { startImmediately: true }), (child) => Effect.timeoutOrElse(Fiber.join(child), { duration: after, orElse: () => Effect.succeed({ _tag: started.isOpen() || isDispatched?.() === true ? 'TimedOut' : 'StartTimedOut', after } as const) }), Fiber.interrupt);
    yield* Effect.annotateCurrentSpan(ProcessError.attributes({ reason }));
    const bytes = Record.map(yield* Effect.all(Record.map(buffers, Ref.get)), flow(Chunk.toReadonlyArray, Bytes.concat));
    const result = 'after' in reason ? yield* ProcessError.of(reason, subject, undefined, { ...location, ...Record.map(bytes, (data) => new TextDecoder().decode(data)) }) : new ProcessResult({ subject, ...location, status: reason, stdoutBytes: bytes.stdout, stderrBytes: bytes.stderr });
    return accepts(result) ? result : yield* result.toError();
}, Effect.scoped);

// --- [EXPORTS] -------------------------------------------------------------------------

export { runProcess };
