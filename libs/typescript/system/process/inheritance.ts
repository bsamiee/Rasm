import { Context, Effect, Layer, Match, Predicate, Record, Stdio, Stream, Struct, UndefinedOr } from 'effect';
import { ChildProcess, ChildProcessSpawner, CommandLine } from 'effect/process';
import type { ProcessResult } from '#/result';
import { traceEnvironment } from '#/trace-environment';

// --- [TYPES] ---------------------------------------------------------------------------

type Execution = Pick<ProcessResult, 'subject' | 'cwd'> & { readonly command: Effect.Effect<ChildProcess.Command>; readonly descriptors: ReadonlySet<number> };

// --- [OPERATIONS] ----------------------------------------------------------------------

function inheritProcess(command: ChildProcess.Command, defaults?: ChildProcess.CommandOptions): Effect.Effect<Execution>;
function inheritProcess(defaults?: ChildProcess.CommandOptions): Layer.Layer<ChildProcessSpawner.ChildProcessSpawner, never, ChildProcessSpawner.ChildProcessSpawner>;
function inheritProcess(target: ChildProcess.Command | ChildProcess.CommandOptions = {}, settings: ChildProcess.CommandOptions = {}) {
    return ChildProcess.isCommand(target)
        ? prepare(target, settings)
        : Layer.effect(
              ChildProcessSpawner.ChildProcessSpawner,
              Effect.gen(function* () {
                  const spawner = yield* ChildProcessSpawner.ChildProcessSpawner;
                  const context = yield* Effect.context();
                  const terminal = stdinIsTerminal(context);
                  return ChildProcessSpawner.make((command) => prepare(command, target, terminal).pipe(Effect.flatMap(Struct.get('command')), Effect.flatMap(spawner.spawn)));
              }),
          );
}

const stdinIsTerminal = (context: Context.Context<never>) => Context.getOrUndefined(context, Stdio.Stdio)?.stdinIsTerminal ?? Effect.succeed(true);

const prepare = Effect.fnUntraced(function* (command: ChildProcess.Command, defaults: ChildProcess.CommandOptions, terminal?: Effect.Effect<boolean>) {
    const context = yield* Effect.context();
    const variables = traceEnvironment(context);
    const isRun = terminal === undefined;
    const isTerminal = yield* Effect.cached(terminal ?? stdinIsTerminal(context));
    const stage = (entry: ChildProcess.Command, { from, to }: ChildProcess.PipeOptions = {}): Execution =>
        Match.valueTags(entry, {
            PipedCommand: ({ left, right, options }) => {
                const source = stage(left, { from: options.from ?? 'stdout', to });
                const destination = stage(right, { from, to: options.to ?? 'stdin' });
                return { ...destination, subject: `${source.subject} | ${destination.subject}`, command: Effect.zipWith(source.command, destination.command, (sender, receiver) => ChildProcess.pipeTo(sender, receiver, options)) };
            },
            StandardCommand: (part) => {
                const incoming = ChildProcess.parseFdName(to ?? 'stdin');
                const receivesStdin = to !== undefined && incoming === undefined;
                const forwarded = from === undefined || from === 'stderr' || from === 'all' ? from : (ChildProcess.parseFdName(from) ?? 'stdout');
                const overridden = Struct.keys(defaults).filter(
                    (key) => part.options[key] !== undefined || (key === 'extendEnv' && part.options.env !== undefined) || (key === 'stdin' && receivesStdin) || ((key === 'stdout' || key === 'stderr') && (forwarded === key || forwarded === 'all') && bypassesPipe(defaults[key])),
                );
                const options = { ...part.options, ...Struct.omit(defaults, overridden) };
                const { env, extendEnv = env === undefined, stdin, detached, cwd } = options;
                const source = Predicate.hasProperty(stdin, 'stream') ? stdin.stream : (stdin ?? 'ignore');
                const stream = source === 'pipe' || source === 'overlapped' ? Stream.empty : source;
                const input = Predicate.hasProperty(stdin, 'stream') ? { ...stdin, stream, endOnDone: true } : stream;
                const fds: ChildProcess.CommandOptions['additionalFds'] = Predicate.isNumber(forwarded) ? { [ChildProcess.fdName(forwarded)]: { type: 'output' }, ...options.additionalFds } : options.additionalFds;
                const additionalFds = UndefinedOr.map(fds, (entries) =>
                    Record.map(entries, (fd, name): ChildProcess.AdditionalFdConfig => {
                        const index = ChildProcess.parseFdName(name);
                        const duplex = index !== undefined && !Predicate.isNumber(fd) && ((index === incoming && fd.type === 'output') || (index === forwarded && fd.type === 'input'));
                        const config = duplex ? { ...fd, type: 'duplex' as const } : fd;
                        return !isRun || Predicate.isNumber(config) || config.type === 'output' || config.stream !== undefined || index === incoming ? config : { ...config, stream: Stream.empty };
                    }),
                );
                return {
                    command: Effect.gen(function* () {
                        const attached = detached === undefined && !receivesStdin && (source === 'inherit' || source === 0 ? yield* isTerminal : Predicate.isNumber(source));
                        return ChildProcess.make(part.command, part.args, { ...options, additionalFds, stdin: isRun ? input : stdin, ...(attached && { detached: false }), ...(extendEnv && { extendEnv, env: { ...variables, ...defaults.env, ...part.options.env } }) });
                    }),
                    subject: CommandLine.display([part.command, ...part.args]),
                    ...(cwd !== undefined && { cwd }),
                    descriptors: new Set(isRun && from === undefined ? Record.collect(additionalFds ?? {}, (name, fd) => (!Predicate.isNumber(fd) && fd.type !== 'input' ? ChildProcess.parseFdName(name) : undefined)).filter(Predicate.isNotUndefined) : []),
                };
            },
        });
    return stage(command);
});

const bypassesPipe = (output: ChildProcess.CommandOptions['stdout']) => {
    const stream = Predicate.hasProperty(output, 'stream') ? output.stream : output;
    return stream === 'ignore' || stream === 'inherit' || Predicate.isNumber(stream);
};

// --- [EXPORTS] -------------------------------------------------------------------------

export { inheritProcess };
