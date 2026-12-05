import { Context, Effect, Layer, Option, type PlatformError, Record, References, type Scope, String, Tracer } from 'effect';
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
    if (!enabled || disabled) {
        return Record.empty<string, string>();
    }
    const span = Option.filter(parent, (current) => !Context.get(current.annotations, Tracer.DisablePropagation) && (tracer !== Tracer.nativeTracer || hasExternalAncestor(current)));
    const carried = HttpTraceContext.baggageToHeader(baggage);
    return {
        ...Option.getOrUndefined(Option.map(span, ({ traceId, spanId, sampled }) => ({ TRACEPARENT: `00-${traceId.padStart(32, '0')}-${spanId}-${sampled ? '01' : '00'}` }))),
        ...(String.isNonEmpty(carried) ? { BAGGAGE: carried } : {}),
    };
});

const injectTrace = (command: ChildProcess.Command, traced: Record.ReadonlyRecord<string, string>): ChildProcess.Command => {
    if (Record.isEmptyReadonlyRecord(traced)) {
        return command;
    }
    if (ChildProcess.isStandardCommand(command)) {
        const inherits = command.options.extendEnv === true || (command.options.extendEnv === undefined && command.options.env === undefined);
        return inherits ? ChildProcess.make(command.command, command.args, { ...command.options, extendEnv: true, env: { ...traced, ...command.options.env } }) : command;
    }
    return ChildProcess.pipeTo(injectTrace(command.left, traced), injectTrace(command.right, traced), command.options);
};

// --- [COMPOSITION] ---------------------------------------------------------------------

const layer = Layer.effect(
    ChildProcessSpawner.ChildProcessSpawner,
    Effect.map(ChildProcessSpawner.ChildProcessSpawner, (spawner) => ChildProcessSpawner.make((command) => Effect.flatMap(traceEnv(), (traced) => spawner.spawn(injectTrace(command, traced))))),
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
