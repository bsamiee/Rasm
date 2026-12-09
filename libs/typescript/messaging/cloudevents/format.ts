import { Data, Function, Option, Result } from 'effect';
import { CloudEventError } from '#/errors';
import type { CloudEvent } from '#/event';

// --- [COMPOSITION] ---------------------------------------------------------------------

class EventFormat<A = CloudEvent, W extends string | Uint8Array = string | Uint8Array> extends Data.Class<{
    readonly mediaType: string;
    readonly subprotocol: Option.Option<string>;
    readonly encode: (value: A) => Result.Result<W, CloudEventError>;
    readonly decode: (input: string | Uint8Array) => Result.Result<A, CloudEventError>;
}> {
    static readonly of = <Value, Wire extends string | Uint8Array>(
        mediaType: string,
        codec: { readonly encode: (value: Value) => Result.Result<Wire, unknown>; readonly decode: (input: string | Uint8Array) => Result.Result<Value, unknown> },
        subprotocol: Option.Option<string> = Option.none(),
    ): EventFormat<Value, Wire> =>
        new EventFormat({
            mediaType,
            subprotocol,
            encode: Function.flow(codec.encode, Result.mapError(CloudEventError.from({ _tag: 'Malformed' }, mediaType))),
            decode: Function.flow(codec.decode, Result.mapError(CloudEventError.from({ _tag: 'Malformed' }, mediaType))),
        });
}

// --- [EXPORTS] -------------------------------------------------------------------------

export { EventFormat };
