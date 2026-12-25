import { Duration, Effect, Match, Predicate, Ref, Result, Schedule, Stream, String } from 'effect';
import { Sse } from 'effect/encoding';
import { HttpClient, HttpClientError, HttpClientRequest } from 'effect/http';
import { MIMEType } from 'whatwg-mimetype';
import { decodeEvents } from '#/events/decode';

// --- [VALUES] --------------------------------------------------------------------------

const contentType = 'text/event-stream';
const reconnection = Schedule.min([Schedule.exponential('500 millis', 1.5), Schedule.spaced('5 seconds')]);

// --- [OPERATIONS] ----------------------------------------------------------------------

const subscribeEvents = (
    request: HttpClientRequest.HttpClientRequest,
    { schedule = reconnection, lastEventId = request.headers['last-event-id'], decode }: { readonly schedule?: Schedule.Schedule<unknown, HttpClientError.HttpClientError | Sse.SseError> | undefined; readonly lastEventId?: string | undefined; readonly decode?: Sse.DecodeOptions | undefined } = {},
): Stream.Stream<Sse.Event, HttpClientError.HttpClientError | Sse.SseError, HttpClient.HttpClient> =>
    Effect.gen(function* () {
        const client = HttpClient.withScope(yield* HttpClient.HttpClient).pipe(HttpClient.filterStatus((status) => status === 200 || status === 204));
        const subscribe = HttpClientRequest.accept(request, contentType);
        const state = yield* Ref.make({ id: lastEventId, delay: Duration.zero });
        return Ref.get(state).pipe(
            Effect.flatMap(({ id }) => client.execute(Predicate.isString(id) && String.isNonEmpty(id) ? HttpClientRequest.setHeader(subscribe, 'last-event-id', id) : HttpClientRequest.removeHeader(subscribe, 'last-event-id'))),
            Effect.map((response) => {
                const toClosedError = (cause?: unknown) => new HttpClientError.HttpClientError({ reason: new HttpClientError.TransportError({ request: response.request, cause, description: 'event stream closed' }) });
                return Match.value(response).pipe(
                    Match.when({ status: 204 }, () => Stream.empty),
                    Match.when(
                        ({ headers }) => MIMEType.parse(headers['content-type'] ?? '')?.essence !== contentType,
                        () => Stream.fail(new HttpClientError.HttpClientError({ reason: new HttpClientError.DecodeError({ request: response.request, response, description: `content type is not ${contentType}` }) })),
                    ),
                    Match.orElse(({ stream }) =>
                        decodeEvents(stream.pipe(Stream.mapError(toClosedError), Stream.decodeText, Stream.onEnd(Effect.failSync(toClosedError))), decode).pipe(
                            Stream.filterMapEffect((event) =>
                                Sse.Retry.is(event)
                                    ? Ref.update(state, (previousState) => ({ ...previousState, delay: event.duration })).pipe(Effect.as(Result.failVoid))
                                    : Ref.modify(state, (previousState) => {
                                          const id = event.id ?? previousState.id;
                                          return [Result.succeed({ ...event, id }), { ...previousState, id }];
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
