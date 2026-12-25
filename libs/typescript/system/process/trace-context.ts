import { Context, Effect, Function, Layer, Option, Record, References, String, Tracer } from 'effect';
import { HttpTraceContext } from 'effect/http';
import { ChildProcess, ChildProcessSpawner } from 'effect/process';

// --- [OPERATIONS] ----------------------------------------------------------------------

const hasExternalAncestor = (span: Tracer.AnySpan): boolean => span._tag === 'ExternalSpan' || Option.exists(span.parent, hasExternalAncestor);

const variables = Effect.all({ parent: Effect.serviceOption(Tracer.ParentSpan), tracer: Tracer.Tracer, baggage: HttpTraceContext.CurrentBaggage }).pipe(
    Effect.map(({ parent, tracer, baggage }) =>
        Record.getSomes({
            TRACEPARENT: parent.pipe(
                Option.filter((span) => !Context.get(span.annotations, Tracer.DisablePropagation) && (tracer !== Tracer.nativeTracer || hasExternalAncestor(span))),
                Option.map(({ traceId, spanId, sampled }) => `00-${traceId.padStart(32, '0')}-${spanId}-${sampled ? '01' : '00'}`),
            ),
            BAGGAGE: Option.liftPredicate(HttpTraceContext.baggageToHeader(baggage), String.isNonEmpty),
        }),
    ),
    Effect.when(Effect.zipWith(References.TracerEnabled, Tracer.DisablePropagation, (enabled, disabled) => enabled && !disabled)),
    Effect.map(Option.getOrElse(Record.empty<string, string>)),
);

const propagate = (command: ChildProcess.Command, prepare: (options: ChildProcess.CommandOptions) => ChildProcess.CommandOptions = Function.identity) =>
    Effect.map(variables, (held) => {
        const inherit = (options: ChildProcess.CommandOptions) => ((options.extendEnv ?? options.env === undefined) ? { ...options, extendEnv: true, env: { ...held, ...options.env } } : options);
        const apply = (stage: ChildProcess.Command): ChildProcess.Command => (ChildProcess.isPipedCommand(stage) ? ChildProcess.pipeTo(apply(stage.left), apply(stage.right), stage.options) : ChildProcess.make(stage.command, stage.args, inherit(prepare(stage.options))));
        return apply(command);
    });

// --- [COMPOSITION] ---------------------------------------------------------------------

const ProcessTraceContext = {
    propagate,
    layer: Layer.effect(
        ChildProcessSpawner.ChildProcessSpawner,
        ChildProcessSpawner.ChildProcessSpawner.useSync((spawner) => ChildProcessSpawner.make((command) => Effect.flatMap(propagate(command), spawner.spawn))),
    ),
};

// --- [EXPORTS] -------------------------------------------------------------------------

export { ProcessTraceContext };
