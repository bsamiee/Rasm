import { decodeEvents } from '@rasm/http/events/decode';
import { subscribeEvents } from '@rasm/http/events/subscribe';
import { CacheControl } from '@rasm/http/message/cache-control';
import { Data, Effect, Filter, Result, Stream } from 'effect';
import { Sse } from 'effect/encoding';
import { type HttpClient, type HttpClientError, HttpServerResponse } from 'effect/http';
import { HttpApiSchema } from 'effect/http-api';
import type { CloudEventError } from '#/errors';
import type { CloudEvent } from '#/event';
import type { EventFormat } from '#/format';
import { JsonFormat } from '#/formats/json';

// --- [VALUES] --------------------------------------------------------------------------

const eventStream = { contentType: `${HttpApiSchema.StreamSse({ events: Sse.Event }).contentType}; charset=utf-8`, headers: { 'cache-control': CacheControl.make({ 'no-cache': true, 'no-transform': true }).header } };

// --- [TYPES] ---------------------------------------------------------------------------

class SseBinding extends Data.Class<{ readonly format?: EventFormat<string> | undefined }> {
    readonly #format = this.format ?? JsonFormat;
    readonly #decode = ({ data }: Sse.Event) => Effect.fromResult(this.#format.decode(data));

    encode<E = never, R = never>(events: Stream.Stream<CloudEvent, E | Sse.Retry, R>): Stream.Stream<string, E | CloudEventError, R> {
        return events.pipe(
            Stream.mapEffect((event) =>
                this.#format.encode(event).pipe(
                    Result.map(({ body }): Sse.Event => ({ _tag: 'Event', id: event.id, event: event.type, data: body })),
                    Effect.fromResult,
                ),
            ),
            Stream.pipeThroughChannel(Sse.encode<E | CloudEventError, unknown>()),
        );
    }

    response<E = never, R = never>(events: Stream.Stream<CloudEvent, E | Sse.Retry, R>): Effect.Effect<HttpServerResponse.HttpServerResponse, never, R> {
        return Effect.map(Effect.context<R>(), (context) => HttpServerResponse.stream(this.encode(events).pipe(Stream.encodeText, Stream.provideContext(context)), eventStream));
    }

    decode<E, R>(chunks: Stream.Stream<string, E, R>, options?: Sse.DecodeOptions): Stream.Stream<CloudEvent, E | CloudEventError | Sse.SseError, R> {
        return decodeEvents(chunks, options).pipe(Stream.filterMap(Filter.tagged('Event')), Stream.mapEffect(this.#decode));
    }

    subscribe(...subscription: Parameters<typeof subscribeEvents>): Stream.Stream<CloudEvent, CloudEventError | HttpClientError.HttpClientError | Sse.SseError, HttpClient.HttpClient> {
        return Stream.mapEffect(subscribeEvents(...subscription), this.#decode);
    }
}

// --- [EXPORTS] -------------------------------------------------------------------------

export { SseBinding };
