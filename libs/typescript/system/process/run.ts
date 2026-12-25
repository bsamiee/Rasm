import { ATTR_PROCESS_COMMAND_LINE } from '@opentelemetry/semantic-conventions/incubating';
import { Bytes, Chunk, Duration, Effect, flow, Match, Option, type PlatformError, Predicate, Record, Ref, Stream } from 'effect';
import { ChildProcess, type ChildProcessSpawner, CommandLine } from 'effect/process';
import { ProcessError } from '#/errors';
import { ProcessResult } from '#/result';
import { ProcessTraceContext } from '#/trace-context';

// --- [TYPES] ---------------------------------------------------------------------------

interface Ending<E, R> {
    readonly timeout?: Duration.Input | undefined;
    readonly accepts?: Predicate.Predicate<ProcessResult> | undefined;
    readonly onLine?: ((line: string, from: 'stdout' | 'stderr') => Effect.Effect<void, E, R>) | undefined;
}

// --- [OPERATIONS] ----------------------------------------------------------------------

const display = (command: ChildProcess.Command): string => Match.valueTags(command, { StandardCommand: (stage) => CommandLine.display([stage.command, ...stage.args]), PipedCommand: ({ left, right }) => `${display(left)} | ${display(right)}` });

const node = Option.liftPredicate(globalThis, (host: object): host is { readonly process: { readonly getBuiltinModule: (id: 'node:tty') => { readonly isatty: (fd: number) => boolean } } } => Predicate.hasProperty(host, 'process'));
const readsTerminal = (stdin: NonNullable<ChildProcess.CommandOptions['stdin']>) => {
    const source = Predicate.hasProperty(stdin, 'stream') ? stdin.stream : stdin;
    const descriptor = source === 'inherit' ? 0 : source;
    return Predicate.isNumber(descriptor) && Option.exists(node, ({ process }) => process.getBuiltinModule('node:tty').isatty(descriptor));
};

const runProcess: <E = never, R = never>(
    ...input: [argv: readonly [program: string, ...args: readonly CommandLine.Word[]], options?: ChildProcess.CommandOptions & Ending<E, R>] | [command: ChildProcess.Command, options?: Ending<E, R>]
) => Effect.Effect<ProcessResult, ProcessError | PlatformError.PlatformError | NoInfer<E>, ChildProcessSpawner.ChildProcessSpawner | NoInfer<R>> = Effect.fn('runProcess')(function* <E, R>(
    target: ChildProcess.Command | readonly [program: string, ...args: readonly CommandLine.Word[]],
    { timeout = Duration.infinity, accepts = (result) => result.exited(0), onLine, ...stated }: ChildProcess.CommandOptions & Ending<E, R> = {},
) {
    const command = ChildProcess.isCommand(target) ? target : ChildProcess.make(target[0], target.slice(1), { ...stated, extendEnv: stated.extendEnv ?? true });
    const { cwd } = ChildProcess.isStandardCommand(command) ? command.options : {};
    const subject = display(command);
    const after = Duration.fromInputUnsafe(timeout);
    yield* Effect.annotateCurrentSpan(ATTR_PROCESS_COMMAND_LINE, subject);
    const handle = yield* ProcessTraceContext.propagate(command, ({ stdin = 'ignore', forceKillAfter = '5 seconds', detached = readsTerminal(stdin) ? false : undefined, ...options }) => ({ ...options, stdin, forceKillAfter, detached })).pipe(Effect.flatten);
    const printed = yield* Effect.all({ stdout: Ref.make(Chunk.empty<Uint8Array>()), stderr: Ref.make(Chunk.empty<Uint8Array>()) });
    const read = (from: 'stdout' | 'stderr') =>
        handle[from].pipe(
            Stream.tap((bytes) => Ref.update(printed[from], Chunk.append(bytes))),
            onLine === undefined
                ? Stream.runDrain
                : flow(
                      Stream.decodeText,
                      Stream.splitLines,
                      Stream.runForEach((line) => onLine(line, from)),
                  ),
        );
    const reason = yield* Effect.all([handle.exitStatus, read('stdout'), read('stderr')], { concurrency: 'unbounded' }).pipe(Effect.timeoutOption(after), Effect.map(Option.match({ onNone: () => ({ _tag: 'TimedOut' as const, after }), onSome: ([status]) => status })));
    yield* Effect.annotateCurrentSpan(ProcessError.attributes({ reason }));
    const { stdout, stderr } = yield* Effect.all(Record.map(printed, flow(Ref.get, Effect.map(flow(Chunk.toReadonlyArray, Bytes.concat)))));
    const shared = { stderr: new TextDecoder().decode(stderr), ...(cwd !== undefined && { cwd }) };
    return yield* reason._tag === 'TimedOut' ? ProcessError.of(reason, subject, undefined, { ...shared, stdout: new TextDecoder().decode(stdout) }) : Effect.filterOrFail(Effect.succeed(new ProcessResult({ ...shared, subject, status: reason, bytes: stdout })), accepts, (refused) => refused.toError());
}, Effect.scoped);

// --- [EXPORTS] -------------------------------------------------------------------------

export { runProcess };
