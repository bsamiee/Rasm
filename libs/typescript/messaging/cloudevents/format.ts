import { Data, Option, Predicate, Result } from 'effect';
import { CloudEventError } from '#/errors';
import type { CloudEvent } from '#/event';

// --- [TYPES] ---------------------------------------------------------------------------

type Codec<A, Wire> = { readonly encode: (value: A) => Result.Result<Wire, unknown>; readonly decode: (body: string | Uint8Array) => Result.Result<A, unknown> };

class EventFormat<out Wire extends string | Uint8Array = string | Uint8Array, out Definition = unknown> extends Data.Class<{ readonly suffix: string; readonly subprotocol: string; readonly definition: Definition; readonly event: Codec<CloudEvent, Wire>; readonly batch?: Codec<readonly CloudEvent[], Wire> }> {
    readonly mediaType = `application/cloudevents+${this.suffix}`;
    readonly batchMediaType = `application/cloudevents-batch+${this.suffix}`;
    readonly #malformed = CloudEventError.from({ _tag: 'Malformed' }, this.mediaType);
    readonly #malformedBatch = CloudEventError.from({ _tag: 'Malformed' }, this.batchMediaType);
    readonly #batch = Result.fromNullishOr(this.batch, () => CloudEventError.of({ _tag: 'UnsupportedMediaType', received: Option.some(this.batchMediaType), expected: [this.mediaType] }, 'content-type'));

    encode(content: CloudEvent | readonly CloudEvent[]): Result.Result<{ readonly contentType: string; readonly body: Wire }, CloudEventError> {
        return Predicate.isIterable(content)
            ? Result.flatMap(this.#batch, ({ encode }) => Result.mapBoth(encode(content), { onSuccess: (body) => ({ contentType: this.batchMediaType, body }), onFailure: this.#malformedBatch }))
            : Result.mapBoth(this.event.encode(content), { onSuccess: (body) => ({ contentType: this.mediaType, body }), onFailure: this.#malformed });
    }

    decode(body: string | Uint8Array): Result.Result<CloudEvent, CloudEventError> {
        return Result.mapError(this.event.decode(body), this.#malformed);
    }

    decodeBatch(body: string | Uint8Array): Result.Result<readonly CloudEvent[], CloudEventError> {
        return Result.flatMap(this.#batch, ({ decode }) => Result.mapError(decode(body), this.#malformedBatch));
    }
}

// --- [EXPORTS] -------------------------------------------------------------------------

export { EventFormat };
