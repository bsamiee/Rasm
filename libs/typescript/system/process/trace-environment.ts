import { Context, Option, References, String, Tracer } from 'effect';
import { HttpTraceContext } from 'effect/http';

// --- [OPERATIONS] ----------------------------------------------------------------------

const traceEnvironment = (context?: Context.Context<never>) => {
    const isEnabled = context !== undefined && Context.get(context, References.TracerEnabled) && !Context.get(context, Tracer.DisablePropagation);
    const parent = isEnabled ? Context.getOrUndefined(context, Tracer.ParentSpan) : undefined;
    const propagate = isEnabled && parent !== undefined && (Context.get(context, Tracer.Tracer) !== Tracer.nativeTracer || hasExternalAncestor(parent));
    const baggage = isEnabled ? HttpTraceContext.baggageToHeader(Context.get(context, HttpTraceContext.CurrentBaggage)) : '';
    return { TRACEPARENT: propagate ? HttpTraceContext.toHeaders(parent)['traceparent'] : undefined, BAGGAGE: String.isNonEmpty(baggage) ? baggage : undefined } as const;
};

const hasExternalAncestor = (span: Tracer.AnySpan): boolean => span._tag === 'ExternalSpan' || Option.exists(span.parent, hasExternalAncestor);

// --- [EXPORTS] -------------------------------------------------------------------------

export { traceEnvironment };
