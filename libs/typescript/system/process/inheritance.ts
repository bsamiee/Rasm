import { Context, Effect, Layer, Option, Predicate, Record, References, Stdio, String, Struct, Tracer } from 'effect';
import { HttpTraceContext } from 'effect/http';
import { ChildProcess, ChildProcessSpawner } from 'effect/process';

// --- [OPERATIONS] ----------------------------------------------------------------------

// --- [TRACE]

const hasExternalAncestor = (span: Tracer.AnySpan): boolean => span._tag === 'ExternalSpan' || Option.exists(span.parent, hasExternalAncestor);

const current = Effect.all({ parent: Effect.serviceOption(Tracer.ParentSpan), tracer: Tracer.Tracer, baggage: HttpTraceContext.CurrentBaggage });
const carriers = {
    TRACEPARENT: ({ parent, tracer }: Effect.Success<typeof current>) =>
        parent.pipe(
            Option.filter((span) => !Context.get(span.annotations, Tracer.DisablePropagation) && (tracer !== Tracer.nativeTracer || hasExternalAncestor(span))),
            Option.map(({ traceId, spanId, sampled }) => `00-${traceId.padStart(32, '0')}-${spanId}-${sampled ? '01' : '00'}`),
        ),
    BAGGAGE: ({ baggage }: Effect.Success<typeof current>) => Option.liftPredicate(HttpTraceContext.baggageToHeader(baggage), String.isNonEmpty),
};
const traceContext = current.pipe(
    Effect.map((held) => Record.getSomes(Record.map(carriers, (carry) => carry(held)))),
    Effect.when(Effect.zipWith(References.TracerEnabled, Tracer.DisablePropagation, (enabled, disabled) => enabled && !disabled)),
    Effect.map(Option.getOrElse(Record.empty<string, string>)),
);

// --- [COMMANDS]

const inherit = (command: ChildProcess.Command, beneath: ChildProcess.CommandOptions, stdinIsTerminal: Effect.Effect<boolean>): Effect.Effect<ChildProcess.Command> =>
    ChildProcess.isPipedCommand(command)
        ? Effect.zipWith(inherit(command.left, beneath, stdinIsTerminal), inherit(command.right, { ...beneath, ...(ChildProcess.parseFdName(command.options.to ?? 'stdin') === undefined && { stdin: undefined }) }, stdinIsTerminal), (left, right) => ChildProcess.pipeTo(left, right, command.options))
        : Effect.gen(function* () {
              const stated = Struct.keys(beneath).filter((option) => command.options[option] !== undefined || (option === 'extendEnv' && command.options.env !== undefined));
              const options = { ...command.options, ...Struct.omit(beneath, stated) };
              const { env, extendEnv = env === undefined, stdin, detached } = options;
              const source = Predicate.hasProperty(stdin, 'stream') ? stdin.stream : stdin;
              const attached = detached === undefined && (source === 'inherit' || source === 0 ? yield* stdinIsTerminal : Predicate.isNumber(source));
              return ChildProcess.make(command.command, command.args, { ...options, ...(attached && { detached: false }), ...(extendEnv && { extendEnv, env: { ...(yield* traceContext), ...env } }) });
          });

// --- [COMPOSITION] ---------------------------------------------------------------------

const ProcessInheritance = {
    variables: Struct.keys(carriers),
    layer: (options: ChildProcess.CommandOptions = {}) =>
        Layer.effect(
            ChildProcessSpawner.ChildProcessSpawner,
            Effect.map(Effect.all([ChildProcessSpawner.ChildProcessSpawner, Effect.serviceOption(Stdio.Stdio)]), ([spawner, stdio]) => {
                const stdinIsTerminal = Option.match(stdio, { onNone: () => Effect.succeed(true), onSome: Struct.get('stdinIsTerminal') });
                return ChildProcessSpawner.make((command) => Effect.flatMap(inherit(command, options, stdinIsTerminal), spawner.spawn));
            }),
        ),
};

// --- [EXPORTS] -------------------------------------------------------------------------

export { ProcessInheritance };
