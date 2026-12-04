import { Context, Effect, Option, Record, References, String, Tracer } from 'effect';
import { HttpTraceContext } from 'effect/http';
import { ChildProcess, type CommandLine } from 'effect/process';

// --- [OPERATIONS] ----------------------------------------------------------------------

const spawn = Effect.fnUntraced(function* (argv: readonly [program: string, ...args: readonly CommandLine.Word[]], options?: ChildProcess.CommandOptions) {
    const [program, ...args] = argv;
    if (options?.extendEnv === false) {
        return yield* ChildProcess.make(program, args, options);
    }
    const [tracer, enabled, disabled, span, baggage] = yield* Effect.all([Tracer.Tracer, References.TracerEnabled, Tracer.DisablePropagation, Effect.option(Effect.currentSpan), HttpTraceContext.CurrentBaggage]);
    const propagated = enabled && !disabled ? Option.filter(span, (current) => (tracer !== Tracer.nativeTracer || Option.isSome(current.parent)) && !Context.get(current.annotations, Tracer.DisablePropagation)) : Option.none();
    const headers = Option.match(propagated, { onNone: Record.empty<string, string>, onSome: (current) => Record.mapKeys(HttpTraceContext.toHeaders(current), String.toUpperCase) });
    const carried = HttpTraceContext.baggageToHeader(baggage);
    const traced = String.isNonEmpty(carried) ? Record.set(headers, 'BAGGAGE', carried) : headers;
    const env = Record.isEmptyReadonlyRecord(traced) ? options?.env : { ...traced, ...options?.env };
    return yield* ChildProcess.make(program, args, { ...options, extendEnv: true, ...(env === undefined ? {} : { env }) });
});

// --- [EXPORTS] -------------------------------------------------------------------------

export { spawn };
