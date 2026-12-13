import { Chunk, Duration, Effect, Match, MutableRef, Option, Record, Ref, Result, Schedule, Stream, String } from 'effect';
import { Sse } from 'effect/encoding';
import { HttpClient, HttpClientError, HttpClientRequest, HttpClientResponse } from 'effect/http';
import { MIMEType } from 'whatwg-mimetype';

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
            const [lastEventId, reconnection] = yield* Effect.all([Ref.make<string | undefined>(undefined), Ref.make(Option.none<Duration.Duration>())]);
            return Effect.gen(function* () {
                const held = yield* Ref.get(lastEventId);
                const response = yield* request.pipe(
                    HttpClientRequest.accept('text/event-stream'),
                    HttpClientRequest.setHeaders(Record.getSomes({ 'last-event-id': Option.filter(Option.fromUndefinedOr(held), String.isNonEmpty) })),
                    HttpClient.execute,
                    Effect.flatMap(HttpClientResponse.filterStatus((status) => status === 200 || status === 204)),
                );
                const closed = (cause?: unknown) => new HttpClientError.HttpClientError({ reason: new HttpClientError.TransportError({ request: response.request, cause, description: 'event stream closed' }) });
                return Match.value({
                    status: response.status,
                    eventStream: Option.fromNullishOr(response.headers['content-type']).pipe(
                        Option.flatMapNullishOr((type) => MIMEType.parse(type)?.essence),
                        Option.exists((essence) => essence === 'text/event-stream'),
                    ),
                }).pipe(
                    Match.when({ status: 204 }, () => Stream.empty),
                    Match.when({ eventStream: false }, () => Stream.fail(new HttpClientError.HttpClientError({ reason: new HttpClientError.DecodeError({ request: response.request, response, description: 'content type is not text/event-stream' }) }))),
                    Match.orElse(() =>
                        EventSource.parse(response.stream.pipe(Stream.mapError(closed), Stream.concat(Stream.fail(closed())), Stream.decodeText), options).pipe(
                            Stream.filterMapEffect((event) =>
                                Sse.Retry.is(event)
                                    ? reconnection.pipe(Ref.set(Option.some(event.duration)), Effect.as(Result.failVoid))
                                    : lastEventId.pipe(
                                          Ref.updateAndGet((last) => event.id ?? last),
                                          Effect.map((id) => Result.succeed({ ...event, id })),
                                      ),
                            ),
                        ),
                    ),
                );
            }).pipe(
                Stream.unwrap,
                Stream.retry(
                    schedule.pipe(
                        Schedule.while(({ input }) => HttpClientError.isHttpClientError(input) && input.reason._tag === 'TransportError'),
                        Schedule.modifyDelay(({ duration }) => reconnection.pipe(Ref.get, Effect.map(Option.match({ onNone: () => duration, onSome: (floor) => Duration.max(duration, floor) })))),
                    ),
                ),
            );
        }).pipe(Stream.unwrap),
};

// --- [EXPORTS] -------------------------------------------------------------------------

export { EventSource };
