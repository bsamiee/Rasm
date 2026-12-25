import { type Cause, Effect, Queue, Schema, Stream } from 'effect';
import { ExtensionError } from '#/errors';
import { listen } from '#/listen';

// --- [OPERATIONS] ----------------------------------------------------------------------

const openPort = Effect.fn('openPort')(function* <Incoming extends Schema.Top, Outgoing extends Schema.Top>(port: chrome.runtime.Port, { incoming, outgoing }: { readonly incoming: Incoming; readonly outgoing: Outgoing }) {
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
    return {
        messages: Stream.fromQueue(queue).pipe(
            Stream.filterMapEffect((message) =>
                decode(message).pipe(
                    Effect.tapError((error) => Effect.logWarning('Dropped a refused message').pipe(Effect.annotateLogs({ port: port.name, error }))),
                    Effect.result,
                ),
            ),
        ),
        send: (message: Outgoing['Type']) => Effect.flatMap(encode(message), (payload) => ExtensionError.try(port.name, () => port.postMessage(payload), { _tag: 'Unavailable' })),
        close,
    };
});

// --- [EXPORTS] -------------------------------------------------------------------------

export { openPort };
