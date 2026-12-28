import { Bytes, Chunk, Duration, Effect, flow, Match, type PlatformError, Predicate, Record, Ref, type Scope, Stream, Struct, UndefinedOr } from 'effect';
import { ChildProcess, type ChildProcessSpawner, CommandLine } from 'effect/process';
import { ProcessError } from '#/errors';
import { inheritProcess } from '#/inheritance';
import { ProcessResult } from '#/result';

// --- [VALUES] --------------------------------------------------------------------------

const OUTPUTS = ['stdout', 'stderr'] as const;
const decoder = new TextDecoder();

// --- [OPERATIONS] ----------------------------------------------------------------------

const runProcess = Effect.fn('runProcess')(function* <E = never, R = never>(
    target: ChildProcess.Command | readonly [program: string, ...args: readonly CommandLine.Word[]],
    {
        timeout = Duration.infinity,
        accepts = (result) => result.hasExitCode(0),
        capture = OUTPUTS,
        onLine,
        extendEnv = true,
        forceKillAfter = '5 seconds',
        ...defaults
    }: ChildProcess.CommandOptions & {
        readonly timeout?: Duration.Input | undefined;
        readonly accepts?: Predicate.Predicate<ProcessResult> | undefined;
        readonly capture?: readonly (typeof OUTPUTS)[number][] | undefined;
        readonly onLine?: ((line: string, from: (typeof OUTPUTS)[number]) => Effect.Effect<void, E, R>) | undefined;
    } = {},
): Effect.fn.Return<ProcessResult, ProcessError | PlatformError.PlatformError | NoInfer<E>, ChildProcessSpawner.ChildProcessSpawner | Scope.Scope | NoInfer<R>> {
    const { command, subject, cwd, descriptors } = prepare(ChildProcess.isCommand(target) ? target : ChildProcess.make(target[0], target.slice(1)), defaults);
    const location = UndefinedOr.map(cwd, (directory) => ({ cwd: directory }));
    const after = Duration.fromInputUnsafe(timeout);
    yield* Effect.annotateCurrentSpan(ProcessError.attributes({ subject, ...location }));
    const buffers = yield* Effect.all(Struct.Record(OUTPUTS, Ref.make(Chunk.empty<Uint8Array>())));
    const phase = yield* Ref.make<'StartTimedOut' | 'TimedOut'>('StartTimedOut');
    const run = command.pipe(
        Effect.provide(inheritProcess({ ...defaults, extendEnv, forceKillAfter })),
        Effect.tap(Ref.set(phase, 'TimedOut')),
        Effect.flatMap((handle) => {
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
            return Effect.all([handle.exitStatus, ...readers, ...Array.from(descriptors, (fd) => Stream.runDrain(handle.getOutputFd(fd)))], { concurrency: 'unbounded' });
        }),
        Effect.map(([status]) => status),
    );
    const deadline = Ref.get(phase).pipe(
        Effect.map((_tag) => ({ _tag, after })),
        Effect.delay(after),
    );
    const reason = yield* Duration.Equivalence(after, Duration.infinity) ? run : Effect.raceFirst(run, deadline);
    yield* Effect.annotateCurrentSpan(ProcessError.attributes({ reason }));
    const bytes = yield* Effect.all(Record.map(buffers, flow(Ref.get, Effect.map(flow(Chunk.toReadonlyArray, Bytes.concat)))));
    const result = 'after' in reason ? yield* ProcessError.of(reason, subject, undefined, { ...location, ...Record.map(bytes, (data) => decoder.decode(data)) }) : new ProcessResult({ subject, ...location, status: reason, stdoutBytes: bytes.stdout, stderrBytes: bytes.stderr });
    return accepts(result) ? result : yield* result.toError();
}, Effect.scoped);

const prepare = (command: ChildProcess.Command, defaults: ChildProcess.CommandOptions, to?: ChildProcess.PipeToOption): { readonly command: ChildProcess.Command; readonly subject: string; readonly cwd: ChildProcess.CommandOptions['cwd']; readonly descriptors: ReadonlySet<number> } =>
    Match.valueTags(command, {
        PipedCommand: ({ left, right, options }) => {
            const source = prepare(left, defaults, to);
            const destination = prepare(right, defaults, options.to ?? 'stdin');
            return { ...destination, subject: `${source.subject} | ${destination.subject}`, command: ChildProcess.pipeTo(source.command, destination.command, options) };
        },
        StandardCommand: (stage) => {
            const incoming = ChildProcess.parseFdName(to ?? 'stdin');
            const { cwd = defaults.cwd, stdin = defaults.stdin ?? 'ignore', additionalFds = defaults.additionalFds } = stage.options;
            const source = Predicate.hasProperty(stdin, 'stream') ? stdin.stream : stdin;
            const stream = source === 'pipe' || source === 'overlapped' ? Stream.empty : source;
            const input = to !== undefined && incoming === undefined ? stage.options.stdin : stream;
            const fds = UndefinedOr.map(additionalFds, (entries) => Record.map(entries, (fd, name) => (Predicate.isNumber(fd) || fd.type === 'output' || fd.stream !== undefined || ChildProcess.parseFdName(name) === incoming ? fd : { ...fd, stream: Stream.empty })));
            const outputs = Record.collect(fds ?? {}, (name, fd) => {
                const index = ChildProcess.parseFdName(name);
                return !Predicate.isNumber(fd) && (fd.type === 'duplex' || (fd.type === 'output' && index !== incoming)) ? index : undefined;
            });
            return {
                command: ChildProcess.make(stage.command, stage.args, { ...stage.options, stdin: Predicate.hasProperty(stdin, 'stream') ? { ...stdin, stream, endOnDone: true } : input, additionalFds: fds }),
                subject: CommandLine.display([stage.command, ...stage.args]),
                cwd,
                descriptors: new Set(outputs.filter(Predicate.isNotUndefined)),
            };
        },
    });

// --- [EXPORTS] -------------------------------------------------------------------------

export { runProcess };
