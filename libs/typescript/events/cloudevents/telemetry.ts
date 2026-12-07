import { ATTR_CLOUDEVENTS_EVENT_ID, ATTR_CLOUDEVENTS_EVENT_SOURCE, ATTR_CLOUDEVENTS_EVENT_SPEC_VERSION, ATTR_CLOUDEVENTS_EVENT_SUBJECT, ATTR_CLOUDEVENTS_EVENT_TYPE } from '@opentelemetry/semantic-conventions/incubating';
import { Context, Effect, Function, Option, Predicate, Record, References, Result, String, Struct, Tracer } from 'effect';
import { Headers, HttpTraceContext } from 'effect/http';
import type { CloudEvent } from '#/event';

// --- [SERVICES] ------------------------------------------------------------------------

const CurrentTraceState = Context.Reference<Option.Option<string>>('@rasm/cloudevents/telemetry/CurrentTraceState', { defaultValue: Option.none });

// --- [OPERATIONS] ----------------------------------------------------------------------

const extension = (event: CloudEvent, name: string): Option.Option<string> => Record.get(event.extensions, name).pipe(Option.filter(Predicate.isString), Option.map(String.trim), Option.filter(String.isNonEmpty));

const spanAttributes = (event: CloudEvent): Record.ReadonlyRecord<string, string> => ({
    [ATTR_CLOUDEVENTS_EVENT_ID]: event.id,
    [ATTR_CLOUDEVENTS_EVENT_SOURCE]: event.source,
    [ATTR_CLOUDEVENTS_EVENT_SPEC_VERSION]: event.specversion,
    [ATTR_CLOUDEVENTS_EVENT_TYPE]: event.type,
    ...Record.getSomes({ [ATTR_CLOUDEVENTS_EVENT_SUBJECT]: Option.fromUndefinedOr(event.subject) }),
});

const extractTraceContext = (event: CloudEvent) => ({
    parent: Option.flatMap(extension(event, 'traceparent'), (traceparent) => HttpTraceContext.w3c(Headers.fromInput({ traceparent }))),
    traceState: extension(event, 'tracestate'),
    baggage: Option.match(extension(event, 'baggage'), { onNone: HttpTraceContext.CurrentBaggage.defaultValue, onSome: HttpTraceContext.baggageFromHeader }),
});

// --- [COMPOSITION] ---------------------------------------------------------------------

const CloudEventTelemetry = {
    CurrentTraceState,
    spanAttributes,
    extractTraceContext,
    spanLink: (event: CloudEvent, attributes?: Record.ReadonlyRecord<string, unknown>): Option.Option<Tracer.SpanLink> => Option.map(extractTraceContext(event).parent, (span) => ({ span, attributes: { ...spanAttributes(event), ...attributes } })),
    injectTraceContext: Effect.fnUntraced(function* <T>(event: CloudEvent<T>) {
        const [enabled, disabled, span, traceState, baggage] = yield* Effect.all([References.TracerEnabled, Tracer.DisablePropagation, Effect.option(Effect.currentParentSpan), CurrentTraceState, HttpTraceContext.CurrentBaggage]);
        const traceparent = span.pipe(
            Option.filter((current) => enabled && !disabled && !Context.get(current.annotations, Tracer.DisablePropagation)),
            Option.map((current) => `00-${current.traceId.padStart(32, '0')}-${current.spanId.padStart(16, '0')}-${current.sampled ? '01' : '00'}`),
        );
        const additions = Record.getSomes({
            traceparent,
            tracestate: Option.flatMap(traceparent, () => traceState.pipe(Option.map(String.trim), Option.filter(String.isNonEmpty))),
            baggage: Option.filter(Option.some(HttpTraceContext.baggageToHeader(baggage)), (header) => !disabled && String.isNonEmpty(header)),
        });
        return Result.getOrElse(event.with({ extensions: { ...event.extensions, ...additions } }), () => event);
    }),
    withEventSpan: <A, E, R>(event: CloudEvent, name: string, effect: Effect.Effect<A, E, R>, options?: Tracer.SpanOptions) => {
        const { parent, traceState, baggage } = extractTraceContext(event);
        const explicit = options?.parent !== undefined || options?.root === true;
        const known = [...Option.toArray(Option.fromUndefinedOr(options?.parent)), ...(options?.links ?? []).map(Struct.get('span'))];
        const linked = Option.filter(parent, (span) => explicit && !known.some((other) => other.traceId === span.traceId && other.spanId === span.spanId));
        return effect.pipe(
            Option.isSome(traceState) || (!explicit && Option.isSome(parent)) ? Effect.provideService(CurrentTraceState, traceState) : Function.identity,
            baggage.size > 0 ? Effect.provideService(HttpTraceContext.CurrentBaggage, baggage) : Function.identity,
            Effect.withSpan(name, {
                ...options,
                attributes: { ...spanAttributes(event), ...options?.attributes },
                ...(explicit ? {} : Record.getSomes({ parent })),
                links: [
                    ...(options?.links ?? []),
                    ...linked.pipe(
                        Option.map((span) => ({ span, attributes: {} })),
                        Option.toArray,
                    ),
                ],
            }),
        );
    },
} as const;

// --- [EXPORTS] -------------------------------------------------------------------------

export { CloudEventTelemetry };
