import { Context, Option, References, String, Tracer } from 'effect';
import { HttpTraceContext } from 'effect/http';

// --- [OPERATIONS] ----------------------------------------------------------------------

const traceEnvironment = (context = Context.empty()) => {
    const isEnabled = Context.get(context, References.TracerEnabled) && !Context.get(context, Tracer.DisablePropagation);
    const parent = isEnabled ? Context.getOrUndefined(context, Tracer.ParentSpan) : undefined;
    const propagate = parent !== undefined && (Context.get(context, Tracer.Tracer) !== Tracer.nativeTracer || hasExternalAncestor(parent));
    const baggage = isEnabled ? HttpTraceContext.baggageToHeader(Context.get(context, HttpTraceContext.CurrentBaggage)) : '';
    return { TRACEPARENT: propagate ? HttpTraceContext.toHeaders(parent)['traceparent'] : undefined, BAGGAGE: String.isNonEmpty(baggage) ? baggage : undefined } as const;
};

const hasExternalAncestor = (span: Tracer.AnySpan): boolean => span._tag === 'ExternalSpan' || Option.exists(span.parent, hasExternalAncestor);

// --- [EXPORTS] -------------------------------------------------------------------------

export { traceEnvironment };
