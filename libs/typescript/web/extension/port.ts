import { type Cause, Data, Effect, Queue, Schema, Stream } from 'effect';
import { ExtensionError } from '#/errors';
import { listen } from '#/listen';

// --- [TYPES] ---------------------------------------------------------------------------

class ExtensionPort<Incoming extends Schema.Top, Outgoing extends Schema.Top> extends Data.Class<{
    readonly port: chrome.runtime.Port;
    readonly messages: Stream.Stream<Incoming['Type'], never, Incoming['DecodingServices']>;
    readonly send: (message: Outgoing['Type']) => Effect.Effect<void, ExtensionError | Schema.SchemaError, Outgoing['EncodingServices']>;
    readonly close: Effect.Effect<void>;
}> {
    static readonly open = Effect.fn('ExtensionPort.open')(function* <In extends Schema.Top, Out extends Schema.Top>(port: chrome.runtime.Port, { incoming, outgoing }: { readonly incoming: In; readonly outgoing: Out }) {
        const queue = yield* Queue.unbounded<unknown, Cause.Done>();
        const close = Effect.sync(() => {
            Queue.endUnsafe(queue);
            port.disconnect();
        });
        yield* Effect.addFinalizer(() => close);
        yield* listen(port.onMessage, (message: unknown) => Queue.offer(queue, message));
        yield* listen(port.onDisconnect, () => Effect.andThen(Effect.annotateLogs(Effect.logDebug('Port disconnected'), { port: port.name, error: browser.runtime.lastError }), Queue.end(queue)));
        const decode = Schema.decodeUnknownEffect(incoming);
        const encode = Schema.encodeEffect(outgoing);
        return new ExtensionPort<In, Out>({
            port,
            messages: Stream.fromQueue(queue).pipe(
                Stream.filterMapEffect((message) =>
                    decode(message).pipe(
                        Effect.tapError((error) => Effect.logWarning('Dropped a refused message').pipe(Effect.annotateLogs({ port: port.name, error }))),
                        Effect.result,
                    ),
                ),
            ),
            send: (message) => Effect.flatMap(encode(message), (payload) => ExtensionError.try(port.name, () => port.postMessage(payload), { _tag: 'Unavailable' })),
            close,
        });
    });
}

// --- [EXPORTS] -------------------------------------------------------------------------

export { ExtensionPort };
