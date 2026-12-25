import type { CDPSession } from '@vitest/browser-playwright';
import { Array, Effect, MutableHashMap, MutableRef, Option } from 'effect';
import { cdp } from 'vitest/browser';

// --- [OPERATIONS] ----------------------------------------------------------------------

const holdRequests = Effect.fnUntraced(function* (origin: string) {
    const session: CDPSession = cdp();
    const send = <Method extends Parameters<CDPSession['send']>[0]>(...call: Parameters<typeof session.send<Method>>) => Effect.asVoid(Effect.promise(() => session.send(...call)));
    const waiting = MutableHashMap.empty<string, string>();
    const asked = MutableRef.make<readonly string[]>([]);
    const pause = ({ requestId, request: { url } }: { readonly requestId: string; readonly request: { readonly url: string } }) => {
        const path = new URL(url).pathname.slice(1);
        MutableRef.update(asked, Array.append(path));
        MutableHashMap.set(waiting, path, requestId);
    };
    const held = (path: string) =>
        Effect.sync(() => {
            const request = MutableHashMap.get(waiting, path);
            MutableHashMap.remove(waiting, path);
            return request;
        }).pipe(Effect.delay('10 millis'), Effect.repeat({ until: Option.isSome }), Effect.flatMap(Effect.fromOption));
    yield* Effect.acquireRelease(
        Effect.andThen(
            Effect.sync(() => session.on('Fetch.requestPaused', pause)),
            send('Fetch.enable', { patterns: [{ urlPattern: `${origin}/*` }] }),
        ),
        () =>
            Effect.andThen(
                Effect.sync(() => session.off('Fetch.requestPaused', pause)),
                send('Fetch.disable'),
            ),
    );
    return {
        asked: () => MutableRef.get(asked),
        answer: (path: string, { type, body }: { readonly type: string; readonly body: string }) => Effect.flatMap(held(path), (requestId) => send('Fetch.fulfillRequest', { requestId, responseCode: 200, responseHeaders: [{ name: 'content-type', value: type }], body: btoa(body) })),
        refuse: (path: string) => Effect.flatMap(held(path), (requestId) => send('Fetch.failRequest', { requestId, errorReason: 'InternetDisconnected' })),
        connection: (offline: boolean) => send('Network.overrideNetworkState', { offline, latency: 0, downloadThroughput: -1, uploadThroughput: -1 }),
    };
});

// --- [EXPORTS] -------------------------------------------------------------------------

export { holdRequests };
