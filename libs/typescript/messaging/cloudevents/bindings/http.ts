import { Array, BigInt, ByteSize, Data, Effect, flow, Option, Result } from 'effect';
import { Headers, HttpBody, HttpClient, type HttpClientError, HttpClientRequest, type HttpClientResponse, HttpIncomingMessage, HttpRouter, HttpServerError, type HttpServerRequest, HttpServerResponse } from 'effect/http';
import { ProtocolBinding } from '#/bindings/protocol';
import { CloudEventError } from '#/errors';
import type { CloudEvent } from '#/event';
import type { EventFormat } from '#/format';

// --- [TYPES] ---------------------------------------------------------------------------

class HttpBinding extends Data.Class<{ readonly formats?: ProtocolBinding['formats'] | undefined; readonly maxBodySize?: ByteSize.ByteSize | undefined }> {
    readonly #protocol = new ProtocolBinding<string, CloudEvent | readonly CloudEvent[]>({ ...ProtocolBinding.http, formats: this.formats ?? ProtocolBinding.http.formats });

    // --- [SENDING]

    request(request: HttpClientRequest.HttpClientRequest, content: CloudEvent | readonly CloudEvent[], format?: EventFormat): Result.Result<HttpClientRequest.HttpClientRequest, CloudEventError> {
        return Result.map(this.#protocol.encode(content, format), ({ headers, contentType, body }) => request.pipe(HttpClientRequest.setBody(Option.match(body, { onNone: () => HttpBody.empty, onSome: (bytes) => HttpBody.uint8Array(bytes, Option.getOrUndefined(contentType)) })), HttpClientRequest.setHeaders(headers)));
    }

    response(content: CloudEvent | readonly CloudEvent[], format?: EventFormat): Result.Result<HttpServerResponse.HttpServerResponse, CloudEventError> {
        return Result.map(this.#protocol.encode(content, format), ({ headers, body }) => Option.match(body, { onNone: () => HttpServerResponse.empty({ headers }), onSome: (bytes) => HttpServerResponse.uint8Array(bytes, { headers }) }));
    }

    send(request: HttpClientRequest.HttpClientRequest, content: CloudEvent | readonly CloudEvent[], format?: EventFormat): Effect.Effect<HttpClientResponse.HttpClientResponse, CloudEventError | HttpClientError.HttpClientError, HttpClient.HttpClient> {
        return this.request(request, content, format).pipe(Effect.fromResult, Effect.flatMap(HttpClient.execute));
    }

    // --- [RECEIVING]

    decode<E>(message: HttpIncomingMessage.HttpIncomingMessage<E>): Effect.Effect<readonly CloudEvent[], E | CloudEventError> {
        return Effect.gen({ self: this }, function* () {
            const limit = this.maxBodySize ?? (yield* HttpIncomingMessage.MaxBodySize);
            const refuse = (size: ByteSize.ByteSize) => (limit === undefined || ByteSize.isLessThanOrEqualTo(size, limit) ? Effect.void : CloudEventError.of({ _tag: 'PayloadTooLarge', size: Option.some(size), limit }, 'body'));
            yield* Headers.get(message.headers, 'content-length').pipe(Option.flatMap(BigInt.fromString), Option.flatMap(ByteSize.fromInput), Option.match({ onNone: () => Effect.void, onSome: refuse }));
            const bytes = yield* message.arrayBuffer.pipe(
                Effect.provideService(HttpIncomingMessage.MaxBodySize, limit),
                Effect.mapError((error) => (limit !== undefined && HttpServerError.isHttpServerError(error) && error.reason._tag === 'RequestParseError' && error.reason.reason === 'BodyTooLarge' ? CloudEventError.of({ _tag: 'PayloadTooLarge', size: Option.none(), limit }, 'body', error) : error)),
            );
            yield* refuse(ByteSize.bytes(bytes.byteLength));
            return yield* Effect.fromResult(this.#protocol.decode({ headers: message.headers, body: new Uint8Array(bytes) }));
        });
    }

    route<A, E, R>(path: HttpRouter.PathInput, handle: (event: CloudEvent) => Effect.Effect<A, E, R>, options?: Parameters<typeof HttpRouter.route>[3]) {
        return HttpRouter.route(
            'POST',
            path,
            (request: HttpServerRequest.HttpServerRequest) =>
                this.decode(request).pipe(
                    Effect.flatMap(Effect.forEach(handle)),
                    Effect.map(
                        flow(
                            Array.findFirst(Option.liftPredicate(HttpServerResponse.isHttpServerResponse)),
                            Option.getOrElse(() => HttpServerResponse.empty()),
                        ),
                    ),
                ),
            options,
        );
    }
}

// --- [EXPORTS] -------------------------------------------------------------------------

export { HttpBinding };
