import { Boolean, Context, Effect, Layer, Option, type PlatformError, Record, References, type Scope, String, Tracer } from 'effect';
import { HttpTraceContext } from 'effect/http';
import { ChildProcess, ChildProcessSpawner, type CommandLine } from 'effect/process';

// --- [TYPES] ---------------------------------------------------------------------------

interface Spawn {
    (argv: readonly [program: string, ...args: readonly CommandLine.Word[]], options?: ChildProcess.CommandOptions): Effect.Effect<ChildProcessSpawner.ChildProcessHandle, PlatformError.PlatformError, ChildProcessSpawner.ChildProcessSpawner | Scope.Scope>;
    (command: ChildProcess.Command): Effect.Effect<ChildProcessSpawner.ChildProcessHandle, PlatformError.PlatformError, ChildProcessSpawner.ChildProcessSpawner | Scope.Scope>;
    readonly layer: Layer.Layer<ChildProcessSpawner.ChildProcessSpawner, never, ChildProcessSpawner.ChildProcessSpawner>;
}

// --- [OPERATIONS] ----------------------------------------------------------------------

const hasExternalAncestor = (span: Tracer.AnySpan): boolean => span._tag === 'ExternalSpan' || Option.exists(span.parent, hasExternalAncestor);

const traceEnv = Effect.fnUntraced(function* () {
    const [tracer, enabled, disabled, parent, baggage] = yield* Effect.all([Tracer.Tracer, References.TracerEnabled, Tracer.DisablePropagation, Effect.serviceOption(Tracer.ParentSpan), HttpTraceContext.CurrentBaggage]);
    return Boolean.match(enabled && !disabled, {
        onFalse: () => Record.empty<string, string>(),
        onTrue: () => {
            const span = Option.filter(parent, (current) => !Context.get(current.annotations, Tracer.DisablePropagation) && (tracer !== Tracer.nativeTracer || hasExternalAncestor(current)));
            return Record.getSomes({
                TRACEPARENT: Option.map(span, ({ traceId, spanId, sampled }) => `00-${traceId.padStart(32, '0')}-${spanId}-${sampled ? '01' : '00'}`),
                BAGGAGE: Option.liftPredicate(HttpTraceContext.baggageToHeader(baggage), String.isNonEmpty),
            });
        },
    });
});

const injectStandardTrace = (stage: ChildProcess.StandardCommand, traced: Record.ReadonlyRecord<string, string>): ChildProcess.Command => {
    const inherits = stage.options.extendEnv === true || (stage.options.extendEnv === undefined && stage.options.env === undefined);
    return Boolean.match(inherits, {
        onFalse: () => stage,
        onTrue: () => ChildProcess.make(stage.command, stage.args, { ...stage.options, extendEnv: true, env: { ...traced, ...stage.options.env } }),
    });
};

const injectTraceStage = (command: ChildProcess.Command, traced: Record.ReadonlyRecord<string, string>): ChildProcess.Command =>
    ChildProcess.isStandardCommand(command) ? injectStandardTrace(command, traced) : ChildProcess.pipeTo(injectTraceStage(command.left, traced), injectTraceStage(command.right, traced), command.options);

const injectTrace = (command: ChildProcess.Command, traced: Record.ReadonlyRecord<string, string>): ChildProcess.Command =>
    Boolean.match(Record.isEmptyReadonlyRecord(traced), {
        onTrue: () => command,
        onFalse: () => injectTraceStage(command, traced),
    });

// --- [COMPOSITION] ---------------------------------------------------------------------

const layer = Layer.effect(
    ChildProcessSpawner.ChildProcessSpawner,
    ChildProcessSpawner.ChildProcessSpawner.useSync((spawner) => ChildProcessSpawner.make((command) => Effect.flatMap(traceEnv(), (traced) => spawner.spawn(injectTrace(command, traced))))),
);

const spawn: Spawn = Object.assign(
    Effect.fnUntraced(function* (target: readonly [program: string, ...args: readonly CommandLine.Word[]] | ChildProcess.Command, options?: ChildProcess.CommandOptions) {
        const command = ChildProcess.isCommand(target) ? target : ChildProcess.make(target[0], target.slice(1), { ...options, extendEnv: options?.extendEnv ?? true });
        return yield* injectTrace(command, yield* traceEnv());
    }),
    { layer },
);

// --- [EXPORTS] -------------------------------------------------------------------------

export { spawn };
