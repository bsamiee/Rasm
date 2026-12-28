import { Context, Data, Effect, Function, Match, Option, Predicate, Record, Stdio, Stream, Struct, UndefinedOr } from 'effect';
import { ChildProcess, ChildProcessSpawner, CommandLine } from 'effect/process';
import { traceEnvironment } from '#/trace-environment';

// --- [TYPES] ---------------------------------------------------------------------------

class PipelineSpawner extends Data.Class<ChildProcessSpawner.ChildProcessSpawner['Service'] & { readonly base: ChildProcessSpawner.ChildProcessSpawner['Service']; readonly defaults: ChildProcess.CommandOptions; readonly stdio: Stdio.Stdio | undefined }> {
    constructor(spawner: ChildProcessSpawner.ChildProcessSpawner['Service'], options: ChildProcess.CommandOptions, available: Option.Option<Stdio.Stdio>) {
        const settings = resolve(spawner, options, true, Option.getOrUndefined(available));
        super({ ...settings, ...ChildProcessSpawner.make((command) => Effect.flatMap(preparePipeline(command, settings), Struct.get('spawn'))) });
    }

    static prepare(command: ChildProcess.Command, options: ChildProcess.CommandOptions) {
        return ChildProcessSpawner.ChildProcessSpawner.use((spawner) => preparePipeline(command, resolve(spawner, options)));
    }
}

// --- [OPERATIONS] ----------------------------------------------------------------------

const descriptors = (fds: NonNullable<ChildProcess.CommandOptions['additionalFds']>) => Record.mapEntries(fds, (fd, name) => [UndefinedOr.map(ChildProcess.parseFdName(name), ChildProcess.fdName) ?? name, fd]);

const resolve = (spawner: ChildProcessSpawner.ChildProcessSpawner['Service'], options: ChildProcess.CommandOptions, interactive = false, stdio?: Stdio.Stdio) => {
    const inherited = spawner instanceof PipelineSpawner ? spawner : undefined;
    const previous = inherited?.defaults;
    const extendEnv = options.extendEnv ?? ((!interactive || options.env === undefined) && (previous?.extendEnv ?? true));
    const defaults: ChildProcess.CommandOptions = {
        ...previous,
        ...Struct.omit(
            options,
            Struct.keys(options).filter((key) => options[key] === undefined),
        ),
        extendEnv,
        ...(!interactive && { forceKillAfter: options.forceKillAfter ?? previous?.forceKillAfter ?? '5 seconds' }),
        ...(extendEnv && options.env !== undefined && { env: { ...previous?.env, ...options.env } }),
        ...(options.additionalFds !== undefined && { additionalFds: { ...previous?.additionalFds, ...descriptors(options.additionalFds) } }),
    };
    return { base: inherited?.base ?? spawner, defaults, stdio: stdio ?? inherited?.stdio, interactive };
};

const preparePipeline = Effect.fnUntraced(function* (target: ChildProcess.Command, { base, defaults, stdio, interactive }: ReturnType<typeof resolve>) {
    const context = yield* Effect.context();
    const isTerminal = yield* Effect.cached((stdio ?? Context.getOrUndefined(context, Stdio.Stdio))?.stdinIsTerminal ?? Effect.succeed(true));
    const environment = Function.memoize((services: Context.Context<never>) => ({ ...traceEnvironment(services), ...defaults.env }));
    const inherited: Record.ReadonlyRecord<string, ChildProcess.AdditionalFdConfig> | undefined = defaults.additionalFds;
    const keys = Struct.keys(defaults);
    const stage = (entry: ChildProcess.Command, { from, to }: ChildProcess.PipeOptions = {}): { readonly command: Effect.Effect<ChildProcess.Command>; readonly describe: () => string; readonly cwd?: string; readonly additionalFds: ChildProcess.CommandOptions['additionalFds'] } =>
        Match.valueTags(entry, {
            PipedCommand: ({ left, right, options }) => {
                const source = stage(left, { from: options.from ?? 'stdout', to });
                const destination = stage(right, { from, to: options.to ?? 'stdin' });
                return { ...destination, describe: () => `${source.describe()} | ${destination.describe()}`, command: Effect.zipWith(source.command, destination.command, (sender, receiver) => ChildProcess.pipeTo(sender, receiver, options)) };
            },
            StandardCommand: (part) => {
                const incoming = ChildProcess.parseFdName(to ?? 'stdin');
                const receivesStdin = to !== undefined && incoming === undefined;
                const forwarded = from === undefined || from === 'stderr' || from === 'all' ? from : (ChildProcess.parseFdName(from) ?? 'stdout');
                const overridden = keys.filter((key) => part.options[key] !== undefined || (key === 'extendEnv' && part.options.env !== undefined) || (key === 'stdin' && receivesStdin) || ((key === 'stdout' || key === 'stderr') && (forwarded === key || forwarded === 'all') && bypassesPipe(defaults[key])));
                const options = { ...part.options, ...Struct.omit(defaults, overridden) };
                const { env, extendEnv = env === undefined, stdin, detached, cwd } = options;
                const configured = Predicate.hasProperty(stdin, 'stream');
                const source = configured ? stdin.stream : (stdin ?? 'ignore');
                const stream = source === 'pipe' || source === 'overlapped' ? Stream.empty : source;
                const input = (!interactive || to !== undefined) && { stdin: configured ? { ...stdin, stream, endOnDone: true } : stream };
                const output = Predicate.isNumber(forwarded) ? ChildProcess.fdName(forwarded) : undefined;
                const opensOutput = output !== undefined && (inherited?.[output] === undefined || Predicate.isNumber(inherited[output]));
                const own = UndefinedOr.map(part.options.additionalFds, descriptors);
                const fds = inherited === undefined && !opensOutput ? own : { ...inherited, ...(opensOutput && { [output]: { type: 'output' as const } }), ...own };
                const additionalFds = UndefinedOr.map(fds, (entries) =>
                    Record.map(entries, (fd, name): ChildProcess.AdditionalFdConfig => {
                        const index = ChildProcess.parseFdName(name);
                        const duplex = index !== undefined && !Predicate.isNumber(fd) && ((index === incoming && fd.type === 'output') || (index === forwarded && fd.type === 'input'));
                        const config = duplex ? { ...fd, type: 'duplex' as const } : fd;
                        const needsEof = (!interactive || from !== undefined) && index !== incoming && !Predicate.isNumber(config) && config.type !== 'output' && config.stream === undefined;
                        return needsEof ? { ...config, stream: Stream.empty } : config;
                    }),
                );
                return {
                    command: Effect.gen(function* () {
                        const attached = detached === undefined && !receivesStdin && (source === 'inherit' || source === 0 ? yield* isTerminal : Predicate.isNumber(source));
                        return ChildProcess.make(part.command, part.args, { ...options, ...input, additionalFds, ...(attached && { detached: false }), ...(extendEnv && { extendEnv, env: { ...environment(context), ...part.options.env } }) });
                    }),
                    describe: () => CommandLine.display([part.command, ...part.args]),
                    additionalFds,
                    ...(cwd !== undefined && { cwd }),
                };
            },
        });
    const { command, ...details } = stage(target);
    return { ...details, spawn: Effect.flatMap(command, base.spawn) };
});

const bypassesPipe = (output: ChildProcess.CommandOptions['stdout']) => {
    const stream = Predicate.hasProperty(output, 'stream') ? output.stream : output;
    return stream === 'ignore' || stream === 'inherit' || Predicate.isNumber(stream);
};

// --- [EXPORTS] -------------------------------------------------------------------------

export { PipelineSpawner };
