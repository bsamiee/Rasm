import { Bytes, Chunk, Duration, Effect, flow, Latch, type PlatformError, type Predicate, Record, Ref, type Scope, Stream, Struct } from 'effect';
import { ChildProcess, type ChildProcessSpawner, type CommandLine } from 'effect/process';
import { ProcessError } from '#/errors';
import { inheritProcess } from '#/inheritance';
import { ProcessResult } from '#/result';

// --- [VALUES] --------------------------------------------------------------------------

const OUTPUTS = ['stdout', 'stderr'] as const;

// --- [OPERATIONS] ----------------------------------------------------------------------

const runProcess = Effect.fn('runProcess')(function* <E = never, R = never>(
    target: ChildProcess.Command | readonly [program: string, ...args: readonly CommandLine.Word[]],
    {
        timeout = Duration.infinity,
        accepts = (result) => result.hasExitCode(0),
        capture = OUTPUTS,
        onLine,
        isDispatched,
        extendEnv = true,
        forceKillAfter = '5 seconds',
        ...defaults
    }: ChildProcess.CommandOptions & {
        readonly timeout?: Duration.Input | undefined;
        readonly isDispatched?: (() => boolean) | undefined;
        readonly accepts?: Predicate.Predicate<ProcessResult> | undefined;
        readonly capture?: readonly (typeof OUTPUTS)[number][] | undefined;
        readonly onLine?: ((line: string, from: (typeof OUTPUTS)[number]) => Effect.Effect<void, E, R>) | undefined;
    } = {},
): Effect.fn.Return<ProcessResult, ProcessError | PlatformError.PlatformError | NoInfer<E>, ChildProcessSpawner.ChildProcessSpawner | Scope.Scope | NoInfer<R>> {
    const { command, subject, descriptors, ...location } = yield* inheritProcess(ChildProcess.isCommand(target) ? target : ChildProcess.make(target[0], target.slice(1)), { ...defaults, extendEnv, forceKillAfter });
    const after = Duration.fromInputUnsafe(timeout);
    yield* Effect.annotateCurrentSpan(ProcessError.attributes({ subject, ...location }));
    const buffers = yield* Effect.all(Struct.Record(OUTPUTS, Ref.make(Chunk.empty<Uint8Array>())));
    const started = yield* Latch.make();
    const run = Effect.gen(function* () {
        const handle = yield* Effect.flatten(command);
        yield* started.open;
        const readers = OUTPUTS.map((from) => {
            const stream = capture.includes(from) ? Stream.tap(handle[from], (bytes) => Ref.update(buffers[from], Chunk.append(bytes))) : handle[from];
            return onLine === undefined
                ? Stream.runDrain(stream)
                : stream.pipe(
                      Stream.decodeText,
                      Stream.splitLines,
                      Stream.runForEach((line) => onLine(line, from)),
                  );
        });
        const [status] = yield* Effect.all([handle.exitStatus, ...readers, ...Array.from(descriptors, (fd) => Stream.runDrain(handle.getOutputFd(fd)))], { concurrency: 'unbounded' });
        return status;
    });
    const deadline = Effect.map(Effect.sleep(after), () => ({ _tag: started.isOpen() || isDispatched?.() === true ? 'TimedOut' : 'StartTimedOut', after }) as const);
    const reason = yield* Duration.Equivalence(after, Duration.infinity) ? run : Effect.raceFirst(run, deadline);
    yield* Effect.annotateCurrentSpan(ProcessError.attributes({ reason }));
    const bytes = Record.map(yield* Effect.all(Record.map(buffers, Ref.get)), flow(Chunk.toReadonlyArray, Bytes.concat));
    const result = 'after' in reason ? yield* ProcessError.of(reason, subject, undefined, { ...location, ...Record.map(bytes, (data) => new TextDecoder().decode(data)) }) : new ProcessResult({ subject, ...location, status: reason, stdoutBytes: bytes.stdout, stderrBytes: bytes.stderr });
    return accepts(result) ? result : yield* result.toError();
}, Effect.scoped);

// --- [EXPORTS] -------------------------------------------------------------------------

export { runProcess };
