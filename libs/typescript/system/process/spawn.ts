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

const traceEnv = Effect.fnUntraced(function* () {
    const [tracer, enabled, disabled, parent, baggage] = yield* Effect.all([Tracer.Tracer, References.TracerEnabled, Tracer.DisablePropagation, Effect.serviceOption(Tracer.ParentSpan), HttpTraceContext.CurrentBaggage]);
    if (!enabled || disabled) {
        return Record.empty<string, string>();
    }
    const span = Option.filter(parent, (current) => !Context.get(current.annotations, Tracer.DisablePropagation) && (current._tag === 'ExternalSpan' || tracer !== Tracer.nativeTracer || Option.isSome(current.parent)));
    const carried = HttpTraceContext.baggageToHeader(baggage);
    return {
        ...(Option.isSome(span) ? { TRACEPARENT: `00-${span.value.traceId.padStart(32, '0')}-${span.value.spanId}-${span.value.sampled ? '01' : '00'}` } : {}),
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

const spawnImpl = Effect.fnUntraced(function* (target: readonly [program: string, ...args: readonly CommandLine.Word[]] | ChildProcess.Command, options?: ChildProcess.CommandOptions) {
    if (ChildProcess.isCommand(target)) {
        return yield* injectTrace(target, yield* traceEnv());
    }
    const [program, ...args] = target;
    if (options?.extendEnv === false) {
        return yield* ChildProcess.make(program, args, options);
    }
    const traced = yield* traceEnv();
    const env = Record.isEmptyReadonlyRecord(traced) ? options?.env : { ...traced, ...options?.env };
    return yield* ChildProcess.make(program, args, { ...options, extendEnv: true, ...(env === undefined ? {} : { env }) });
});

// --- [COMPOSITION] ---------------------------------------------------------------------

const layer = Layer.effect(
    ChildProcessSpawner.ChildProcessSpawner,
    Effect.map(ChildProcessSpawner.ChildProcessSpawner, (spawner) => ChildProcessSpawner.make((command) => Effect.flatMap(traceEnv(), (traced) => spawner.spawn(injectTrace(command, traced))))),
);

const spawn: Spawn = Object.assign(spawnImpl, { layer });

// --- [EXPORTS] -------------------------------------------------------------------------

export { spawn };
