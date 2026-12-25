import { Duration, Effect, Match, Option, Ref, Result, Schedule, Stream } from 'effect';
import { Sse } from 'effect/encoding';
import { HttpClient, HttpClientError, HttpClientRequest } from 'effect/http';
import { HttpApiSchema } from 'effect/http-api';
import { MIMEType } from 'whatwg-mimetype';
import { decodeEvents } from '#/events/decode';

// --- [VALUES] --------------------------------------------------------------------------

const { contentType } = HttpApiSchema.StreamSse({ events: Sse.Event });
const reconnection = Schedule.min([Schedule.exponential('500 millis', 1.5), Schedule.spaced('5 seconds')]);

// --- [OPERATIONS] ----------------------------------------------------------------------

const subscribeEvents = (
    request: HttpClientRequest.HttpClientRequest,
    { schedule = reconnection, lastEventId, decode }: { readonly schedule?: Schedule.Schedule<unknown, HttpClientError.HttpClientError | Sse.SseError> | undefined; readonly lastEventId?: string | undefined; readonly decode?: Sse.DecodeOptions | undefined } = {},
): Stream.Stream<Sse.Event, HttpClientError.HttpClientError | Sse.SseError, HttpClient.HttpClient> =>
    Effect.gen(function* () {
        const client = HttpClient.withScope(yield* HttpClient.HttpClient).pipe(HttpClient.filterStatus((status) => status === 200 || status === 204));
        const subscribe = HttpClientRequest.accept(request, contentType);
        const state = yield* Ref.make({ id: Option.fromUndefinedOr(lastEventId), delay: Duration.zero });
        return Ref.get(state).pipe(
            Effect.flatMap(({ id }) => client.execute(Option.match(id, { onNone: () => subscribe, onSome: (value) => (value === '' ? HttpClientRequest.removeHeader(subscribe, 'last-event-id') : HttpClientRequest.setHeader(subscribe, 'last-event-id', value)) }))),
            Effect.map((response) => {
                const closed = (cause?: unknown) => new HttpClientError.HttpClientError({ reason: new HttpClientError.TransportError({ request: response.request, cause, description: 'event stream closed' }) });
                return Match.value(response).pipe(
                    Match.when({ status: 204 }, () => Stream.empty),
                    Match.when(
                        ({ headers }) => MIMEType.parse(headers['content-type'] ?? '')?.essence !== contentType,
                        () => Stream.fail(new HttpClientError.HttpClientError({ reason: new HttpClientError.DecodeError({ request: response.request, response, description: `content type is not ${contentType}` }) })),
                    ),
                    Match.orElse(({ stream }) =>
                        decodeEvents(stream.pipe(Stream.mapError(closed), Stream.decodeText, Stream.onEnd(Effect.failSync(closed))), decode).pipe(
                            Stream.filterMapEffect((event) =>
                                Sse.Retry.is(event)
                                    ? Ref.update(state, (held) => ({ ...held, delay: event.duration })).pipe(Effect.as(Result.failVoid))
                                    : Ref.modify(state, (held) => {
                                          const id = event.id === undefined ? held.id : Option.some(event.id);
                                          return [Result.succeed({ ...event, id: Option.getOrUndefined(id) }), { ...held, id }];
                                      }),
                            ),
                        ),
                    ),
                );
            }),
            Stream.unwrap,
            Stream.retry(
                schedule.pipe(
                    Schedule.while(({ input }) => HttpClientError.isHttpClientError(input) && input.reason._tag === 'TransportError'),
                    Schedule.modifyDelay(({ duration }) => Ref.get(state).pipe(Effect.map(({ delay }) => Duration.max(duration, delay)))),
                ),
            ),
        );
    }).pipe(Stream.unwrap);

// --- [EXPORTS] -------------------------------------------------------------------------

export { subscribeEvents };
