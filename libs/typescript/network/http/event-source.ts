import { Chunk, Duration, Effect, Match, MutableRef, Option, Ref, Result, Schedule, Stream } from 'effect';
import { Sse } from 'effect/encoding';
import { HttpClient, HttpClientError, HttpClientRequest } from 'effect/http';
import { HttpApiSchema } from 'effect/http-api';
import { MIMEType } from 'whatwg-mimetype';

// --- [MODELS] --------------------------------------------------------------------------

const Events = HttpApiSchema.StreamSse({ events: Sse.Event });

// --- [OPERATIONS] ----------------------------------------------------------------------

const EventSource = {
    parse: <E, R>(chunks: Stream.Stream<string, E, R>, options?: Sse.DecodeOptions): Stream.Stream<Sse.AnyEvent, E | Sse.SseError, R> =>
        Stream.suspend(() => {
            const parsed = MutableRef.make(Chunk.empty<Sse.AnyEvent>());
            const parser = Sse.makeParser((event) => {
                MutableRef.update(parsed, Chunk.append(event));
            }, options);
            return Stream.flatMap(chunks, (chunk) => {
                const failure = parser.feed(chunk);
                const fed = parsed.pipe(MutableRef.getAndSet(Chunk.empty()), Stream.fromIterable);
                return failure === undefined ? fed : Stream.concat(fed, Stream.fail(failure));
            });
        }),
    stream: (request: HttpClientRequest.HttpClientRequest, schedule: Schedule.Schedule<unknown, HttpClientError.HttpClientError | Sse.SseError>, options?: Sse.DecodeOptions) =>
        Effect.gen(function* () {
            const client = HttpClient.withScope(yield* HttpClient.HttpClient).pipe(HttpClient.filterStatus((status) => status === 200 || status === 204));
            const subscribe = HttpClientRequest.accept(request, Events.contentType);
            const state = yield* Ref.make({ id: Option.none<string>(), delay: Duration.zero });
            return Ref.get(state).pipe(
                Effect.flatMap(({ id }) => client.execute(Option.match(id, { onNone: () => subscribe, onSome: (value) => (value === '' ? HttpClientRequest.removeHeader(subscribe, 'last-event-id') : HttpClientRequest.setHeader(subscribe, 'last-event-id', value)) }))),
                Effect.map((response) => {
                    const closed = (cause?: unknown) => new HttpClientError.HttpClientError({ reason: new HttpClientError.TransportError({ request: response.request, cause, description: 'event stream closed' }) });
                    return Match.value(response).pipe(
                        Match.when({ status: 204 }, () => Stream.empty),
                        Match.when(
                            ({ headers }) => MIMEType.parse(headers['content-type'] ?? '')?.essence !== Events.contentType,
                            () => Stream.fail(new HttpClientError.HttpClientError({ reason: new HttpClientError.DecodeError({ request: response.request, response, description: `content type is not ${Events.contentType}` }) })),
                        ),
                        Match.orElse(({ stream }) =>
                            EventSource.parse(stream.pipe(Stream.mapError(closed), Stream.decodeText, Stream.onEnd(Effect.failSync(closed))), options).pipe(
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
        }).pipe(Stream.unwrap),
};

// --- [EXPORTS] -------------------------------------------------------------------------

export { EventSource };
