import { Context, Effect, Layer, Predicate, Stdio, Struct } from 'effect';
import { ChildProcess, ChildProcessSpawner } from 'effect/process';
import { traceEnvironment } from '#/trace-environment';

// --- [OPERATIONS] ----------------------------------------------------------------------

const inherit = (defaults: ChildProcess.CommandOptions, stdinIsTerminal: Effect.Effect<boolean>) =>
    Effect.fnUntraced(function* (target: ChildProcess.Command) {
        const variables = yield* Effect.cached(Effect.map(Effect.context(), traceEnvironment));
        const terminal = yield* Effect.cached(stdinIsTerminal);
        const prepare = (command: ChildProcess.Command, { from, to }: ChildProcess.PipeOptions = {}): Effect.Effect<ChildProcess.Command> =>
            ChildProcess.isPipedCommand(command)
                ? Effect.zipWith(prepare(command.left, { from: command.options.from ?? 'stdout', to }), prepare(command.right, { from, to: command.options.to ?? 'stdin' }), (left, right) => ChildProcess.pipeTo(left, right, command.options))
                : Effect.gen(function* () {
                      const receivesStdin = to !== undefined && ChildProcess.parseFdName(to) === undefined;
                      const forwarded = from === undefined || from === 'stderr' || from === 'all' ? from : (ChildProcess.parseFdName(from) ?? 'stdout');
                      const overridden = Struct.keys(defaults).filter(
                          (key) => command.options[key] !== undefined || (key === 'extendEnv' && command.options.env !== undefined) || (key === 'stdin' && receivesStdin) || ((key === 'stdout' || key === 'stderr') && (forwarded === key || forwarded === 'all') && bypassesPipe(defaults[key])),
                      );
                      const options = { ...command.options, ...Struct.omit(defaults, overridden) };
                      const { env, extendEnv = env === undefined, stdin, detached } = options;
                      const source = Predicate.hasProperty(stdin, 'stream') ? stdin.stream : stdin;
                      const attached = detached === undefined && !receivesStdin && (source === 'inherit' || source === 0 ? yield* terminal : Predicate.isNumber(source));
                      return ChildProcess.make(command.command, command.args, { ...options, ...(attached && { detached: false }), ...(extendEnv && { extendEnv, env: { ...(yield* variables), ...env } }) });
                  });
        return yield* prepare(target);
    });

const bypassesPipe = (output: ChildProcess.CommandOptions['stdout']) => {
    const stream = Predicate.hasProperty(output, 'stream') ? output.stream : output;
    return stream === 'ignore' || stream === 'inherit' || Predicate.isNumber(stream);
};

// --- [COMPOSITION] ---------------------------------------------------------------------

const inheritProcess = (defaults: ChildProcess.CommandOptions = {}) =>
    Layer.effect(
        ChildProcessSpawner.ChildProcessSpawner,
        Effect.gen(function* () {
            const spawner = yield* ChildProcessSpawner.ChildProcessSpawner;
            const prepare = inherit(defaults, Context.getOrUndefined(yield* Effect.context(), Stdio.Stdio)?.stdinIsTerminal ?? Effect.succeed(true));
            return ChildProcessSpawner.make((command) => Effect.flatMap(prepare(command), spawner.spawn));
        }),
    );

// --- [EXPORTS] -------------------------------------------------------------------------

export { inheritProcess };
