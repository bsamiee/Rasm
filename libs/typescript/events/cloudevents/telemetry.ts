import { ATTR_CLOUDEVENTS_EVENT_ID, ATTR_CLOUDEVENTS_EVENT_SOURCE, ATTR_CLOUDEVENTS_EVENT_SPEC_VERSION, ATTR_CLOUDEVENTS_EVENT_SUBJECT, ATTR_CLOUDEVENTS_EVENT_TYPE } from '@opentelemetry/semantic-conventions/incubating';
import { Context, Effect, Function, Match, Option, Predicate, Record, References, Result, String, Struct, Tracer, pipe } from 'effect';
import { Headers, HttpTraceContext } from 'effect/http';
import type { CloudEvent } from '#/event';

// --- [SERVICES] ------------------------------------------------------------------------

const CurrentTraceState = Context.Reference<Option.Option<string>>('@rasm/cloudevents/telemetry/CurrentTraceState', { defaultValue: Option.none });

// --- [OPERATIONS] ----------------------------------------------------------------------

const stringExtension = (event: CloudEvent, name: string) => event.extension(name).pipe(Option.filter(Predicate.isString), Option.map(String.trim), Option.filter(String.isNonEmpty));

const parentSpan = (event: CloudEvent) => Option.flatMap(stringExtension(event, 'traceparent'), (traceparent) => HttpTraceContext.w3c(Headers.fromInput({ traceparent })));

const spanAttributes = (event: CloudEvent) =>
    ({
        [ATTR_CLOUDEVENTS_EVENT_ID]: event.id,
        [ATTR_CLOUDEVENTS_EVENT_SOURCE]: event.source,
        [ATTR_CLOUDEVENTS_EVENT_SPEC_VERSION]: event.specversion,
        [ATTR_CLOUDEVENTS_EVENT_TYPE]: event.type,
        ...(event.subject === undefined ? {} : { [ATTR_CLOUDEVENTS_EVENT_SUBJECT]: event.subject }),
    }) as const;

const spanLink = (event: CloudEvent, attributes?: Record.ReadonlyRecord<string, unknown>) => Option.map(parentSpan(event), (span): Tracer.SpanLink => ({ span, attributes: { ...spanAttributes(event), ...attributes } }));

const injectTraceContext = Effect.fnUntraced(function* <T>(event: CloudEvent<T>) {
    const [enabled, disabled, span, traceState, baggage] = yield* Effect.all([References.TracerEnabled, Tracer.DisablePropagation, Effect.option(Effect.currentParentSpan), CurrentTraceState, HttpTraceContext.CurrentBaggage]);
    const propagated = enabled && !disabled ? Option.filter(span, (current) => !Context.get(current.annotations, Tracer.DisablePropagation)) : Option.none();
    const traceparent = Option.flatMap(
        propagated,
        Match.typeTags<Tracer.AnySpan>()({
            Span: (active) => Headers.get(HttpTraceContext.toHeaders(active), 'traceparent'),
            ExternalSpan: (external) => Option.some(`00-${external.traceId.padStart(32, '0')}-${external.spanId.padStart(16, '0')}-${external.sampled ? '01' : '00'}`),
        }),
    );
    const additions = Record.getSomes({
        traceparent,
        tracestate: Option.isSome(traceparent) ? traceState.pipe(Option.map(String.trim), Option.filter(String.isNonEmpty)) : Option.none(),
        baggage: disabled ? Option.none() : Option.liftPredicate(HttpTraceContext.baggageToHeader(baggage), String.isNonEmpty),
    });
    return Record.isEmptyReadonlyRecord(additions) ? event : Result.getOrElse(event.withExtensions(additions), () => event);
});

const extractTraceContext = (event: CloudEvent) =>
    ({
        parent: parentSpan(event),
        traceState: stringExtension(event, 'tracestate'),
        baggage: Option.match(stringExtension(event, 'baggage'), {
            onNone: HttpTraceContext.CurrentBaggage.defaultValue,
            onSome: HttpTraceContext.baggageFromHeader,
        }),
    }) as const;

const withEventSpan = <A, E, R>(event: CloudEvent, name: string, effect: Effect.Effect<A, E, R>, options?: Tracer.SpanOptions) => {
    const extracted = extractTraceContext(event);
    const useExtractedParent = options?.parent === undefined && options?.root !== true;
    const parent = useExtractedParent ? Option.getOrUndefined(extracted.parent) : options.parent;
    const links = useExtractedParent
        ? options?.links
        : pipe(
              extracted.parent,
              Option.filter((span) => ![...(parent === undefined ? [] : [parent]), ...(options.links ?? []).map(Struct.get('span'))].some((other) => other.traceId === span.traceId && other.spanId === span.spanId)),
              Option.match({
                  onNone: () => options.links,
                  onSome: (span): readonly Tracer.SpanLink[] => [...(options.links ?? []), { span, attributes: Record.empty() }],
              }),
          );
    return pipe(
        effect,
        Option.isSome(extracted.traceState) || (useExtractedParent && Option.isSome(extracted.parent)) ? Effect.provideService(CurrentTraceState, extracted.traceState) : Function.identity,
        extracted.baggage.size > 0 ? Effect.provideService(HttpTraceContext.CurrentBaggage, extracted.baggage) : Function.identity,
        Effect.withSpan(name, {
            ...options,
            attributes: { ...spanAttributes(event), ...options?.attributes },
            ...(parent === undefined ? {} : { parent }),
            ...(links === undefined ? {} : { links }),
        }),
    );
};

// --- [COMPOSITION] ---------------------------------------------------------------------

const CloudEventTelemetry = {
    CurrentTraceState,
    spanAttributes,
    spanLink,
    injectTraceContext,
    extractTraceContext,
    withEventSpan,
} as const;

// --- [EXPORTS] -------------------------------------------------------------------------

export { CloudEventTelemetry };
